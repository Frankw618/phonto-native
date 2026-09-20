//! Complete, journaled removal of this user's Phonto wallpaper data.
//!
//! Media backups exist only until the bulk catalog commit. A durable maintenance
//! marker keeps every normal writer out until the independent app uninstaller
//! has finished. Apple selection is always read-only.
use super::{
    cleanup,
    install::{self, Paths},
    ownership,
    protocol::{self, ErrorCode, MaintenanceItem, MaintenanceReport},
    selection, transaction,
};
use anyhow::{Context, Result, ensure};
use objc2_foundation::{NSNumber, NSString, NSURL, NSURLVolumeAvailableCapacityKey};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::{
    collections::{BTreeMap, BTreeSet},
    fs,
    os::unix::fs::MetadataExt,
    path::{Path, PathBuf},
};
use uuid::Uuid;

const VERSION: u32 = 4;
const SPACE_MARGIN: u64 = 16 * 1024 * 1024;
const MARKER: &str = "maintenance.json";

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
enum Phase {
    Prepared,
    Applying,
    RollingBack,
    Committed,
    Finalizing,
    Complete,
    Restored,
}
impl Phase {
    fn recoverable(self) -> bool {
        matches!(
            self,
            Self::Prepared | Self::Applying | Self::RollingBack | Self::Restored
        )
    }
    fn name(self) -> &'static str {
        match self {
            Self::Prepared => "prepared",
            Self::Applying => "applying",
            Self::RollingBack => "rolling_back",
            Self::Committed => "committed",
            Self::Finalizing => "finalizing",
            Self::Complete => "complete",
            Self::Restored => "restored",
        }
    }
}

#[derive(Clone, Debug, Serialize, Deserialize)]
struct Resource {
    id: String,
    existed: [bool; 2],
    /// Orphans require a separately validated historical catalog and media proof.
    orphan: bool,
    #[serde(default)]
    backup_stamps: [Option<Value>; 2],
}

#[derive(Serialize, Deserialize)]
struct Marker {
    version: u32,
    transaction_id: String,
    #[serde(default)]
    state_cleanup: bool,
    #[serde(default)]
    resources: Vec<Resource>,
    #[serde(default)]
    restored_cleanup: bool,
    #[serde(default)]
    directory_identity: [u64; 2],
    #[serde(default)]
    cleanup_files: BTreeMap<String, Value>,
}

#[derive(Serialize, Deserialize)]
struct Journal {
    version: u32,
    operation: String,
    id: String,
    phase: Phase,
    manifest_existed: bool,
    resources: Vec<Resource>,
    directory_identity: [u64; 2],
}

struct Plan {
    before: Option<Vec<u8>>,
    after: Option<Vec<u8>>,
    selection: Option<Vec<u8>>,
    resources: Vec<Resource>,
    report: MaintenanceReport,
    fingerprints: Vec<Value>,
}

fn marker_path(paths: &Paths) -> PathBuf {
    paths.state.join(MARKER)
}
fn transaction_dir(paths: &Paths, id: &str) -> Result<PathBuf> {
    ensure!(
        id.starts_with("txn-")
            && id.len() > 4
            && id.len() < 100
            && id
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_')),
        "invalid uninstall transaction ID"
    );
    let path = paths.state.join("uninstall").join(id);
    paths.safe_path(&path)?;
    Ok(path)
}
fn resource_backup(dir: &Path, resource: &Resource, index: usize) -> PathBuf {
    dir.join(format!(
        "{}-{}",
        resource.id,
        ["video.mov", "thumbnail.png"][index]
    ))
}

pub(super) fn maintenance_state(paths: &Paths) -> Result<bool> {
    paths.safe_path(&marker_path(paths))?;
    match fs::symlink_metadata(marker_path(paths)) {
        Ok(metadata) => {
            ensure!(
                metadata.is_file(),
                "maintenance marker is not a regular file"
            );
            Ok(true)
        }
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(false),
        Err(error) => Err(error.into()),
    }
}

pub(super) fn require_ready(paths: &Paths) -> Result<()> {
    if maintenance_state(paths)? {
        return Err(protocol::failure(
            ErrorCode::MaintenanceRequired,
            "Phonto uninstallation is unfinished. Continue it or recover its uncommitted transaction before making other changes.",
        ));
    }
    Ok(())
}

fn read_transaction(paths: &Paths) -> Result<Option<(PathBuf, Journal)>> {
    if !maintenance_state(paths)? {
        return Ok(None);
    }
    let marker: Marker = serde_json::from_slice(&fs::read(marker_path(paths))?)
        .context("invalid uninstall maintenance marker")?;
    ensure!(
        marker.version == VERSION,
        "unsupported uninstall maintenance version"
    );
    let dir = transaction_dir(paths, &marker.transaction_id)?;
    paths.safe_path(&dir.join("journal.json"))?;
    if marker.state_cleanup || marker.restored_cleanup {
        for resource in &marker.resources {
            install::canonical_id(&resource.id)?;
        }
        return Ok(Some((
            dir,
            Journal {
                version: VERSION,
                operation: "uninstall".to_owned(),
                id: marker.transaction_id,
                phase: if marker.state_cleanup {
                    Phase::Complete
                } else {
                    Phase::Restored
                },
                manifest_existed: paths.manifest.exists(),
                resources: marker.resources,
                directory_identity: marker.directory_identity,
            },
        )));
    }
    let journal: Journal = serde_json::from_slice(&fs::read(dir.join("journal.json"))?)
        .context("invalid uninstall journal")?;
    ensure!(
        journal.version == VERSION
            && journal.operation == "uninstall"
            && journal.id == marker.transaction_id,
        "unsupported uninstall journal"
    );
    let mut ids = BTreeSet::new();
    for resource in &journal.resources {
        install::canonical_id(&resource.id)?;
        ensure!(ids.insert(&resource.id), "duplicate uninstall resource ID");
        for index in 0..2 {
            paths.safe_path(&resource_backup(&dir, resource, index))?;
        }
    }
    for name in ["before.json", "after.json", "selection.plist"] {
        paths.safe_path(&dir.join(name))?;
    }
    validate_snapshots(paths, &dir, &journal)?;
    Ok(Some((dir, journal)))
}

