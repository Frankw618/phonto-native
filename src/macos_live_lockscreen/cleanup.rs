//! Explicit historical cleanup and best-effort transaction finalization.
//! Readers never create a directory or lock. Mutation callers hold operation.lock.

mod inspection;
use inspection::{
    Retiring, durable_generation_entries, ensure_generation_unreferenced,
    inspect_durable_generation, inspect_durable_staging, inspect_legacy, inspect_retry,
    inspect_transaction,
};
mod retirement;
#[cfg(test)]
use retirement::discard_orphan_resource;
use retirement::{discard, discard_orphan, prepare_ownership};
mod orphans;
pub(super) use orphans::*;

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
    "publish-video.mov",
    "publish-thumbnail.png",
    "retired-video.mov",
    "retired-thumbnail.png",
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

/// A private capability trial has an exact random suffix and one known output name.
fn trial_directory(name: &str) -> bool {
    name.strip_prefix("layer-trial-")
        .is_some_and(|s| s.len() == 6 && s.bytes().all(|b| b.is_ascii_alphanumeric()))
}

/// The system thumbnail generator writes inside the leased staging directory.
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
    #[serde(default, skip_serializing_if = "Option::is_none")]
    owner_id: Option<String>,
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
    durable_bytes: u64,
    owner_id: Option<String>,
}
impl Candidate {
    fn bytes(&self) -> Result<u64> {
        self.stamps
            .iter()
            .filter(|s| !s.directory)
            .try_fold(self.durable_bytes, |total, stamp| {
                total
                    .checked_add(stamp.bytes)
                    .context("cleanup size overflow")
            })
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

fn valid_id(id: &str) -> bool {
    id.len() > 4
        && id.len() < 100
        && id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
        && (id.starts_with("txn-")
            || id.starts_with("setup-")
            || id.starts_with("stage-")
            || id.starts_with("generation-"))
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
                (staging_thumbnail_directory(directory) && file == "new-video.mov.png")
                    || (trial_directory(directory) && file == "trial.mov")
            })
    } else if matches!(kind, "durable_staging" | "durable_generation") {
        [
            "video.mov",
            "thumbnail.png",
            "record.json",
            super::durable::STAGING_RECORD,
        ]
        .contains(&name)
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
                    || (kind == UNPUBLISHED_STAGING
                        && (staging_thumbnail_directory(&item.name) || trial_directory(&item.name)))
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
            "transaction"
                | "legacy_setup"
                | "durable_staging"
                | "durable_generation"
                | UNPUBLISHED_STAGING
        ),
        "unknown cleanup record kind"
    );
    if matches!(
        record.kind.as_str(),
        "durable_staging" | "durable_generation"
    ) {
        install::canonical_id(
            record
                .owner_id
                .as_deref()
                .context("durable staging cleanup owner is missing")?,
        )?;
    } else {
        ensure!(record.owner_id.is_none(), "unexpected cleanup owner claim");
    }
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

/// A committed wallpaper deletion also owns disposal of its proved unfinished
/// durable copies. Reuse cleanup's existing identity-pinned, record-last retry
/// protocol; never infer an owner from a directory name.
pub(super) fn finish_asset_staging(paths: &Paths, owner: &str) -> Result<()> {
    install::canonical_id(owner)?;
    for (folder, retry) in [(super::durable::STAGING_ROOT, false), ("cleanup", true)] {
        for (id, path) in children(paths, &paths.state.join(folder))? {
            if id == ".DS_Store" {
                continue;
            }
            if retry && !id.starts_with("stage-") && !id.starts_with("generation-") {
                continue;
            }
            let owner_hint = if retry {
                read_record(&path, &id)
                    .ok()
                    .filter(|record| {
                        matches!(
                            record.kind.as_str(),
                            "durable_staging" | "durable_generation"
                        )
                    })
                    .and_then(|record| record.owner_id)
            } else {
                super::durable::staging_owner_hint(paths, &path)
            };
            if owner_hint.as_deref() != Some(owner) {
                // Unassociated/other-owner files remain visible to explicit
                // Storage & Cleanup; they cannot strand this asset's deletion.
                continue;
            }
            let candidate = if retry {
                inspect_retry(paths, &id, &path)
            } else {
                inspect_durable_staging(paths, &id, &path)
            }
            .context("Unproven resource staging remains; inspect Storage & Cleanup.")?;
            if candidate.owner_id.as_deref() == Some(owner) {
                discard(paths, &candidate)?;
            }
        }
    }
    Ok(())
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

fn build_plan(paths: &Paths, include_orphans: bool) -> Result<Plan> {
    build_inventory(paths, include_orphans, None)
}
fn build_inventory(
    paths: &Paths,
    include_orphans: bool,
    retiring: Option<&Retiring>,
) -> Result<Plan> {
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
        (super::durable::STAGING_ROOT, "durable_staging"),
        (super::durable::ROOT, "durable_generation"),
    ] {
        let parent = paths.state.join(folder);
        let inspected_entries = if kind == "durable_generation" {
            durable_generation_entries(paths, retiring)
        } else {
            children(paths, &parent)
        };
        let entries = match inspected_entries {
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
                "durable_staging" => inspect_durable_staging(paths, &name, &path),
                "durable_generation" => inspect_durable_generation(paths, &name, &path),
                _ => inspect_retry(paths, &name, &path),
            };
            let (bytes, disposition, reason, id, item_kind) = match inspected {
                Ok(candidate) => {
                    fingerprint.extend(serde_json::to_vec(&candidate.stamps)?);
                    let bytes = candidate.bytes()?;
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
        super::catalog::parse(&super::catalog::read(&paths.manifest)?)?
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

pub(super) fn preview_during_uninstall(
    paths: &Paths,
    retiring: &Retiring,
) -> Result<MaintenanceReport> {
    Ok(build_inventory(paths, false, Some(retiring))?.report)
}

/// Backup inventory only. Uninstall accounts for orphaned media itself.
pub(super) fn preview_backups(paths: &Paths) -> Result<MaintenanceReport> {
    Ok(build_plan(paths, false)?.report)
}

/// The transaction is already committed/resolved; cleanup failure must never
/// turn its success into an import failure or initiate another rollback.
pub(super) fn finish_transaction(paths: &Paths, id: &str) -> CleanupOutcome {
    let path = paths.state.join("backups").join(id);
    let result =
        inspect_transaction(paths, id, &path).and_then(|candidate| discard(paths, &candidate));
    if let Err(error) = result {
        super::diagnostics::stderr(format_args!("[phonto cleanup] transaction {id}: {error:#}"));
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
    if expected_token.is_some_and(|token| token != plan.report.plan_token) {
        return Err(super::protocol::failure(
            super::protocol::ErrorCode::CatalogChanged,
            "Cleanup preview changed. Review a fresh preview before continuing.",
        ));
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
        if fs::symlink_metadata(&candidate.path)
            .is_err_and(|error| error.kind() == std::io::ErrorKind::NotFound)
        {
            // A preceding committed deletion can finish its associated staging
            // through the same pinned cleanup protocol during this batch.
            continue;
        }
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
