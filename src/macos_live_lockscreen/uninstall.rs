//! Complete, journaled removal of this user's Phonto wallpaper data.
//!
//! Media backups exist only until the bulk catalog commit. A durable maintenance
//! marker keeps every normal writer out until the independent app uninstaller
//! has finished. Apple selection is always read-only.

mod automation;
use automation::{
    acquire_automation_admission, automation_snapshot, check_automation_snapshot,
    check_automation_snapshot_admitted, remove_automation_snapshot,
};
#[cfg(test)]
use automation::{automation_rules_record, automation_runtime_record};
mod planning;
use planning::{current_plan, inspect_state_layout};
mod validation;
use validation::{check_catalog, check_selection, validate_snapshots};
mod finalization;
pub(super) use finalization::*;

use super::capacity::available_bytes;
use super::{
    cleanup,
    install::{self, Paths},
    ownership,
    protocol::{self, ErrorCode, MaintenanceItem, MaintenanceReport},
    selection, transaction,
};
use anyhow::{Context, Result, ensure};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::{
    collections::{BTreeMap, BTreeSet},
    fs,
    os::unix::fs::{MetadataExt, OpenOptionsExt},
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
    #[serde(default)]
    automation: AutomationSnapshot,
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
    #[serde(default)]
    automation: AutomationSnapshot,
    #[serde(default)]
    durable: BTreeMap<String, super::durable::Snapshot>,
}

struct Plan {
    before: Option<Vec<u8>>,
    after: Option<Vec<u8>>,
    selection: Option<Vec<u8>>,
    resources: Vec<Resource>,
    report: MaintenanceReport,
    fingerprints: Vec<Value>,
    automation: AutomationSnapshot,
    durable: BTreeMap<String, super::durable::Snapshot>,
}