fn save_journal(paths: &Paths, dir: &Path, journal: &Journal) -> Result<()> {
    check_directory(paths, dir, journal)?;
    safe_write(
        paths,
        &dir.join("journal.json"),
        &serde_json::to_vec_pretty(journal)?,
    )
}

fn check_directory(paths: &Paths, dir: &Path, journal: &Journal) -> Result<()> {
    paths.safe_path(dir)?;
    let metadata = fs::symlink_metadata(dir)?;
    ensure!(
        same_directory_identity(journal.directory_identity, &metadata),
        "uninstall transaction directory was replaced"
    );
    Ok(())
}

fn safe_write(paths: &Paths, target: &Path, bytes: &[u8]) -> Result<()> {
    paths.safe_path(target)?;
    transaction::atomic_bytes(target, bytes)
}
fn safe_remove(paths: &Paths, target: &Path) -> Result<()> {
    paths.safe_path(target)?;
    transaction::remove_regular(target)
}
fn safe_remove_dir(paths: &Paths, target: &Path) -> Result<()> {
    paths.safe_path(target)?;
    fs::remove_dir(target)?;
    transaction::sync_parent(target)
}
fn safe_copy_synced(paths: &Paths, source: &Path, target: &Path) -> Result<()> {
    paths.safe_path(source)?;
    paths.safe_path(target)?;
    transaction::copy_synced(source, target)
}
fn safe_atomic_copy(paths: &Paths, source: &Path, target: &Path) -> Result<()> {
    paths.safe_path(source)?;
    paths.safe_path(target)?;
    transaction::atomic_copy(source, target)
}

fn file_bytes(path: &Path) -> Result<u64> {
    match fs::symlink_metadata(path) {
        Ok(meta) => {
            ensure!(
                meta.is_file() && !meta.file_type().is_symlink(),
                "unsafe uninstall resource: {}",
                path.display()
            );
            Ok(meta.len())
        }
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(0),
        Err(error) => Err(error.into()),
    }
}

fn snapshot_file(path: &Path) -> Result<Value> {
    match fs::symlink_metadata(path) {
        Ok(meta) => {
            ensure!(
                meta.is_file() && !meta.file_type().is_symlink(),
                "unsafe maintenance file"
            );
            Ok(serde_json::json!([
                meta.dev(),
                meta.ino(),
                meta.len(),
                meta.mtime(),
                meta.mtime_nsec(),
                meta.ctime(),
                meta.ctime_nsec()
            ]))
        }
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(Value::Null),
        Err(error) => Err(error.into()),
    }
}

/// `snapshot_file` records `[device, inode, length, mtime, mtime_nsec, ctime,
/// ctime_nsec]`. Only two arrays of exactly that shape can match, so a missing
/// file (`null`) or an unrecognized record never passes as unchanged. Element 0
/// is never compared: macOS renumbers `st_dev` across boots (see
/// `ownership::Stamp`).
const FILE_IDENTITY_FIELDS: usize = 7;

fn same_file_identity(recorded: &Value, live: &Value) -> bool {
    match (recorded.as_array(), live.as_array()) {
        (Some(recorded), Some(live)) => {
            recorded.len() == FILE_IDENTITY_FIELDS
                && live.len() == FILE_IDENTITY_FIELDS
                && recorded[1..] == live[1..]
        }
        _ => false,
    }
}

/// `[device, inode]` as the journal and marker record it; only the inode counts.
fn same_directory_identity(recorded: [u64; 2], meta: &fs::Metadata) -> bool {
    meta.is_dir() && meta.ino() == recorded[1]
}

fn token(value: &Value) -> Result<String> {
    Ok(Uuid::new_v5(&Uuid::NAMESPACE_OID, &serde_json::to_vec(value)?).to_string())
}
fn expect_token(actual: &str, expected: &str) -> Result<()> {
    if actual != expected {
        return Err(protocol::failure(
            ErrorCode::CatalogChanged,
            "Uninstall preview changed. Review a fresh preview before continuing.",
        ));
    }
    Ok(())
}

fn add_bytes(left: u64, right: u64) -> Result<u64> {
    left.checked_add(right)
        .context("uninstall storage size overflow")
}

fn available_bytes(path: &Path) -> Result<u64> {
    let existing = path
        .ancestors()
        .find(|p| p.exists())
        .context("cannot locate backup volume")?;
    let url = NSURL::fileURLWithPath(&NSString::from_str(
        existing.to_str().context("backup path is not UTF-8")?,
    ));
    let mut value = None;
    // Foundation documents this resource key as an NSNumber containing bytes.
    unsafe { url.getResourceValue_forKey_error(&mut value, NSURLVolumeAvailableCapacityKey) }
        .map_err(|error| anyhow::anyhow!("cannot inspect backup volume capacity: {error}"))?;
    let value = value.context("backup volume did not report available capacity")?;
    let number = value
        .downcast_ref::<NSNumber>()
        .context("invalid backup volume capacity")?;
    Ok(number.unsignedLongLongValue())
}

