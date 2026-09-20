//! Explicit historical cleanup and best-effort transaction finalization.
//! Readers never create a directory or lock. Mutation callers hold operation.lock.
use super::{
    install::{self, Paths},
    ownership,
    protocol::{CleanupOutcome, MaintenanceItem, MaintenanceReport},
    selection, transaction,
};
use anyhow::{Context, Result, ensure};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::{
    collections::BTreeMap,
    fs,
    os::unix::fs::MetadataExt,
    path::{Path, PathBuf},
};

const RECORD: &str = "cleanup.json";
const TRANSACTION_FILES: &[&str] = &[
    "before.json",
    "after.json",
    "journal.json",
    "old-video.mov",
    "old-thumbnail.png",
    "new-video.mov",
    "new-thumbnail.png",
    ".DS_Store",
];
/// A staging directory whose writer was killed before `journal.json` existed
/// never touched the shared library: snapshots and old media are copied and
/// the encode runs before the journal is published. Old-media copies are
/// deliberately absent from this list so a replacement's staging remnant, which
/// could double as manual recovery material, is retained.
const UNPUBLISHED_STAGING_FILES: &[&str] = &[
    "before.json",
    "after.json",
    "new-video.mov",
    "new-thumbnail.png",
    ".DS_Store",
];
const UNPUBLISHED_STAGING: &str = "unpublished_staging";