#[derive(Clone, Default, Serialize, Deserialize)]
struct AutomationSnapshot {
    directory_identity: Option<[u64; 2]>,
    files: BTreeMap<String, Value>,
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
                automation: marker.automation,
                durable: BTreeMap::new(),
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
/// A rollback only fills a missing resource. The publication itself must
/// reject a late arrival, even when it appeared after the copy started.
fn restore_absent(paths: &Paths, source: &Path, target: &Path, expected: &Value) -> Result<()> {
    paths.safe_path(source)?;
    paths.safe_path(target)?;
    let parent = target.parent().context("resource has no parent")?;
    fs::create_dir_all(parent)?;
    let mut staged = tempfile::NamedTempFile::new_in(parent)?;
    let mut backup = fs::File::open(source)?;
    std::io::copy(&mut backup, &mut staged)?;
    staged.as_file().sync_all()?;
    paths.safe_path(target)?;
    paths.safe_path(source)?;
    ensure!(
        same_file_identity(expected, &snapshot_file(source)?),
        "recovery media changed during copy"
    );
    staged.persist_noclobber(target).map_err(|e| e.error)?;
    transaction::sync_parent(target)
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

// Full comparisons establish a baseline. Recheck identities of the entire
// set between mutations, but read media bytes only for the current target.
struct CheckedResources(Vec<Value>);
impl CheckedResources {
    fn capture(paths: &Paths, dir: &Path, journal: &Journal) -> Result<Self> {
        let mut stamps = Vec::with_capacity(journal.resources.len() * 2);
        for resource in &journal.resources {
            for target in paths.resources(&resource.id) {
                paths.safe_path(&target)?;
                stamps.push(snapshot_file(&target)?);
            }
        }
        let checked = Self(stamps);
        checked.validate(paths, dir, journal, None)?;
        Ok(checked)
    }

    fn validate(
        &self,
        paths: &Paths,
        dir: &Path,
        journal: &Journal,
        focus: Option<usize>,
    ) -> Result<()> {
        check_directory(paths, dir, journal)?;
        for (n, resource) in journal.resources.iter().enumerate() {
            for (index, target) in paths.resources(&resource.id).iter().enumerate() {
                let slot = n * 2 + index;
                paths.safe_path(target)?;
                let stamp = snapshot_file(target)?;
                ensure!(
                    self.0[slot] == stamp,
                    "resource identity changed during uninstall"
                );
                let exists = !stamp.is_null();
                if journal.phase == Phase::Prepared {
                    ensure!(
                        exists == resource.existed[index],
                        "resource presence changed after uninstall preparation"
                    );
                }
                ensure!(
                    !exists || resource.existed[index],
                    "unexpected uninstall resource"
                );
                if !resource.existed[index] {
                    continue;
                }
                let backup = resource_backup(dir, resource, index);
                paths.safe_path(&backup)?;
                let original = resource.backup_stamps[index]
                    .as_ref()
                    .context("uninstall backup identity missing")?;
                ensure!(
                    same_file_identity(original, &snapshot_file(&backup)?),
                    "uninstall backup changed outside this transaction"
                );
                if exists && focus.is_none_or(|selected| slot == selected) {
                    ensure!(
                        transaction::files_equal(target, &backup)?
                            && snapshot_file(target)? == stamp
                            && same_file_identity(original, &snapshot_file(&backup)?),
                        "resource changed outside the uninstall transaction"
                    );
                }
            }
        }
        Ok(())
    }
}

fn check_resources(paths: &Paths, dir: &Path, journal: &Journal, allow_before: bool) -> Result<()> {
    if allow_before {
        return CheckedResources::capture(paths, dir, journal).map(|_| ());
    }
    check_directory(paths, dir, journal)?;
    for resource in &journal.resources {
        for target in paths.resources(&resource.id) {
            paths.safe_path(&target)?;
            ensure!(
                !transaction::regular_exists(&target)?,
                "resource changed outside the uninstall transaction"
            );
        }
    }
    Ok(())
}

fn maintenance_report(paths: &Paths, dir: &Path, journal: &Journal) -> Result<MaintenanceReport> {
    let mut report = cleanup::preview_during_uninstall(paths, &journal.durable)?;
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
    for (id, saved) in &journal.durable {
        let bytes = saved.remaining_bytes(paths, id)?;
        report.managed_bytes = add_bytes(report.managed_bytes, bytes)?;
        report.items.push(MaintenanceItem {
            id: id.clone(),
            kind: "durable_media".into(),
            bytes,
            disposition: if journal.phase.recoverable() {
                "retain"
            } else {
                "remove"
            }
            .into(),
            reason: None,
        });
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
    if let Err(error) =
        check_automation_snapshot(paths, &journal.automation, journal.phase == Phase::Complete)
    {
        report
            .blockers
            .push(format!("Automatic switching state changed: {error:#}"));
    }
    report.plan_token = token(&serde_json::json!({
        "action":"uninstall_maintenance", "journal":journal, "catalog":super::catalog::read(&paths.manifest).ok(),
        "selection":super::catalog::selection_bytes(&paths.selection).ok(), "resources":fingerprints,"cleanup":cleanup_token,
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

#[cfg(test)]
pub(super) fn resource_checked_fixture<F>(
    paths: &Paths,
    expected_token: &str,
    checkpoint: F,
) -> Result<MaintenanceReport>
where
    F: FnMut(&str) -> Result<()>,
{
    execute_checked(paths, expected_token, None, checkpoint)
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
    let rules_guard = acquire_automation_admission(paths, &mut plan.automation)?;
    let root = paths.state.join("uninstall");
    transaction::private_directories(&root)?;
    let temporary = transaction::private_scratch(&root, "txn-")?;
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
        super::catalog::read(&paths.manifest).ok() == plan.before,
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
    ensure!(
        serde_json::to_value(super::durable::inventory(paths)?)?
            == serde_json::to_value(&plan.durable)?,
        "durable resources changed during uninstall preparation"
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
        automation: plan.automation,
        durable: plan.durable,
    };
    let automation_guards =
        check_automation_snapshot_admitted(paths, &journal.automation, false, Some(&rules_guard))?;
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
            automation: AutomationSnapshot::default(),
        })?,
    );
    if let Err(error) = publication {
        return Err(error.context("could not durably publish uninstall maintenance; any published recovery data was retained"));
    }
    // The marker is now durable; cooperating rules writers refuse it while
    // holding rules.lock. Release before finalization reacquires these leases.
    drop(automation_guards);
    drop(rules_guard);
    checkpoint("marker_published")?;
    let result = (|| -> Result<()> {
        checkpoint("prepared")?;
        journal.phase = Phase::Applying;
        save_journal(paths, &dir, &journal)?;
        let mut verified = CheckedResources(observed);
        for (n, resource) in journal.resources.iter().enumerate() {
            for (index, target) in paths.resources(&resource.id).into_iter().enumerate() {
                let slot = n * 2 + index;
                check_catalog(paths, &dir, &journal, true)?;
                check_selection(paths, &dir, &journal)?;
                verified.validate(paths, &dir, &journal, Some(slot))?;
                ensure!(
                    snapshot_file(&target)? == verified.0[slot],
                    "target changed before deletion"
                );
                safe_remove(paths, &target)?;
                verified.0[slot] = Value::Null;
                checkpoint("resource")?;
            }
        }
        check_catalog(paths, &dir, &journal, true)?;
        verified.validate(paths, &dir, &journal, None)?;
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
    let mut verified = CheckedResources::capture(paths, dir, journal)?;
    journal.phase = Phase::RollingBack;
    save_journal(paths, dir, journal)?;
    for (n, resource) in journal.resources.iter().enumerate() {
        for (index, target) in paths.resources(&resource.id).iter().enumerate() {
            let slot = n * 2 + index;
            check_catalog(paths, dir, journal, true)?;
            verified.validate(paths, dir, journal, Some(slot))?;
            if resource.existed[index] && verified.0[slot].is_null() {
                ensure!(
                    !transaction::regular_exists(target)?,
                    "resource reappeared before restoration"
                );
                restore_absent(
                    paths,
                    &resource_backup(dir, resource, index),
                    target,
                    resource.backup_stamps[index]
                        .as_ref()
                        .context("missing backup identity")?,
                )?;
                verified.0[slot] = snapshot_file(target)?;
                ensure!(!verified.0[slot].is_null(), "restored resource disappeared");
            }
        }
    }
    verified.validate(paths, dir, journal, None)?;
    check_catalog(paths, dir, journal, true)?;
    if journal.manifest_existed {
        safe_write(paths, &paths.manifest, &fs::read(dir.join("before.json"))?)?;
    }
    for (n, resource) in journal.resources.iter().enumerate() {
        check_catalog(paths, dir, journal, true)?;
        verified.validate(paths, dir, journal, Some(n * 2))?;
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
        for (id, saved) in &journal.durable {
            super::durable::finalize_transaction(paths, id, saved)?;
        }
        ownership::forget_all_absent(paths)?;
        let cleanup = cleanup::apply_locked(paths, None, false)?;
        ensure!(
            cleanup.blockers.is_empty() && cleanup.retained_bytes == 0 && !cleanup.cleanup_pending,
            "historical backup cleanup is incomplete"
        );
        for name in [
            "backups",
            "setup-backups",
            "cleanup",
            super::durable::STAGING_ROOT,
        ] {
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

#[cfg(test)]
#[path = "uninstall_tests.rs"]
mod tests;