fn current_plan(paths: &Paths, available: Option<u64>) -> Result<Plan> {
    paths.check()?;
    let mut report = cleanup::preview_backups(paths)?;
    let cleanup_token = report.plan_token.clone();
    let before = match fs::read(&paths.manifest) {
        Ok(bytes) => Some(bytes),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => None,
        Err(error) => return Err(error.into()),
    };
    let mut catalog: Value = match &before {
        Some(bytes) => serde_json::from_slice(bytes).context("invalid Apple wallpaper catalog")?,
        None => serde_json::json!({"assets":[],"categories":[]}),
    };
    install::validate_catalog(&catalog)?;
    let receipts = ownership::read(paths)?;
    let mut resources = BTreeMap::<String, Resource>::new();
    for asset in catalog["assets"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|asset| install::own(asset))
    {
        let id = asset["id"].as_str().context("Phonto asset has no ID")?;
        install::canonical_id(id)?;
        install::ensure_owned(asset, id, paths)?;
        // Drift is a reviewable blocker naming the asset, not a preview error:
        // the user can confirm ownership in the library and review again.
        if let Err(error) = ownership::verify_existing(paths, id) {
            report.blockers.push(format!(
                "Phonto wallpaper {id} no longer matches its ownership record ({error:#}). Confirm its ownership in the wallpaper library, then review again."
            ));
        }
        let mut existed = [false; 2];
        for (index, path) in paths.resources(id).iter().enumerate() {
            paths.safe_path(path)?;
            existed[index] = transaction::regular_exists(path)?;
        }
        resources.insert(
            id.to_owned(),
            Resource {
                id: id.to_owned(),
                existed,
                orphan: false,
                backup_stamps: [None, None],
            },
        );
    }
    // UUID filenames alone are not provenance. Receipts and validated old
    // snapshots prove an orphan; anything that no longer matches is a blocker
    // naming the resource rather than a preview failure.
    for orphan in cleanup::orphan_media(paths, &catalog, &receipts)? {
        if resources.contains_key(&orphan.id) {
            continue;
        }
        if !orphan.problems.is_empty() {
            report.blockers.push(format!(
                "Historical Phonto resource {} needs inspection before complete uninstall: {}.",
                orphan.id,
                orphan.problems.join("; ")
            ));
            continue;
        }
        resources.insert(
            orphan.id.clone(),
            Resource {
                id: orphan.id,
                existed: orphan.existed,
                orphan: true,
                backup_stamps: [None, None],
            },
        );
    }
    let resources: Vec<Resource> = resources.into_values().collect();
    if before.is_none() && !resources.is_empty() {
        report.blockers.push("The system catalog is missing while historical managed media remains. Restore or inspect the catalog before uninstalling.".to_owned());
    }
    let ids: Vec<String> = resources.iter().map(|v| v.id.clone()).collect();
    install::ensure_resources_unshared(&catalog, &ids, paths)?;
    if let Some(category) = catalog["categories"]
        .as_array()
        .unwrap()
        .iter()
        .find(|c| c["id"].as_str() == Some(install::CATEGORY))
    {
        install::ensure_category_removable(category)?;
    }
    let selection = if resources.is_empty() {
        None
    } else {
        let selected = selection::load(&paths.selection)?;
        for resource in &resources {
            if selected.selected(&resource.id) {
                report.blockers.push(format!("Phonto wallpaper {} is still selected for a wallpaper or screen saver. Choose another item in System Settings first.", resource.id));
            }
        }
        Some(selected.bytes)
    };
    catalog["assets"]
        .as_array_mut()
        .unwrap()
        .retain(|asset| !install::own(asset));
    catalog["categories"]
        .as_array_mut()
        .unwrap()
        .retain(|category| category["id"].as_str() != Some(install::CATEGORY));
    let after = before
        .as_ref()
        .map(|_| serde_json::to_vec_pretty(&catalog))
        .transpose()?;
    report.managed_count = resources.iter().filter(|r| !r.orphan).count();
    report.managed_bytes = 0;
    let mut fingerprints = Vec::new();
    for resource in &resources {
        let mut bytes = 0;
        for path in paths.resources(&resource.id) {
            bytes = add_bytes(bytes, file_bytes(&path)?)?;
            fingerprints.push(snapshot_file(&path)?);
        }
        report.managed_bytes = add_bytes(report.managed_bytes, bytes)?;
        report.items.push(MaintenanceItem {
            id: resource.id.clone(),
            kind: if resource.orphan {
                "orphan_media"
            } else {
                "managed_wallpaper"
            }
            .to_owned(),
            bytes,
            disposition: "remove".to_owned(),
            reason: None,
        });
    }
    report.reclaimable_bytes = add_bytes(report.reclaimable_bytes, report.managed_bytes)?;
    let snapshots = before.as_ref().map_or(0, |v| v.len() as u64)
        + after.as_ref().map_or(0, |v| v.len() as u64);
    let required = add_bytes(add_bytes(report.managed_bytes, snapshots)?, SPACE_MARGIN)?;
    let capacity = available
        .map(Ok)
        .unwrap_or_else(|| available_bytes(&paths.state))?;
    if capacity < required {
        report.blockers.push(format!("Insufficient temporary backup space: need at least {required} bytes; {capacity} bytes are available. No wallpaper data has been changed."));
    }
    inspect_state_layout(paths, None, &mut report)?;
    report.plan_token = token(&serde_json::json!({
        "action":"uninstall", "before":before, "selection":selection, "resources":resources,
        "files":fingerprints, "cleanup":cleanup_token, "ownership": receipts,
        "ownership_file":snapshot_file(&paths.state.join(ownership::FILE))?,
    }))?;
    Ok(Plan {
        before,
        after,
        selection,
        resources,
        report,
        fingerprints,
    })
}

fn inspect_state_layout(
    paths: &Paths,
    current: Option<&str>,
    report: &mut MaintenanceReport,
) -> Result<()> {
    if !paths.state.exists() {
        return Ok(());
    }
    for entry in fs::read_dir(&paths.state)? {
        let entry = entry?;
        let name = entry.file_name();
        let name = name.to_string_lossy();
        paths.safe_path(&entry.path())?;
        if !matches!(
            name.as_ref(),
            "backups"
                | "setup-backups"
                | "cleanup"
                | ".DS_Store"
                | "latest"
                | "operation.lock"
                | MARKER
                | "uninstall"
                | ownership::FILE
        ) {
            report.blockers.push(format!(
                "Unrecognized file in Phonto application data: {name}."
            ));
        }
    }
    let root = paths.state.join("uninstall");
    if root.exists() {
        for entry in fs::read_dir(&root)? {
            let entry = entry?;
            paths.safe_path(&entry.path())?;
            if Some(entry.file_name().to_string_lossy().as_ref()) != current {
                report.blockers.push("Unrecognized or unpublished uninstall transaction requires inspection before cleanup.".to_owned());
            }
        }
    }
    Ok(())
}