/// The system thumbnail generator writes into a temporary directory inside
/// the staging directory, named by tempfile with this prefix.
fn staging_thumbnail_directory(name: &str) -> bool {
    !name.contains('/') && name.len() > "thumbnail-".len() && name.starts_with("thumbnail-")
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct Record {
    version: u32,
    id: String,
    kind: String,
    root: Stamp,
    entries: Vec<Stamp>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct Stamp {
    name: String,
    bytes: u64,
    /// Recorded for diagnostics only and never compared: macOS renumbers
    /// `st_dev` across boots (see `ownership::Stamp`).
    device: u64,
    inode: u64,
    seconds: i64,
    nanos: i64,
    changed_seconds: i64,
    changed_nanos: i64,
    directory: bool,
}
impl Stamp {
    fn from_metadata(name: String, meta: &fs::Metadata) -> Self {
        Self {
            name,
            bytes: if meta.is_file() { meta.len() } else { 0 },
            device: meta.dev(),
            inode: meta.ino(),
            seconds: meta.mtime(),
            nanos: meta.mtime_nsec(),
            changed_seconds: meta.ctime(),
            changed_nanos: meta.ctime_nsec(),
            directory: meta.is_dir(),
        }
    }

    /// Every recorded field except the boot-dependent device number.
    fn same_identity(&self, other: &Self) -> bool {
        self.name == other.name
            && self.bytes == other.bytes
            && self.inode == other.inode
            && self.seconds == other.seconds
            && self.nanos == other.nanos
            && self.changed_seconds == other.changed_seconds
            && self.changed_nanos == other.changed_nanos
            && self.directory == other.directory
    }

    fn matches_original(&self, original: &Self) -> bool {
        if self.directory && original.directory {
            // Removing children changes directory timestamps and size. Its
            // filesystem identity must still be the one recorded before cleanup.
            self.name == original.name && self.inode == original.inode
        } else {
            self.same_identity(original)
        }
    }
}

/// Pairwise `same_identity` over two equally long sequences.
fn same_stamps<'a>(
    left: impl IntoIterator<Item = &'a Stamp>,
    right: impl IntoIterator<Item = &'a Stamp>,
) -> bool {
    let (mut left, mut right) = (left.into_iter(), right.into_iter());
    loop {
        match (left.next(), right.next()) {
            (None, None) => return true,
            (Some(left), Some(right)) if left.same_identity(right) => {}
            _ => return false,
        }
    }
}

#[derive(Debug, Clone)]
struct Candidate {
    id: String,
    kind: String,
    path: PathBuf,
    stamps: Vec<Stamp>,
    retry: bool,
}
impl Candidate {
    fn bytes(&self) -> u64 {
        self.stamps
            .iter()
            .filter(|s| !s.directory)
            .map(|s| s.bytes)
            .sum()
    }
}

struct Plan {
    report: MaintenanceReport,
    candidates: Vec<Candidate>,
    orphans: Vec<OrphanMedia>,
}

/// What proves that media at a managed path is Phonto's own output after the
/// catalog stopped listing it. UUID-shaped filenames alone never qualify.
pub(super) enum OrphanProof {
    Receipt(ownership::Receipt),
    Snapshots([Option<PathBuf>; 2], Option<ownership::Receipt>),
}

/// Managed media without a catalog entry. `problems` is empty only when the
/// proof still matches the live files; anything else is reported and retained.
pub(super) struct OrphanMedia {
    pub id: String,
    pub existed: [bool; 2],
    pub bytes: u64,
    pub proof: OrphanProof,
    pub problems: Vec<String>,
}

fn media_bytes(paths: &Paths, id: &str) -> Result<u64> {
    let mut total: u64 = 0;
    for path in paths.resources(id) {
        paths.safe_path(&path)?;
        if transaction::regular_exists(&path)? {
            total = total
                .checked_add(fs::symlink_metadata(&path)?.len())
                .context("orphan media size overflow")?;
        }
    }
    Ok(total)
}

/// Shared by Storage & Cleanup and complete uninstall. Receipts are the
/// authoritative evidence once present; validated historical snapshots may
/// prove media that predates receipts when their bytes still match.
pub(super) fn orphan_media(
    paths: &Paths,
    catalog: &Value,
    receipts: &BTreeMap<String, ownership::Receipt>,
) -> Result<Vec<OrphanMedia>> {
    let assets = catalog["assets"]
        .as_array()
        .context("catalog assets missing")?;
    let listed = |id: &str| assets.iter().any(|asset| asset["id"].as_str() == Some(id));
    let owned = |id: &str| {
        assets
            .iter()
            .any(|asset| asset["id"].as_str() == Some(id) && install::own(asset))
    };
    let mut result: BTreeMap<String, OrphanMedia> = BTreeMap::new();
    for (id, receipt) in receipts {
        if owned(id) {
            continue;
        }
        let actual = ownership::current(paths, id)?;
        let existed = [actual.files[0].is_some(), actual.files[1].is_some()];
        if !existed.iter().any(|present| *present) {
            continue;
        }
        let mut problems = Vec::new();
        if ownership::identity_changed(receipt, &actual) {
            problems.push("the files no longer match their ownership record".to_owned());
        }
        if listed(id) {
            problems.push("the ID now belongs to a non-Phonto catalog asset".to_owned());
        }
        result.insert(
            id.clone(),
            OrphanMedia {
                id: id.clone(),
                existed,
                bytes: media_bytes(paths, id)?,
                proof: OrphanProof::Receipt(receipt.clone()),
                problems,
            },
        );
    }
    let historical = historical_resources(paths)?;
    let identity_bound: std::collections::BTreeSet<_> = historical
        .iter()
        .filter(|proof| proof.ownership.is_some())
        .map(|proof| proof.id.clone())
        .collect();
    for transaction::ResourceProof {
        id,
        snapshots,
        ownership: expected,
    } in historical
    {
        if listed(&id) || receipts.contains_key(&id) {
            continue;
        }
        // Once a journal records file identities, an older byte-only snapshot
        // cannot downgrade that evidence for the same asset.
        if expected.is_none() && identity_bound.contains(&id) {
            continue;
        }
        let actual = ownership::current(paths, &id)?;
        let identity_matches = expected
            .as_ref()
            .is_none_or(|receipt| !ownership::identity_changed(receipt, &actual));
        let mut existed = [false; 2];
        let mut proven = identity_matches;
        for (index, path) in paths.resources(&id).iter().enumerate() {
            paths.safe_path(path)?;
            existed[index] = transaction::regular_exists(path)?;
            if existed[index] {
                proven &= match &snapshots[index] {
                    Some(snapshot) => transaction::files_equal(path, snapshot)?,
                    None => false,
                };
            }
        }
        if !existed.iter().any(|present| *present) {
            continue;
        }
        match result.get_mut(&id) {
            Some(orphan) => {
                if proven && !orphan.problems.is_empty() {
                    orphan.problems.clear();
                    orphan.proof = OrphanProof::Snapshots(snapshots, expected);
                }
            }
            None => {
                result.insert(
                    id.clone(),
                    OrphanMedia {
                        bytes: media_bytes(paths, &id)?,
                        id,
                        existed,
                        proof: OrphanProof::Snapshots(snapshots, expected),
                        problems: if proven {
                            Vec::new()
                        } else if !identity_matches {
                            vec![
                                "the files no longer match their transaction's recorded identities"
                                    .to_owned(),
                            ]
                        } else {
                            vec!["the files no longer match a validated backup".to_owned()]
                        },
                    },
                );
            }
        }
    }
    Ok(result.into_values().collect())
}

fn valid_id(id: &str) -> bool {
    id.len() > 4
        && id.len() < 100
        && id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
        && (id.starts_with("txn-") || id.starts_with("setup-"))
}

fn legacy_file(name: &str) -> bool {
    matches!(
        name,
        "setup.json"
            | "source-media.json"
            | "validation.json"
            | "validated-Index.plist"
            | "before-phonto-import-Index.plist"
            | "before-phonto-import.json"
            | "validated-entries.json"
            | "wallpaper/entries.json"
            | "wallpaper/Index.plist"
            | ".DS_Store"
    ) || (!name.contains('/') && name.starts_with("initial-copy-") && name.ends_with(".mov"))
        || (!name.contains('/')
            && name.starts_with("unusable-encrypted-")
            && name.ends_with("-cache.mov"))
}

fn allowed(kind: &str, name: &str) -> bool {
    if kind == "transaction" {
        TRANSACTION_FILES.contains(&name)
    } else if kind == "legacy_setup" {
        legacy_file(name)
    } else if kind == UNPUBLISHED_STAGING {
        UNPUBLISHED_STAGING_FILES.contains(&name)
            || name.split_once('/').is_some_and(|(directory, file)| {
                staging_thumbnail_directory(directory) && file == "new-video.mov.png"
            })
    } else {
        false
    }
}

fn stamps(paths: &Paths, root: &Path) -> Result<Vec<Stamp>> {
    paths.safe_path(root)?;
    let root_meta = fs::symlink_metadata(root)?;
    ensure!(root_meta.is_dir(), "cleanup entry is not a directory");
    let mut result = vec![Stamp::from_metadata(String::new(), &root_meta)];
    fn walk(paths: &Paths, root: &Path, current: &Path, result: &mut Vec<Stamp>) -> Result<()> {
        let mut entries = fs::read_dir(current)?.collect::<std::io::Result<Vec<_>>>()?;
        entries.sort_by_key(|entry| entry.file_name());
        for entry in entries {
            let path = entry.path();
            paths.safe_path(&path)?;
            let meta = fs::symlink_metadata(&path)?;
            ensure!(
                meta.is_file() || meta.is_dir(),
                "cleanup entry contains an unsafe file"
            );
            let name = path
                .strip_prefix(root)?
                .to_str()
                .context("cleanup path is not UTF-8")?
                .to_owned();
            result.push(Stamp::from_metadata(name, &meta));
            if meta.is_dir() {
                walk(paths, root, &path, result)?;
            }
        }
        Ok(())
    }
    walk(paths, root, root, &mut result)?;
    Ok(result)
}

fn validate_contents(kind: &str, contents: &[Stamp]) -> Result<()> {
    for item in contents {
        ensure!(
            if item.directory {
                item.name.is_empty()
                    || (kind == "legacy_setup" && item.name == "wallpaper")
                    || (kind == UNPUBLISHED_STAGING && staging_thumbnail_directory(&item.name))
            } else {
                item.name == RECORD || allowed(kind, &item.name)
            },
            "unrecognized file in cleanup entry: {}",
            item.name
        );
    }
    Ok(())
}

fn read_record(path: &Path, id: &str) -> Result<Record> {
    let value: serde_json::Value = serde_json::from_slice(&fs::read(path.join(RECORD))?)?;
    ensure!(
        value["version"].as_u64() != Some(1),
        "cleanup record version 1 has no original file identities; retained for manual inspection"
    );
    let record: Record = serde_json::from_value(value)?;
    ensure!(
        record.version == 2 && record.id == id && valid_id(id),
        "invalid cleanup ownership record"
    );
    ensure!(
        matches!(
            record.kind.as_str(),
            "transaction" | "legacy_setup" | UNPUBLISHED_STAGING
        ),
        "unknown cleanup record kind"
    );
    ensure!(
        record.root.name.is_empty() && record.root.directory && record.root.bytes == 0,
        "invalid cleanup root identity"
    );
    validate_contents(&record.kind, &record.entries)?;
    let mut names = std::collections::BTreeSet::new();
    for item in &record.entries {
        ensure!(
            !item.name.is_empty() && item.name != RECORD && names.insert(&item.name),
            "unsafe cleanup record entry"
        );
    }
    Ok(record)
}

fn validate_record_contents(record: &Record, contents: &[Stamp]) -> Result<()> {
    ensure!(
        contents
            .first()
            .is_some_and(|root| root.matches_original(&record.root)),
        "cleanup directory was replaced after cleanup was prepared"
    );
    validate_contents(&record.kind, contents)?;
    for item in contents
        .iter()
        .filter(|s| !s.name.is_empty() && s.name != RECORD)
    {
        let original = record
            .entries
            .iter()
            .find(|original| original.name == item.name)
            .context("entry appeared after cleanup was prepared")?;
        ensure!(
            item.matches_original(original),
            "cleanup entry changed after cleanup was prepared: {}",
            item.name
        );
    }
    Ok(())
}

fn inspect_retry(paths: &Paths, id: &str, path: &Path) -> Result<Candidate> {
    ensure!(valid_id(id), "unrecognized cleanup directory");
    let contents = stamps(paths, path)?;
    // The ownership record is removed last. An interruption can leave only the
    // empty directory inside this reserved, non-user-content namespace.
    if contents.iter().all(|s| s.name.is_empty()) {
        return Ok(Candidate {
            id: id.to_owned(),
            kind: "transaction".into(),
            path: path.to_owned(),
            stamps: contents,
            retry: true,
        });
    }
    let record = read_record(path, id)?;
    validate_record_contents(&record, &contents)?;
    Ok(Candidate {
        id: id.to_owned(),
        kind: record.kind,
        path: path.to_owned(),
        stamps: contents,
        retry: true,
    })
}

fn inspect_transaction(paths: &Paths, id: &str, path: &Path) -> Result<Candidate> {
    ensure!(
        id.starts_with("txn-") && valid_id(id),
        "unrecognized transaction directory"
    );
    let contents = stamps(paths, path)?;
    if !transaction::regular_exists(&path.join("journal.json"))? {
        return inspect_unpublished_staging(paths, id, path, contents);
    }
    validate_contents("transaction", &contents)?;
    ensure!(
        transaction::cleanup_terminal(paths, id)?,
        "unfinished transaction must be retained for recovery"
    );
    transaction::validated_resources(paths, id)?;
    if path.join(RECORD).exists() {
        let record = read_record(path, id)?;
        ensure!(record.kind == "transaction", "cleanup kind changed");
        validate_record_contents(&record, &contents)?;
    }
    Ok(Candidate {
        id: id.into(),
        kind: "transaction".into(),
        path: path.into(),
        stamps: contents,
        retry: false,
    })
}

/// Only the exact staging layout of a never-published transaction qualifies:
/// no journal, no old-media copies, no unknown files, and no `latest` pointer.
/// Anything else is retained for inspection exactly as before.
fn inspect_unpublished_staging(
    paths: &Paths,
    id: &str,
    path: &Path,
    contents: Vec<Stamp>,
) -> Result<Candidate> {
    validate_contents(UNPUBLISHED_STAGING, &contents)
        .context("transaction has no journal and is not a recognized staging remnant")?;
    ensure!(
        !transaction::is_latest(paths, id)?,
        "latest transaction pointer still references this directory; retained for inspection"
    );
    if path.join(RECORD).exists() {
        let record = read_record(path, id)?;
        ensure!(record.kind == UNPUBLISHED_STAGING, "cleanup kind changed");
        validate_record_contents(&record, &contents)?;
    }
    Ok(Candidate {
        id: id.into(),
        kind: UNPUBLISHED_STAGING.into(),
        path: path.into(),
        stamps: contents,
        retry: false,
    })
}

fn inspect_legacy(paths: &Paths, name: &str, path: &Path) -> Result<Candidate> {
    ensure!(
        name.len() == 16
            && name.as_bytes()[8] == b'T'
            && name.as_bytes()[15] == b'Z'
            && name
                .bytes()
                .enumerate()
                .all(|(i, b)| i == 8 || i == 15 || b.is_ascii_digit()),
        "unknown legacy setup directory"
    );
    let contents = stamps(paths, path)?;
    validate_contents("legacy_setup", &contents)?;
    let setup: serde_json::Value = serde_json::from_slice(&fs::read(path.join("setup.json"))?)?;
    let validation: serde_json::Value =
        serde_json::from_slice(&fs::read(path.join("validation.json"))?)?;
    let media: serde_json::Value =
        serde_json::from_slice(&fs::read(path.join("source-media.json"))?)?;
    ensure!(
        setup["created_utc"].is_string()
            && setup["stage"].is_string()
            && setup["records"].is_array()
            && setup["decrypted_sources"].is_array()
            && setup["user_supplied_test_sources"].is_array()
            && setup["app_settings"].is_object()
            && validation["original_catalog_preserved"].is_boolean()
            && validation["fixture_tests"].is_object()
            && validation["recorded_utc"].is_string()
            && media.is_array(),
        "legacy setup records do not match the recognized format"
    );
    // This stage describes when the historical snapshot was captured. The
    // separate validation record establishes that its setup checks completed.
    ensure!(
        setup["stage"].as_str() == Some("before_app_setting_changes")
            && validation["original_catalog_preserved"].as_bool() == Some(true),
        "legacy setup has no supported completed validation; retained for manual inspection"
    );
    let id = format!("setup-{name}");
    if path.join(RECORD).exists() {
        let record = read_record(path, &id)?;
        ensure!(record.kind == "legacy_setup", "cleanup kind changed");
        validate_record_contents(&record, &contents)?;
    }
    Ok(Candidate {
        id,
        kind: "legacy_setup".into(),
        path: path.into(),
        stamps: contents,
        retry: false,
    })
}

fn children(paths: &Paths, parent: &Path) -> Result<Vec<(String, PathBuf)>> {
    paths.safe_path(parent)?;
    if !parent.try_exists()? {
        return Ok(Vec::new());
    }
    let mut entries = fs::read_dir(parent)?
        .map(|e| {
            let e = e?;
            Ok((e.file_name().to_string_lossy().into_owned(), e.path()))
        })
        .collect::<std::io::Result<Vec<_>>>()?;
    entries.sort_by(|a, b| a.0.cmp(&b.0));
    Ok(entries)
}

fn append_orphan_preview(
    paths: &Paths,
    catalog: &Value,
    report: &mut MaintenanceReport,
    fingerprint: &mut Vec<u8>,
) -> Result<Vec<OrphanMedia>> {
    let mut orphans = Vec::new();
    match ownership::read(paths) {
        Err(error) => report
            .blockers
            .push(format!("Cannot inspect ownership receipts: {error:#}")),
        Ok(receipts) => {
            // An uninspectable managed path (a symlink, an unreadable
            // backup) retains its orphan and is reported like any other
            // retained entry, without failing the whole preview.
            let found = match orphan_media(paths, catalog, &receipts) {
                Ok(found) => found,
                Err(error) => {
                    report
                        .blockers
                        .push(format!("Cannot inspect orphaned media: {error:#}"));
                    fingerprint.extend_from_slice(b"orphan-scan-failed");
                    Vec::new()
                }
            };
            // Selection is read only when something could be removed, so
            // an ordinary preview never depends on parsing the store.
            let selected = (!found.is_empty()).then(|| selection::load(&paths.selection));
            for mut orphan in found {
                if let Err(error) =
                    install::ensure_orphan_resources_unreferenced(catalog, &orphan.id, paths)
                {
                    orphan.problems.push(format!("{error:#}"));
                }
                match &selected {
                    Some(Ok(store)) if store.selected(&orphan.id) => orphan.problems.push(
                        "the files are still selected as wallpaper or screen saver".to_owned(),
                    ),
                    Some(Err(error)) => orphan.problems.push(format!(
                        "the wallpaper selection cannot be read ({error:#})"
                    )),
                    _ => {}
                }
                fingerprint.extend_from_slice(b"orphan");
                fingerprint.extend_from_slice(orphan.id.as_bytes());
                fingerprint.extend(serde_json::to_vec(&ownership::current(paths, &orphan.id)?)?);
                fingerprint.extend(orphan.problems.join("|").into_bytes());
                report.orphan_bytes = report
                    .orphan_bytes
                    .checked_add(orphan.bytes)
                    .context("orphan size overflow")?;
                let reason = if orphan.problems.is_empty() {
                    report.reclaimable_bytes = report
                        .reclaimable_bytes
                        .checked_add(orphan.bytes)
                        .context("cleanup size overflow")?;
                    None
                } else {
                    report.retained_bytes = report
                        .retained_bytes
                        .checked_add(orphan.bytes)
                        .context("cleanup size overflow")?;
                    let reason = format!(
                        "Retained orphaned media {}: {}.",
                        orphan.id,
                        orphan.problems.join("; ")
                    );
                    report.blockers.push(reason.clone());
                    Some(reason)
                };
                report.items.push(MaintenanceItem {
                    id: orphan.id.clone(),
                    kind: "orphan_media".to_owned(),
                    bytes: orphan.bytes,
                    disposition: if reason.is_none() { "remove" } else { "retain" }.to_owned(),
                    reason,
                });
                if orphan.problems.is_empty() {
                    orphans.push(orphan);
                }
            }
        }
    }
    Ok(orphans)
}

fn build_plan(paths: &Paths, include_orphans: bool) -> Result<Plan> {
    paths.check()?;
    let mut report = MaintenanceReport {
        managed_count: 0,
        managed_bytes: 0,
        backup_bytes: 0,
        legacy_bytes: 0,
        orphan_bytes: 0,
        reclaimable_bytes: 0,
        retained_bytes: 0,
        items: Vec::new(),
        blockers: Vec::new(),
        cleanup_pending: false,
        plan_token: String::new(),
    };
    let mut candidates = Vec::new();
    let mut fingerprint = Vec::new();
    for (folder, kind) in [
        ("backups", "transaction"),
        ("setup-backups", "legacy_setup"),
        ("cleanup", "cleanup"),
    ] {
        let parent = paths.state.join(folder);
        let entries = match children(paths, &parent) {
            Ok(entries) => entries,
            Err(error) => {
                report
                    .blockers
                    .push(format!("Cannot inspect {folder}: {error:#}"));
                continue;
            }
        };
        for (name, path) in entries {
            if name == ".DS_Store" && transaction::regular_exists(&path).unwrap_or(false) {
                continue;
            }
            fingerprint.extend_from_slice(folder.as_bytes());
            fingerprint.extend_from_slice(name.as_bytes());
            let inspected = match kind {
                "transaction" => inspect_transaction(paths, &name, &path),
                "legacy_setup" => inspect_legacy(paths, &name, &path),
                _ => inspect_retry(paths, &name, &path),
            };
            let (bytes, disposition, reason, id, item_kind) = match inspected {
                Ok(candidate) => {
                    fingerprint.extend(serde_json::to_vec(&candidate.stamps)?);
                    let bytes = candidate.bytes();
                    report.reclaimable_bytes = report
                        .reclaimable_bytes
                        .checked_add(bytes)
                        .context("cleanup size overflow")?;
                    let id = candidate.id.clone();
                    let item_kind = candidate.kind.clone();
                    candidates.push(candidate);
                    (bytes, "remove", None, id, item_kind)
                }
                Err(error) => {
                    let inspected = stamps(paths, &path).unwrap_or_default();
                    fingerprint.extend(serde_json::to_vec(&inspected)?);
                    let bytes = inspected
                        .iter()
                        .filter(|s| !s.directory)
                        .map(|s| s.bytes)
                        .sum();
                    report.retained_bytes = report
                        .retained_bytes
                        .checked_add(bytes)
                        .context("cleanup size overflow")?;
                    let reason = format!("{error:#}");
                    report
                        .blockers
                        .push(format!("Retained {folder}/{name}: {reason}"));
                    (bytes, "retain", Some(reason), name, kind.into())
                }
            };
            fingerprint.extend_from_slice(disposition.as_bytes());
            if let Some(reason) = &reason {
                fingerprint.extend_from_slice(reason.as_bytes());
            }
            // Bind confirmation to journal/ownership contents as well as inode
            // metadata; media are only unlinked, never rewritten or followed.
            if let Ok(contents) = stamps(paths, &path) {
                for stamp in contents
                    .iter()
                    .filter(|s| !s.directory && s.name.ends_with(".json"))
                {
                    fingerprint.extend(fs::read(path.join(&stamp.name))?);
                }
            }
            if kind == "legacy_setup" || item_kind == "legacy_setup" {
                report.legacy_bytes += bytes;
            } else {
                report.backup_bytes += bytes;
            }
            if kind == "cleanup" || path.join(RECORD).try_exists().unwrap_or(true) {
                report.cleanup_pending = true;
            }
            report.items.push(MaintenanceItem {
                id: format!(
                    "{folder}/{}",
                    if folder == "setup-backups" {
                        id.strip_prefix("setup-").unwrap_or(&id)
                    } else {
                        &id
                    }
                ),
                kind: item_kind,
                bytes,
                disposition: disposition.into(),
                reason,
            });
        }
    }
    let latest = paths.state.join("latest");
    paths.safe_path(&latest)?;
    if latest.try_exists()? {
        fingerprint.extend(fs::read(&latest)?);
    }
    let catalog: Value = if paths.manifest.try_exists()? {
        serde_json::from_slice(&fs::read(&paths.manifest)?)?
    } else {
        serde_json::json!({"assets":[],"categories":[]})
    };
    install::validate_catalog(&catalog)?;
    for asset in catalog["assets"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|asset| install::own(asset))
    {
        let id = asset["id"].as_str().context("owned asset has no ID")?;
        install::canonical_id(id)?;
        install::ensure_owned(asset, id, paths)?;
        report.managed_count += 1;
        for path in paths.resources(id) {
            paths.safe_path(&path)?;
            if transaction::regular_exists(&path)? {
                report.managed_bytes = report
                    .managed_bytes
                    .checked_add(fs::metadata(path)?.len())
                    .context("managed size overflow")?;
            }
        }
    }
    let orphans = if include_orphans {
        append_orphan_preview(paths, &catalog, &mut report, &mut fingerprint)?
    } else {
        Vec::new()
    };
    report.plan_token = uuid::Uuid::new_v5(&uuid::Uuid::NAMESPACE_OID, &fingerprint).to_string();
    Ok(Plan {
        report,
        candidates,
        orphans,
    })
}

/// Storage & Cleanup: historical backups plus provable orphaned media.
pub(super) fn preview(paths: &Paths) -> Result<MaintenanceReport> {
    Ok(build_plan(paths, true)?.report)
}

/// Backup inventory only. Uninstall accounts for orphaned media itself.
pub(super) fn preview_backups(paths: &Paths) -> Result<MaintenanceReport> {
    Ok(build_plan(paths, false)?.report)
}

/// Every check from the preview is repeated under the operation lock before
/// the first unlink: no catalog entry or reference, not selected, unchanged
/// presence, and proof that still matches. Each unlink also rechecks the
/// identity of that resource. Media are unlinked, never opened for writing.
fn discard_orphan(paths: &Paths, orphan: &OrphanMedia) -> Result<()> {
    install::canonical_id(&orphan.id)?;
    // An unfinished transaction owns the recovery of its media; nothing that
    // could still be restored is unlinked as an orphan.
    transaction::preview_ready(paths)?;
    match fs::read(&paths.manifest) {
        Ok(bytes) => {
            let catalog: Value = serde_json::from_slice(&bytes)?;
            install::validate_catalog(&catalog)?;
            ensure!(
                catalog["assets"]
                    .as_array()
                    .unwrap()
                    .iter()
                    .all(|asset| asset["id"].as_str() != Some(&orphan.id)),
                "the catalog lists this ID again; inspect again"
            );
            install::ensure_orphan_resources_unreferenced(&catalog, &orphan.id, paths)?;
        }
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
        Err(error) => return Err(error.into()),
    }
    selection::ensure_not_selected(&paths.selection, &orphan.id)?;
    let actual = ownership::current(paths, &orphan.id)?;
    ensure!(
        [actual.files[0].is_some(), actual.files[1].is_some()] == orphan.existed,
        "orphan media presence changed; inspect again"
    );
    let resources = paths.resources(&orphan.id);
    match &orphan.proof {
        OrphanProof::Receipt(receipt) => ownership::verify(receipt, &actual)?,
        OrphanProof::Snapshots(snapshots, expected) => {
            if let Some(expected) = expected {
                ownership::verify(expected, &actual)?;
            }
            for (index, path) in resources.iter().enumerate() {
                if orphan.existed[index] {
                    let snapshot = snapshots[index]
                        .as_ref()
                        .context("orphan proof is missing")?;
                    ensure!(
                        transaction::files_equal(path, snapshot)?,
                        "orphan media changed since the preview; inspect again"
                    );
                }
            }
            // Keep durable identity proof if only part of the media can be
            // removed. Recording also rechecks the identities captured before
            // the snapshot comparisons and refuses conflicting receipts.
            ownership::record_proven(paths, &orphan.id, actual.clone(), false)?;
        }
    }
    for (path, expected) in resources.iter().zip(&actual.files) {
        discard_orphan_resource(paths, path, expected)?;
    }
    ownership::forget_absent(paths, &orphan.id)
}

fn discard_orphan_resource(
    paths: &Paths,
    path: &Path,
    expected: &Option<ownership::Stamp>,
) -> Result<()> {
    paths.safe_path(path)?;
    let actual = ownership::stamp(path)?;
    ensure!(
        actual.is_none() || ownership::same_stamp(&actual, expected),
        "orphan media identity changed before removal; inspect again"
    );
    transaction::remove_regular(path)
}

fn discard_retry(paths: &Paths, candidate: &Candidate) -> Result<()> {
    let current = inspect_retry(paths, &candidate.id, &candidate.path)?;
    ensure!(
        same_stamps(&current.stamps, &candidate.stamps),
        "cleanup contents changed; inspect again"
    );
    for item in current
        .stamps
        .iter()
        .filter(|s| !s.directory && s.name != RECORD)
    {
        let path = candidate.path.join(&item.name);
        paths.safe_path(&path)?;
        let now = fs::symlink_metadata(&path)?;
        ensure!(
            now.is_file() && Stamp::from_metadata(item.name.clone(), &now).same_identity(item),
            "cleanup file changed before removal"
        );
        transaction::remove_regular(&path)?;
    }
    let mut directories: Vec<_> = current
        .stamps
        .iter()
        .filter(|s| s.directory && !s.name.is_empty())
        .collect();
    directories.sort_by_key(|s| std::cmp::Reverse(s.name.len()));
    for item in directories {
        let path = candidate.path.join(&item.name);
        paths.safe_path(&path)?;
        let now = fs::symlink_metadata(&path)?;
        ensure!(
            now.is_dir() && Stamp::from_metadata(item.name.clone(), &now).matches_original(item),
            "cleanup directory changed before removal"
        );
        fs::remove_dir(&path)?;
        transaction::sync_parent(&path)?;
    }
    let remaining = stamps(paths, &candidate.path)?;
    ensure!(
        remaining
            .first()
            .zip(current.stamps.first())
            .is_some_and(|(root, original)| root.matches_original(original)),
        "cleanup root changed before removal"
    );
    ensure!(
        remaining
            .iter()
            .all(|s| s.name.is_empty() || (!s.directory && s.name == RECORD)),
        "unexpected file appeared during cleanup"
    );
    transaction::remove_regular(&candidate.path.join(RECORD))?;
    fs::remove_dir(&candidate.path)?;
    transaction::sync_parent(&candidate.path)?;
    Ok(())
}

fn prepare_ownership(paths: &Paths, candidate: &Candidate) -> Result<()> {
    ensure!(
        same_stamps(&stamps(paths, &candidate.path)?, &candidate.stamps),
        "cleanup entry changed; inspect again"
    );
    let record_path = candidate.path.join(RECORD);
    paths.safe_path(&record_path)?;
    if candidate.kind == "transaction" && !record_path.try_exists()? {
        // Persist surviving resource ownership before discarding the snapshots
        // that prove it. A retry already completed this step before its record.
        transaction::preserve_ownership(paths, &candidate.id)?;
    }
    Ok(())
}

fn discard(paths: &Paths, candidate: &Candidate) -> Result<()> {
    if candidate.retry {
        return discard_retry(paths, candidate);
    }
    prepare_ownership(paths, candidate)?;
    let record_path = candidate.path.join(RECORD);
    let record = Record {
        version: 2,
        id: candidate.id.clone(),
        kind: candidate.kind.clone(),
        root: candidate
            .stamps
            .first()
            .context("cleanup root was not inspected")?
            .clone(),
        entries: candidate
            .stamps
            .iter()
            .filter(|s| !s.name.is_empty() && s.name != RECORD)
            .cloned()
            .collect(),
    };
    transaction::atomic_bytes(&record_path, &serde_json::to_vec_pretty(&record)?)?;
    if candidate.kind == "transaction" {
        transaction::cleanup_detach_latest(paths, &candidate.id)?;
    }
    let gc = paths.state.join("cleanup");
    paths.safe_path(&gc)?;
    fs::create_dir_all(&gc)?;
    transaction::sync_parent(&gc)?;
    let target = gc.join(&candidate.id);
    paths.safe_path(&target)?;
    ensure!(!target.try_exists()?, "cleanup destination already exists");
    paths.safe_path(&candidate.path)?;
    let source_meta = fs::symlink_metadata(&candidate.path)?;
    let expected_root = candidate
        .stamps
        .first()
        .context("cleanup root was not inspected")?;
    ensure!(
        source_meta.is_dir()
            && Stamp::from_metadata(String::new(), &source_meta).matches_original(expected_root),
        "cleanup directory was replaced"
    );
    let prepared = stamps(paths, &candidate.path)?;
    ensure!(
        same_stamps(
            prepared
                .iter()
                .filter(|s| !s.name.is_empty() && s.name != RECORD),
            candidate
                .stamps
                .iter()
                .filter(|s| !s.name.is_empty() && s.name != RECORD)
        ),
        "cleanup files changed while finalization was prepared"
    );
    fs::rename(&candidate.path, &target)?;
    transaction::sync_parent(&candidate.path)?;
    transaction::sync_parent(&target)?;
    let retry = inspect_retry(paths, &candidate.id, &target)?;
    ensure!(
        retry.stamps.len() == prepared.len()
            && retry
                .stamps
                .iter()
                .zip(&prepared)
                .all(|(current, original)| current.matches_original(original)),
        "cleanup files changed while the directory was moved"
    );
    discard_retry(paths, &retry)
}

/// The transaction is already committed/resolved; cleanup failure must never
/// turn its success into an import failure or initiate another rollback.
pub(super) fn finish_transaction(paths: &Paths, id: &str) -> CleanupOutcome {
    let path = paths.state.join("backups").join(id);
    let result =
        inspect_transaction(paths, id, &path).and_then(|candidate| discard(paths, &candidate));
    if let Err(error) = result {
        eprintln!("[phonto cleanup] transaction {id}: {error:#}");
    }
    outcome(paths, id)
}

pub(super) fn outcome(paths: &Paths, id: &str) -> CleanupOutcome {
    let pending = [
        paths.state.join("backups").join(id),
        paths.state.join("cleanup").join(id),
    ]
    .iter()
    .any(|path| path.try_exists().unwrap_or(true));
    CleanupOutcome {
        pending,
        detail: pending.then(|| {
            "The operation completed, but its temporary recovery files still need cleanup.".into()
        }),
    }
}

pub(super) fn apply(paths: &Paths, expected_token: &str) -> Result<MaintenanceReport> {
    let _lock = transaction::Lock::acquire(paths)?;
    super::uninstall::require_ready(paths)?;
    apply_locked(paths, Some(expected_token), true)
}

pub(super) fn apply_locked(
    paths: &Paths,
    expected_token: Option<&str>,
    include_orphans: bool,
) -> Result<MaintenanceReport> {
    let plan = build_plan(paths, include_orphans)?;
    if let Some(token) = expected_token {
        ensure!(
            token == plan.report.plan_token,
            "cleanup plan changed; preview again"
        );
    }
    // Establish live-resource proof from every eligible transaction before
    // deleting any of them. An older backup may not match current media until
    // a later candidate has recorded its matching proof. Final discard repeats
    // these checks and reports any errors that remain after this preparation.
    for candidate in plan
        .candidates
        .iter()
        .filter(|candidate| !candidate.retry && candidate.kind == "transaction")
    {
        let _ = prepare_ownership(paths, candidate);
    }
    let mut errors = Vec::new();
    // Orphans proven by historical snapshots must go before the backups that
    // hold those snapshots; a receipt recorded above is forgotten with them.
    for orphan in &plan.orphans {
        if let Err(error) = discard_orphan(paths, orphan) {
            errors.push(format!(
                "Cleanup of orphaned media {} is incomplete: {error:#}",
                orphan.id
            ));
        }
    }
    for candidate in &plan.candidates {
        if let Err(error) = discard(paths, candidate) {
            errors.push(format!(
                "Cleanup of {} is incomplete: {error:#}",
                candidate.id
            ));
        }
    }
    let mut report = build_plan(paths, include_orphans)?.report;
    if !errors.is_empty() {
        report.cleanup_pending = true;
        report.blockers.extend(errors);
    }
    Ok(report)
}

/// Snapshots of terminal transactions only: media referenced by an unfinished
/// journal belongs to recovery, never to orphan accounting.
pub(super) fn historical_resources(paths: &Paths) -> Result<Vec<transaction::ResourceProof>> {
    let mut result = Vec::new();
    for (id, path) in children(paths, &paths.state.join("backups"))? {
        if id == ".DS_Store" {
            continue;
        }
        paths.safe_path(&path)?;
        if !transaction::cleanup_terminal(paths, &id).unwrap_or(false) {
            continue;
        }
        if let Ok(resources) = transaction::validated_resources(paths, &id) {
            result.extend(resources);
        }
    }
    Ok(result)
}

#[cfg(test)]
mod orphan_resource_tests {
    use super::*;

    #[test]
    fn orphan_resource_cleanup_preserves_replacements_and_receipt_after_partial_removal() {
        let root = tempfile::tempdir().unwrap();
        let paths = Paths::new(root.path().to_path_buf());
        fs::create_dir_all(&paths.videos).unwrap();
        fs::create_dir_all(&paths.thumbnails).unwrap();
        let id = "B3852E94-5391-4FB2-A99D-F7018147738C";
        let [video, thumbnail] = paths.resources(id);
        fs::write(&video, b"video").unwrap();
        fs::write(&thumbnail, b"thumbnail").unwrap();
        let expected = ownership::current(&paths, id).unwrap();
        ownership::record_proven(&paths, id, expected.clone(), false).unwrap();
        let ledger = fs::read(paths.state.join(ownership::FILE)).unwrap();

        // The second resource is restored as a different file with the same
        // contents after deletion of the first resource has completed.
        discard_orphan_resource(&paths, &video, &expected.files[0]).unwrap();
        let original = root.path().join("original-thumbnail.png");
        fs::rename(&thumbnail, &original).unwrap();
        fs::write(&thumbnail, b"thumbnail").unwrap();
        let replacement = ownership::stamp(&thumbnail).unwrap();
        assert!(!ownership::same_stamp(&replacement, &expected.files[1]));

        let result = discard_orphan_resource(&paths, &thumbnail, &expected.files[1]);
        assert!(result.is_err(), "cleanup must retain changed media");
        assert!(!video.exists());
        assert_eq!(fs::read(&thumbnail).unwrap(), b"thumbnail");
        assert!(ownership::same_stamp(
            &ownership::stamp(&thumbnail).unwrap(),
            &replacement
        ));
        assert_eq!(fs::read(&original).unwrap(), b"thumbnail");
        assert_eq!(fs::read(paths.state.join(ownership::FILE)).unwrap(), ledger);
    }

    #[test]
    fn snapshot_orphan_cleanup_retains_media_when_receipt_cannot_be_saved() {
        let root = tempfile::tempdir().unwrap();
        let paths = Paths::new(root.path().to_path_buf());
        fs::create_dir_all(&paths.videos).unwrap();
        fs::create_dir_all(&paths.thumbnails).unwrap();
        fs::create_dir_all(paths.selection.parent().unwrap()).unwrap();
        plist::to_file_xml(
            &paths.selection,
            &serde_json::json!({
                "SystemDefault": {"Choices": [{"Provider": "com.apple.wallpaper.choice.image"}]}
            }),
        )
        .unwrap();
        let id = "B3852E94-5391-4FB2-A99D-F7018147738C";
        let resources = paths.resources(id);
        let snapshots = [
            root.path().join("video-proof"),
            root.path().join("thumbnail-proof"),
        ];
        for (resource, snapshot) in resources.iter().zip(&snapshots) {
            fs::write(resource, b"original managed media").unwrap();
            fs::copy(resource, snapshot).unwrap();
        }
        // An existing directory cannot be used as the ownership ledger. All
        // live media and byte-equal snapshot proof must survive that failure.
        fs::create_dir_all(paths.state.join(ownership::FILE)).unwrap();
        let orphan = OrphanMedia {
            id: id.to_owned(),
            existed: [true; 2],
            bytes: 44,
            proof: OrphanProof::Snapshots(snapshots.clone().map(Some), None),
            problems: Vec::new(),
        };

        assert!(discard_orphan(&paths, &orphan).is_err());
        for resource in &resources {
            assert!(
                resource.is_file(),
                "unrecorded orphan media must be retained"
            );
            assert_eq!(fs::read(resource).unwrap(), b"original managed media");
        }
        for snapshot in snapshots {
            assert_eq!(fs::read(snapshot).unwrap(), b"original managed media");
        }
    }
}