fn validate_snapshots(paths: &Paths, dir: &Path, journal: &Journal) -> Result<()> {
    check_directory(paths, dir, journal)?;
    for name in ["before.json", "after.json", "journal.json"] {
        paths.safe_path(&dir.join(name))?;
    }
    let (before, after): (Value, Value) = if journal.manifest_existed {
        (
            serde_json::from_slice(&fs::read(dir.join("before.json"))?)?,
            serde_json::from_slice(&fs::read(dir.join("after.json"))?)?,
        )
    } else {
        ensure!(
            journal.resources.is_empty(),
            "uninstall journal has resources without a catalog"
        );
        return Ok(());
    };
    install::validate_catalog(&before)?;
    install::validate_catalog(&after)?;
    let mut expected = before.clone();
    let mut owned_ids = BTreeSet::new();
    for asset in before["assets"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|a| install::own(a))
    {
        let id = asset["id"].as_str().context("snapshot asset ID missing")?;
        install::canonical_id(id)?;
        install::ensure_owned(asset, id, paths)?;
        owned_ids.insert(id.to_owned());
    }
    let recorded_ids: BTreeSet<String> = journal
        .resources
        .iter()
        .filter(|r| !r.orphan)
        .map(|r| r.id.clone())
        .collect();
    ensure!(
        owned_ids == recorded_ids,
        "uninstall journal does not match owned snapshot assets"
    );
    for resource in journal.resources.iter().filter(|r| r.orphan) {
        ensure!(
            before["assets"]
                .as_array()
                .unwrap()
                .iter()
                .all(|a| a["id"].as_str() != Some(&resource.id)),
            "orphan ID collides with an existing catalog asset"
        );
        // Historical ownership evidence is copied separately and independently
        // validated, so later backup GC never removes the uninstall's proof.
        let proof_path = dir.join(format!("{}-ownership.json", resource.id));
        paths.safe_path(&proof_path)?;
        let proof: Value = serde_json::from_slice(&fs::read(proof_path)?)?;
        install::ensure_owned(&proof, &resource.id, paths)?;
    }
    install::ensure_resources_unshared(
        &before,
        &journal
            .resources
            .iter()
            .map(|r| r.id.clone())
            .collect::<Vec<_>>(),
        paths,
    )?;
    if let Some(category) = before["categories"]
        .as_array()
        .unwrap()
        .iter()
        .find(|c| c["id"].as_str() == Some(install::CATEGORY))
    {
        install::ensure_category_removable(category)?;
    }
    expected["assets"]
        .as_array_mut()
        .unwrap()
        .retain(|asset| !install::own(asset));
    expected["categories"]
        .as_array_mut()
        .unwrap()
        .retain(|category| category["id"].as_str() != Some(install::CATEGORY));
    ensure!(
        expected == after,
        "uninstall snapshot modifies unrelated catalog data"
    );
    Ok(())
}

fn check_catalog(paths: &Paths, dir: &Path, journal: &Journal, allow_before: bool) -> Result<()> {
    if !journal.manifest_existed {
        ensure!(
            !paths.manifest.exists(),
            "catalog appeared during uninstall"
        );
        return Ok(());
    }
    let current = fs::read(&paths.manifest)?;
    let after = fs::read(dir.join("after.json"))?;
    if journal.phase == Phase::Prepared {
        ensure!(
            current == fs::read(dir.join("before.json"))?,
            "catalog changed after uninstall preparation"
        );
        return Ok(());
    }
    ensure!(
        current == after || (allow_before && current == fs::read(dir.join("before.json"))?),
        "catalog changed outside the uninstall transaction; refusing to overwrite it"
    );
    Ok(())
}

fn check_selection(paths: &Paths, dir: &Path, journal: &Journal) -> Result<()> {
    if journal.resources.is_empty() {
        return Ok(());
    }
    let current = selection::load(&paths.selection)?;
    ensure!(
        current.bytes == fs::read(dir.join("selection.plist"))?,
        "wallpaper selection changed during uninstall"
    );
    ensure!(
        journal.resources.iter().all(|r| !current.selected(&r.id)),
        "a Phonto wallpaper is selected; uninstall refused"
    );
    Ok(())
}

fn check_resources(paths: &Paths, dir: &Path, journal: &Journal, allow_before: bool) -> Result<()> {
    check_directory(paths, dir, journal)?;
    for resource in &journal.resources {
        for (index, target) in paths.resources(&resource.id).iter().enumerate() {
            paths.safe_path(target)?;
            let exists = transaction::regular_exists(target)?;
            if journal.phase == Phase::Prepared {
                ensure!(
                    exists == resource.existed[index],
                    "resource presence changed after uninstall preparation"
                );
            }
            if exists {
                ensure!(
                    allow_before
                        && resource.existed[index]
                        && transaction::files_equal(
                            target,
                            &resource_backup(dir, resource, index)
                        )?,
                    "resource changed outside the uninstall transaction"
                );
            }
            if allow_before && resource.existed[index] {
                ensure!(
                    same_file_identity(
                        resource.backup_stamps[index]
                            .as_ref()
                            .context("uninstall backup identity missing")?,
                        &snapshot_file(&resource_backup(dir, resource, index))?
                    ),
                    "uninstall backup changed outside this transaction"
                );
                ensure!(
                    transaction::regular_exists(&resource_backup(dir, resource, index))?,
                    "uninstall recovery media is missing"
                );
            }
        }
    }
    Ok(())
}

fn maintenance_report(paths: &Paths, dir: &Path, journal: &Journal) -> Result<MaintenanceReport> {
    let mut report = cleanup::preview_backups(paths)?;
    let cleanup_token = report.plan_token.clone();
    report.cleanup_pending = journal.phase != Phase::Complete;
    report.managed_count = journal.resources.iter().filter(|r| !r.orphan).count();
    report.managed_bytes = 0;
    let mut fingerprints = Vec::new();
    for resource in &journal.resources {
        for (index, path) in paths.resources(&resource.id).iter().enumerate() {
            paths.safe_path(path)?;
            let backup = resource_backup(dir, resource, index);
            paths.safe_path(&backup)?;
            report.managed_bytes = add_bytes(report.managed_bytes, file_bytes(&backup)?)?;
            fingerprints.push(snapshot_file(path)?);
            fingerprints.push(snapshot_file(&backup)?);
        }
    }
    report.reclaimable_bytes = add_bytes(report.reclaimable_bytes, report.managed_bytes)?;
    report.items.push(MaintenanceItem {
        id: journal.id.clone(),
        kind: "uninstall_transaction".to_owned(),
        bytes: report.managed_bytes,
        disposition: if journal.phase.recoverable() {
            "recoverable"
        } else if journal.phase == Phase::Complete {
            "complete"
        } else {
            "continue"
        }
        .to_owned(),
        reason: Some(journal.phase.name().to_owned()),
    });
    inspect_state_layout(paths, Some(&journal.id), &mut report)?;
    report.plan_token = token(&serde_json::json!({
        "action":"uninstall_maintenance", "journal":journal, "catalog":fs::read(&paths.manifest).ok(),
        "selection":fs::read(&paths.selection).ok(), "resources":fingerprints,"cleanup":cleanup_token,
        "ownership":ownership::read(paths)?, "ownership_file":snapshot_file(&paths.state.join(ownership::FILE))?,
    }))?;
    Ok(report)
}

pub(super) fn preview(paths: &Paths) -> Result<MaintenanceReport> {
    if let Some((dir, journal)) = read_transaction(paths)? {
        return maintenance_report(paths, &dir, &journal);
    }
    Ok(current_plan(paths, None)?.report)
}

pub(super) fn execute(paths: &Paths, expected_token: &str) -> Result<MaintenanceReport> {
    execute_checked(paths, expected_token, None, |_| Ok(()))
}

fn execute_checked<F>(
    paths: &Paths,
    expected_token: &str,
    available: Option<u64>,
    mut checkpoint: F,
) -> Result<MaintenanceReport>
where
    F: FnMut(&str) -> Result<()>,
{
    let _lock = transaction::Lock::acquire(paths)?;
    if let Some((dir, mut journal)) = read_transaction(paths)? {
        let report = maintenance_report(paths, &dir, &journal)?;
        expect_token(&report.plan_token, expected_token)?;
        ensure!(
            !journal.phase.recoverable(),
            "unfinished uninstall must be explicitly recovered before continuing"
        );
        ensure!(
            report.blockers.is_empty(),
            "uninstall cleanup is blocked: {}",
            report.blockers.join(" ")
        );
        return finish_report(paths, &dir, &mut journal, &mut checkpoint);
    }
    transaction::preview_ready(paths)?;
    let mut plan = current_plan(paths, available)?;
    expect_token(&plan.report.plan_token, expected_token)?;
    ensure!(
        plan.report.blockers.is_empty(),
        "uninstall is blocked: {}",
        plan.report.blockers.join(" ")
    );
    let root = paths.state.join("uninstall");
    fs::create_dir_all(&root)?;
    let temporary = tempfile::Builder::new().prefix("txn-").tempdir_in(&root)?;
    let dir = temporary.path();
    let id = dir.file_name().unwrap().to_string_lossy().into_owned();
    if let Some(before) = &plan.before {
        safe_write(paths, &dir.join("before.json"), before)?;
    }
    if let Some(after) = &plan.after {
        safe_write(paths, &dir.join("after.json"), after)?;
    }
    if let Some(selection) = &plan.selection {
        safe_write(paths, &dir.join("selection.plist"), selection)?;
    }
    checkpoint("staging")?;
    for resource in &mut plan.resources {
        for (index, source) in paths.resources(&resource.id).iter().enumerate() {
            if resource.existed[index] {
                safe_copy_synced(paths, source, &resource_backup(dir, resource, index))?;
                resource.backup_stamps[index] =
                    Some(snapshot_file(&resource_backup(dir, resource, index))?);
            }
        }
        if resource.orphan {
            // This marker restates only the ownership already proved by a valid
            // historical journal and current byte equality during planning.
            let expected = paths.resources(&resource.id);
            let proof = serde_json::json!({"id":resource.id,"categories":[install::CATEGORY],"previewImage":install::file_url(&expected[1]),"url-4K-SDR-240FPS":install::file_url(&expected[0])});
            safe_write(
                paths,
                &dir.join(format!("{}-ownership.json", resource.id)),
                &serde_json::to_vec(&proof)?,
            )?;
        }
    }
    // Staging failures and changes occur before marker publication or mutation.
    ensure!(
        fs::read(&paths.manifest).ok() == plan.before,
        "catalog changed during uninstall preparation"
    );
    let mut observed = Vec::new();
    for resource in &plan.resources {
        for (index, target) in paths.resources(&resource.id).iter().enumerate() {
            paths.safe_path(target)?;
            observed.push(snapshot_file(target)?);
            ensure!(
                transaction::regular_exists(target)? == resource.existed[index],
                "resource presence changed during uninstall preparation"
            );
            if resource.existed[index] {
                ensure!(
                    transaction::files_equal(target, &resource_backup(dir, resource, index))?,
                    "resource changed during uninstall preparation"
                );
            }
        }
    }
    ensure!(
        observed == plan.fingerprints,
        "resource identity changed after the uninstall preview"
    );
    let mut journal = Journal {
        version: VERSION,
        operation: "uninstall".to_owned(),
        id: id.clone(),
        phase: Phase::Prepared,
        manifest_existed: plan.before.is_some(),
        resources: plan.resources,
        directory_identity: {
            let meta = fs::symlink_metadata(dir)?;
            [meta.dev(), meta.ino()]
        },
    };
    validate_snapshots(paths, dir, &journal)?;
    check_selection(paths, dir, &journal)?;
    save_journal(paths, dir, &journal)?;
    transaction::sync_parent(dir)?;
    transaction::sync_parent(&root)?;
    // Persist the journal's directory before publishing its marker. A marker
    // rename may succeed even if its following directory fsync reports failure;
    // an RAII temporary directory must not then discard the recovery data.
    let dir = temporary.keep();
    let publication = safe_write(
        paths,
        &marker_path(paths),
        &serde_json::to_vec(&Marker {
            version: VERSION,
            transaction_id: id,
            state_cleanup: false,
            resources: Vec::new(),
            restored_cleanup: false,
            directory_identity: journal.directory_identity,
            cleanup_files: BTreeMap::new(),
        })?,
    );
    if let Err(error) = publication {
        return Err(error.context("could not durably publish uninstall maintenance; any published recovery data was retained"));
    }
    checkpoint("marker_published")?;
    let result = (|| -> Result<()> {
        checkpoint("prepared")?;
        journal.phase = Phase::Applying;
        save_journal(paths, &dir, &journal)?;
        for resource in &journal.resources {
            for target in paths.resources(&resource.id) {
                check_catalog(paths, &dir, &journal, true)?;
                check_selection(paths, &dir, &journal)?;
                check_resources(paths, &dir, &journal, true)?;
                safe_remove(paths, &target)?;
                checkpoint("resource")?;
            }
        }
        check_catalog(paths, &dir, &journal, true)?;
        check_resources(paths, &dir, &journal, false)?;
        check_selection(paths, &dir, &journal)?;
        if let Some(after) = &plan.after {
            safe_write(paths, &paths.manifest, after)?;
        }
        checkpoint("manifest")?;
        journal.phase = Phase::Committed;
        save_journal(paths, &dir, &journal)?;
        Ok(())
    })();
    if let Err(error) = result {
        if journal.phase.recoverable() {
            match rollback(paths, &dir, &mut journal) {
                Ok(()) => return Err(error.context("uninstall failed and was rolled back")),
                Err(recovery) => {
                    return Err(protocol::failure(
                        ErrorCode::RecoveryRequired,
                        format!(
                            "uninstall needs recovery; original error: {error:#}; recovery: {recovery:#}"
                        ),
                    ));
                }
            }
        }
        return Err(error);
    }
    finish_report(paths, &dir, &mut journal, &mut checkpoint)
}

fn finish_report<F>(
    paths: &Paths,
    dir: &Path,
    journal: &mut Journal,
    checkpoint: &mut F,
) -> Result<MaintenanceReport>
where
    F: FnMut(&str) -> Result<()>,
{
    let result = finish(paths, dir, journal, checkpoint);
    let mut report = maintenance_report(paths, dir, journal)?;
    if let Err(error) = result {
        report.cleanup_pending = true;
        report.blockers.push(format!(
            "Wallpapers were removed, but cleanup is incomplete: {error:#}"
        ));
    }
    Ok(report)
}

fn rollback(paths: &Paths, dir: &Path, journal: &mut Journal) -> Result<()> {
    ensure!(
        journal.phase.recoverable(),
        "committed uninstall cannot be rolled back"
    );
    if journal.phase == Phase::Restored {
        remove_known_transaction(paths, dir, journal)?;
        safe_remove(paths, &marker_path(paths))?;
        return Ok(());
    }
    validate_snapshots(paths, dir, journal)?;
    check_catalog(paths, dir, journal, true)?;
    check_resources(paths, dir, journal, true)?;
    journal.phase = Phase::RollingBack;
    save_journal(paths, dir, journal)?;
    for resource in &journal.resources {
        for (index, target) in paths.resources(&resource.id).iter().enumerate() {
            check_catalog(paths, dir, journal, true)?;
            check_resources(paths, dir, journal, true)?;
            if resource.existed[index] && !transaction::regular_exists(target)? {
                safe_atomic_copy(paths, &resource_backup(dir, resource, index), target)?;
            }
        }
    }
    check_catalog(paths, dir, journal, true)?;
    if journal.manifest_existed {
        safe_write(paths, &paths.manifest, &fs::read(dir.join("before.json"))?)?;
    }
    for resource in &journal.resources {
        check_catalog(paths, dir, journal, true)?;
        check_resources(paths, dir, journal, true)?;
        ownership::record_proven(
            paths,
            &resource.id,
            ownership::current(paths, &resource.id)?,
            true,
        )?;
    }
    safe_write(
        paths,
        &marker_path(paths),
        &serde_json::to_vec(&resolved_marker(paths, dir, journal, false)?)?,
    )?;
    journal.phase = Phase::Restored;
    remove_known_transaction(paths, dir, journal)?;
    safe_remove(paths, &marker_path(paths))?;
    Ok(())
}

fn finish<F>(paths: &Paths, dir: &Path, journal: &mut Journal, checkpoint: &mut F) -> Result<()>
where
    F: FnMut(&str) -> Result<()>,
{
    ensure!(
        !journal.phase.recoverable(),
        "uncommitted uninstall cannot be finalized"
    );
    if journal.phase == Phase::Complete {
        check_uninstalled_now(paths, journal)?;
        return Ok(());
    }
    check_uninstalled_now(paths, journal)?;
    check_resources(paths, dir, journal, false)?;
    if journal.phase != Phase::Complete {
        journal.phase = Phase::Finalizing;
        save_journal(paths, dir, journal)?;
        checkpoint("finalizing")?;
        check_uninstalled_now(paths, journal)?;
        ownership::forget_all_absent(paths)?;
        let cleanup = cleanup::apply_locked(paths, None, false)?;
        ensure!(
            cleanup.blockers.is_empty() && cleanup.retained_bytes == 0 && !cleanup.cleanup_pending,
            "historical backup cleanup is incomplete"
        );
        for name in ["backups", "setup-backups", "cleanup"] {
            let metadata = paths.state.join(name).join(".DS_Store");
            paths.safe_path(&metadata)?;
            safe_remove(paths, &metadata)?;
        }
        for resource in &journal.resources {
            for index in 0..2 {
                check_directory(paths, dir, journal)?;
                let backup = resource_backup(dir, resource, index);
                if transaction::regular_exists(&backup)? {
                    ensure!(
                        same_file_identity(
                            resource.backup_stamps[index]
                                .as_ref()
                                .context("uninstall backup identity missing")?,
                            &snapshot_file(&backup)?
                        ),
                        "uninstall backup changed before cleanup"
                    );
                }
                safe_remove(paths, &resource_backup(dir, resource, index))?;
                checkpoint("purge")?;
            }
        }
        check_uninstalled_now(paths, journal)?;
        journal.phase = Phase::Complete;
        save_journal(paths, dir, journal)?;
    }
    Ok(())
}

pub(super) fn recover(
    paths: &Paths,
    dry_run: bool,
    expected_token: Option<&str>,
) -> Result<MaintenanceReport> {
    if dry_run {
        let (dir, journal) =
            read_transaction(paths)?.context("there is no uninstall to recover")?;
        ensure!(
            journal.phase.recoverable(),
            "committed uninstall can only continue cleanup"
        );
        if journal.phase != Phase::Restored {
            check_catalog(paths, &dir, &journal, true)?;
            check_resources(paths, &dir, &journal, true)?;
        }
        return maintenance_report(paths, &dir, &journal);
    }
    let _lock = transaction::Lock::acquire(paths)?;
    let (dir, mut journal) =
        read_transaction(paths)?.context("there is no uninstall to recover")?;
    let report = maintenance_report(paths, &dir, &journal)?;
    expect_token(
        &report.plan_token,
        expected_token.context("uninstall recovery requires a preview token")?,
    )?;
    rollback(paths, &dir, &mut journal)?;
    Ok(current_plan(paths, None)?.report)
}

fn allowed_transaction_files(dir: &Path, journal: &Journal) -> BTreeSet<String> {
    let mut allowed: BTreeSet<String> = [
        "journal.json",
        "before.json",
        "after.json",
        "selection.plist",
    ]
    .into_iter()
    .map(str::to_owned)
    .collect();
    for resource in &journal.resources {
        for index in 0..2 {
            allowed.insert(
                resource_backup(dir, resource, index)
                    .file_name()
                    .unwrap()
                    .to_string_lossy()
                    .into_owned(),
            );
        }
        if resource.orphan {
            allowed.insert(format!("{}-ownership.json", resource.id));
        }
    }
    allowed
}

fn resolved_marker(
    paths: &Paths,
    dir: &Path,
    journal: &Journal,
    state_cleanup: bool,
) -> Result<Marker> {
    let current: Marker = serde_json::from_slice(&fs::read(marker_path(paths))?)?;
    if current.state_cleanup || current.restored_cleanup {
        ensure!(
            current.state_cleanup == state_cleanup && current.transaction_id == journal.id,
            "uninstall cleanup phase changed"
        );
        return Ok(current);
    }
    check_directory(paths, dir, journal)?;
    let allowed = allowed_transaction_files(dir, journal);
    let mut cleanup_files = BTreeMap::new();
    for entry in fs::read_dir(dir)? {
        let entry = entry?;
        paths.safe_path(&entry.path())?;
        let name = entry
            .file_name()
            .to_str()
            .context("uninstall filename is not UTF-8")?
            .to_owned();
        ensure!(
            allowed.contains(&name),
            "unknown file in uninstall transaction; cleanup refused"
        );
        cleanup_files.insert(name, snapshot_file(&entry.path())?);
    }
    Ok(Marker {
        version: VERSION,
        transaction_id: journal.id.clone(),
        state_cleanup,
        resources: journal.resources.clone(),
        restored_cleanup: !state_cleanup,
        directory_identity: journal.directory_identity,
        cleanup_files,
    })
}

fn remove_known_transaction(paths: &Paths, dir: &Path, journal: &Journal) -> Result<()> {
    paths.safe_path(&marker_path(paths))?;
    let marker: Marker = serde_json::from_slice(&fs::read(marker_path(paths))?)?;
    ensure!(
        marker.version == VERSION
            && marker.transaction_id == journal.id
            && (marker.state_cleanup || marker.restored_cleanup),
        "uninstall cleanup record is missing"
    );
    let allowed = allowed_transaction_files(dir, journal);
    ensure!(
        marker
            .cleanup_files
            .keys()
            .all(|name| allowed.contains(name)),
        "unsafe uninstall cleanup filename"
    );
    if dir.exists() {
        check_directory(paths, dir, journal)?;
        for entry in fs::read_dir(dir)? {
            let entry = entry?;
            paths.safe_path(&entry.path())?;
            let name = entry.file_name();
            let name = name.to_str().context("uninstall filename is not UTF-8")?;
            let live = snapshot_file(&entry.path())?;
            ensure!(
                marker
                    .cleanup_files
                    .get(name)
                    .is_some_and(|expected| same_file_identity(expected, &live)),
                "uninstall cleanup file was added or replaced; cleanup refused"
            );
        }
        for (name, expected) in &marker.cleanup_files {
            check_directory(paths, dir, journal)?;
            let target = dir.join(name);
            paths.safe_path(&target)?;
            if transaction::regular_exists(&target)? {
                ensure!(
                    same_file_identity(expected, &snapshot_file(&target)?),
                    "uninstall cleanup file changed before removal"
                );
                safe_remove(paths, &target)?;
            }
        }
        check_directory(paths, dir, journal)?;
        safe_remove_dir(paths, dir)?;
    }
    if paths.state.join("uninstall").exists() {
        safe_remove_dir(paths, &paths.state.join("uninstall"))?;
    }
    Ok(())
}

pub(super) fn finalize_state(
    paths: &Paths,
    dry_run: bool,
    expected_token: Option<&str>,
) -> Result<MaintenanceReport> {
    paths.check()?;
    if !paths.state.try_exists()? {
        let report = absent_state_report(paths)?;
        if !dry_run {
            expect_token(
                &report.plan_token,
                expected_token.context("state finalization requires a preview token")?,
            )?;
        }
        return Ok(report);
    }
    if dry_run {
        return finalization_report(paths);
    }
    let _lock = transaction::Lock::acquire(paths)?;
    let report = finalization_report(paths)?;
    expect_token(
        &report.plan_token,
        expected_token.context("state finalization requires a preview token")?,
    )?;
    ensure!(
        report.blockers.is_empty(),
        "uninstall state cleanup is blocked: {}",
        report.blockers.join(" ")
    );
    let (dir, journal) =
        read_transaction(paths)?.context("uninstall completion record is missing")?;
    safe_write(
        paths,
        &marker_path(paths),
        &serde_json::to_vec(&resolved_marker(paths, &dir, &journal, true)?)?,
    )?;
    remove_known_transaction(paths, &dir, &journal)?;
    for name in ["backups", "setup-backups", "cleanup"] {
        let directory = paths.state.join(name);
        if directory.exists() {
            safe_remove_dir(paths, &directory)?;
        }
    }
    safe_remove(paths, &paths.state.join(".DS_Store"))?;
    ownership::remove_empty(paths)?;
    safe_remove(paths, &marker_path(paths))?;
    // The independent coordinator has stopped all app/child processes. Keep the
    // held lock until the final two removals; never unlink it during media work.
    safe_remove(paths, &paths.state.join("operation.lock"))?;
    safe_remove_dir(paths, &paths.state)?;
    transaction::sync_parent(&paths.state)?;
    let mut report = report;
    report.cleanup_pending = false;
    report.items.clear();
    Ok(report)
}

fn absent_state_report(paths: &Paths) -> Result<MaintenanceReport> {
    let catalog = match fs::read(&paths.manifest) {
        Ok(bytes) => {
            let value: Value = serde_json::from_slice(&bytes)?;
            install::validate_catalog(&value)?;
            ensure!(
                value["assets"]
                    .as_array()
                    .unwrap()
                    .iter()
                    .all(|asset| !install::own(asset))
                    && value["categories"]
                        .as_array()
                        .unwrap()
                        .iter()
                        .all(|category| category["id"].as_str() != Some(install::CATEGORY)),
                "Phonto wallpaper entries remain; application state is not sufficient proof of a completed uninstall"
            );
            Some(bytes)
        }
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => None,
        Err(error) => return Err(error.into()),
    };
    Ok(MaintenanceReport {
        plan_token: token(
            &serde_json::json!({"action":"finalize_absent_state", "catalog":catalog}),
        )?,
        ..MaintenanceReport::default()
    })
}

fn finalization_report(paths: &Paths) -> Result<MaintenanceReport> {
    let (dir, journal) =
        read_transaction(paths)?.context("uninstall completion record is missing")?;
    let mut report = maintenance_report(paths, &dir, &journal)?;
    if journal.phase != Phase::Complete {
        report.blockers.push(
            "Wallpaper removal and backup cleanup must finish before removing application state."
                .to_owned(),
        );
    }
    check_uninstalled_now(paths, &journal)?;
    if paths.state.join("latest").exists() {
        report
            .blockers
            .push("A legacy transaction pointer remains; finish backup cleanup first.".to_owned());
    }
    for name in ["backups", "setup-backups", "cleanup"] {
        if paths.state.join(name).exists() && fs::read_dir(paths.state.join(name))?.next().is_some()
        {
            report.blockers.push(format!(
                "Historical {name} files remain; finish backup cleanup first."
            ));
        }
    }
    report.plan_token = token(
        &serde_json::json!({"action":"finalize_uninstall_state","maintenance":report.plan_token}),
    )?;
    Ok(report)
}

fn check_uninstalled_now(paths: &Paths, journal: &Journal) -> Result<()> {
    match fs::read(&paths.manifest) {
        Ok(bytes) => {
            let catalog: Value = serde_json::from_slice(&bytes)?;
            install::validate_catalog(&catalog)?;
            install::ensure_resources_unshared(
                &catalog,
                &journal
                    .resources
                    .iter()
                    .map(|resource| resource.id.clone())
                    .collect::<Vec<_>>(),
                paths,
            )?;
            ensure!(
                catalog["assets"]
                    .as_array()
                    .unwrap()
                    .iter()
                    .all(|asset| !install::own(asset)),
                "Phonto wallpapers reappeared before state cleanup"
            );
            ensure!(
                catalog["categories"]
                    .as_array()
                    .unwrap()
                    .iter()
                    .all(|category| category["id"].as_str() != Some(install::CATEGORY)),
                "Phonto category reappeared before state cleanup"
            );
        }
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
        Err(error) => return Err(error.into()),
    }
    for resource in &journal.resources {
        for path in paths.resources(&resource.id) {
            paths.safe_path(&path)?;
            ensure!(
                !transaction::regular_exists(&path)?,
                "Phonto resource reappeared before state cleanup"
            );
        }
    }
    Ok(())
}

#[cfg(test)]
#[path = "uninstall_tests.rs"]
mod tests;
