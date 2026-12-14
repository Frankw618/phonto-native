//! Journaled local transactions. The lock coordinates Phonto instances, not
//! Apple's processes. Byte comparisons detect external edits; no API can lock
//! Apple's manifest against every external writer during the final rename.

mod evidence;
pub(super) use evidence::*;
mod selection_write;
pub(super) use selection_write::*;
mod recovery;
pub(super) use recovery::*;
mod snapshots;
use snapshots::validate_transaction_snapshots;
mod files;
pub(super) use files::*;
#[cfg(test)]
mod fixtures;
#[cfg(test)]
pub(super) use fixtures::*;

mod publication;
use super::{
    catalog_compatibility::{UpgradeContext, UpgradeTransition},
    install::{Paths, Plan, validate_catalog},
    selection,
};
use anyhow::{Context, Result, bail, ensure};
use publication::{
    check_media_state, displace_original, publish_resource, undo_publication, validate_retired,
};
use serde::{Deserialize, Serialize};
use std::{
    fs::{self, File, OpenOptions},
    io::{Read, Write},
    os::unix::fs::MetadataExt,
    path::{Path, PathBuf},
};

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
enum Phase {
    Prepared,
    Applying,
    Committed,
    RollingBack,
    RolledBack,
    Restored,
    Aborted,
}
impl Phase {
    fn pending(self) -> bool {
        matches!(self, Self::Prepared | Self::Applying | Self::RollingBack)
    }
}

/// Version 1 journals only know import/removal. A version 2 rename journal
/// must never be interpreted by those older binaries as a media replacement.
#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
enum Operation {
    Rename,
    Reorder,
    Activate,
    Repair,
    Protect,
    CatalogUpgrade,
}
#[derive(Serialize, Deserialize)]
struct MediaIdentity {
    before: super::ownership::Receipt,
    published: super::ownership::Receipt,
    #[serde(default)]
    publication: [Option<PublicationIdentity>; 2],
    // v11 moves an old file aside without ever unlinking the live path.
    // v6/v8 repair records have no displacement authority.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    displaced: Option<[Option<PublicationIdentity>; 2]>,
}

/// Authority for our own no-clobber rename, saved before the destination exists.
/// Rename changes ctime, so pending publication additionally binds birth time,
/// inode, owner, length, mtime and the independent immutable NEW bytes. Once the
/// exact published receipt exists, normal ctime-sensitive checks take over.
#[derive(Serialize, Deserialize)]
struct PublicationIdentity {
    inode: u64,
    uid: u32,
    length: u64,
    modified: [i64; 2],
    created: [u64; 2],
    changed: [i64; 2],
}
impl PublicationIdentity {
    fn optional(path: &Path) -> Result<Option<Self>> {
        regular_exists(path)?.then(|| Self::read(path)).transpose()
    }

    fn read(path: &Path) -> Result<Self> {
        let meta = fs::symlink_metadata(path)?;
        ensure!(
            meta.is_file() && meta.nlink() == 1,
            "publication witness is not an exclusive regular file"
        );
        let created = meta.created()?.duration_since(std::time::UNIX_EPOCH)?;
        Ok(Self {
            inode: meta.ino(),
            uid: meta.uid(),
            length: meta.len(),
            modified: [meta.mtime(), meta.mtime_nsec()],
            created: [created.as_secs(), u64::from(created.subsec_nanos())],
            changed: [meta.ctime(), meta.ctime_nsec()],
        })
    }
    fn matches(&self, path: &Path, renamed: bool) -> Result<bool> {
        let actual = Self::read(path)?;
        Ok(self.inode == actual.inode
            && self.uid == actual.uid
            && self.length == actual.length
            && self.modified == actual.modified
            && self.created == actual.created
            && (renamed || self.changed == actual.changed))
    }
}
#[derive(Serialize, Deserialize)]
struct Journal {
    version: u32,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    operation: Option<Operation>,
    id: String,
    asset_id: String,
    remove: bool,
    existed: bool,
    old_exists: [bool; 2],
    phase: Phase,
    /// Exact identities written by this transaction, durable with its terminal
    /// phase. Older journals cannot replace a conflicting existing receipt.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    ownership: Option<super::ownership::Receipt>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    activation: Option<super::activation::Evidence>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    durable_snapshot: Option<super::durable::Snapshot>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    repair_identity: Option<MediaIdentity>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    catalog_upgrade: Option<super::catalog_compatibility::Evidence>,
}
impl Journal {
    fn untouched(&self, index: usize) -> bool {
        self.version == 12 && self.old_exists[index]
    }

    fn validate_saved_media(&self, dir: &Path, index: usize) -> Result<()> {
        let old = self.old_exists[index] && !self.untouched(index);
        let new = !self.remove && !self.untouched(index);
        ensure!(
            regular_exists(&dir.join(OLD[index]))? == old,
            "journal does not match saved resource presence"
        );
        if new {
            ensure!(
                regular_exists(&dir.join(NEW[index]))?,
                "staged resource backup is missing"
            );
        } else if self.version >= 11 {
            ensure!(
                !regular_exists(&dir.join(NEW[index]))?,
                "journal contains unexpected staged media"
            );
        }
        Ok(())
    }

    fn is_metadata_only(&self) -> bool {
        self.operation.is_some() && self.operation != Some(Operation::Repair)
    }

    fn catalog_upgrade_context(&self) -> Result<Option<UpgradeContext<'_>>> {
        if self.operation != Some(Operation::CatalogUpgrade) {
            return Ok(None);
        }
        Ok(Some(UpgradeContext {
            transition: UpgradeTransition::for_journal_version(self.version)
                .context("unsupported catalog recovery format")?,
            evidence: self
                .catalog_upgrade
                .as_ref()
                .context("catalog upgrade evidence missing")?,
        }))
    }
}
const OLD: [&str; 2] = ["old-video.mov", "old-thumbnail.png"];
const PUBLICATION: [&str; 2] = ["publish-video.mov", "publish-thumbnail.png"];
const RETIRED: [&str; 2] = ["retired-video.mov", "retired-thumbnail.png"];
const NEW: [&str; 2] = ["new-video.mov", "new-thumbnail.png"];

pub(super) struct Lock {
    _file: File,
}
impl Lock {
    /// Readers never create state. A shared lease prevents an in-flight writer's
    /// prepared/applying journal from being misreported as abandoned recovery.
    pub(super) fn reader(paths: &Paths) -> Result<Option<Self>> {
        use std::os::unix::fs::OpenOptionsExt;
        let path = paths.state.join("operation.lock");
        paths.safe_path(&path)?;
        let file = match OpenOptions::new()
            .read(true)
            .custom_flags(0x100 | 4)
            .open(&path)
        {
            Ok(file) => file,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
            Err(e) => return Err(e.into()),
        };
        ensure!(file.metadata()?.is_file(), "invalid operation lock");
        file.try_lock_shared().map_err(Self::error)?;
        Ok(Some(Self { _file: file }))
    }

    fn error(error: std::fs::TryLockError) -> anyhow::Error {
        match error {
            std::fs::TryLockError::WouldBlock => super::protocol::failure(
                super::protocol::ErrorCode::Busy,
                "another Phonto transaction is running",
            ),
            std::fs::TryLockError::Error(error) => error.into(),
        }
    }

    pub(super) fn acquire(paths: &Paths) -> Result<Self> {
        use std::os::unix::fs::OpenOptionsExt;
        paths.check()?;
        private_directories(&paths.state)?;
        let path = paths.state.join("operation.lock");
        paths.safe_path(&path)?;
        let file = OpenOptions::new()
            .read(true)
            .write(true)
            .create(true)
            .truncate(false)
            .custom_flags(0x100 | 4)
            .mode(0o600)
            .open(&path)?;
        ensure!(file.metadata()?.is_file(), "invalid operation lock");
        file.try_lock().map_err(Self::error)?;
        Ok(Self { _file: file })
    }

    /// Only wait for admission. A started transaction is never replayed.
    fn for_encoded_import(paths: &Paths) -> Result<Self> {
        use std::time::{Duration, Instant};
        let end = Instant::now() + Duration::from_secs(8);
        let mut delay = Duration::from_millis(25);
        loop {
            match Self::acquire(paths) {
                Err(error) if super::protocol::code(&error) == "busy" && Instant::now() < end => {
                    std::thread::sleep(delay.min(end.saturating_duration_since(Instant::now())));
                    delay = (delay * 2).min(Duration::from_millis(250));
                }
                result => return result,
            }
        }
    }
}

fn safe_id(id: &str) -> Result<()> {
    ensure!(
        id.starts_with("txn-")
            && id.len() > 4
            && id.len() < 100
            && id
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_'),
        "invalid backup ID"
    );
    Ok(())
}
fn backup_dir(paths: &Paths, id: &str) -> Result<PathBuf> {
    safe_id(id)?;
    let dir = paths.state.join("backups").join(id);
    paths.safe_path(&dir)?;
    Ok(dir)
}
fn latest(paths: &Paths) -> Result<Option<String>> {
    let path = paths.state.join("latest");
    paths.safe_path(&path)?;
    match fs::read_to_string(path) {
        Ok(text) => {
            let id = text.trim().to_string();
            safe_id(&id)?;
            Ok(Some(id))
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Err(e) => Err(e.into()),
    }
}
fn read_journal(paths: &Paths, id: &str) -> Result<(PathBuf, Journal)> {
    let dir = backup_dir(paths, id)?;
    let path = dir.join("journal.json");
    paths.safe_path(&path)?;
    let journal: Journal =
        serde_json::from_slice(&fs::read(path)?).context("invalid transaction journal")?;
    let supported = match (journal.version, journal.operation) {
        (11, None) => {
            (!journal.remove || journal.existed)
                && (journal.existed || journal.old_exists == [false; 2])
                && journal
                    .repair_identity
                    .as_ref()
                    .is_some_and(|i| i.displaced.is_some())
        }
        (1, None) => {
            (!journal.remove || journal.existed)
                && (journal.existed || journal.old_exists == [false; 2])
        }
        (2, Some(Operation::Rename)) => {
            !journal.remove && journal.existed && journal.old_exists == [false; 2]
        }
        (3, Some(Operation::Reorder)) => {
            journal.asset_id == super::install::CATEGORY
                && !journal.remove
                && journal.existed
                && journal.old_exists == [false; 2]
        }
        (5, Some(Operation::Activate)) => {
            !journal.remove
                && journal.existed
                && journal.old_exists == [false; 2]
                && journal.ownership.is_none()
                && journal.activation.is_some()
        }
        (6, Some(Operation::Repair)) => {
            !journal.remove && journal.existed && journal.repair_identity.is_some()
        }
        (12, Some(Operation::Repair)) => {
            !journal.remove
                && journal.existed
                && journal.old_exists != [true, true]
                && journal.repair_identity.is_some()
                && journal.durable_snapshot.is_none()
        }
        (8, Some(Operation::Repair)) => {
            !journal.remove && journal.existed && journal.repair_identity.is_some()
        }
        (7, Some(Operation::Protect)) => {
            !journal.remove && journal.existed && journal.old_exists == [false; 2]
        }
        (version, Some(Operation::CatalogUpgrade))
            if UpgradeTransition::for_journal_version(version).is_some() =>
        {
            journal.asset_id == super::install::CATEGORY
                && !journal.remove
                && journal.existed
                && journal.old_exists == [false; 2]
                && journal.catalog_upgrade.is_some()
                && journal.ownership.is_none()
                && journal.durable_snapshot.is_none()
        }
        _ => false,
    };
    ensure!(
        supported
            && journal.id == id
            && (!id.starts_with(UNDO_PREFIX)
                || (journal.version == 11 && journal.remove && journal.existed))
            && (journal.operation == Some(Operation::Activate) || journal.activation.is_none())
            && (journal.operation == Some(Operation::Repair)
                || journal.version == 11
                || journal.repair_identity.is_none())
            && (journal.operation == Some(Operation::CatalogUpgrade)
                || journal.catalog_upgrade.is_none()),
        "unsupported transaction journal"
    );
    let parsed = uuid::Uuid::parse_str(&journal.asset_id).context("invalid journal asset ID")?;
    ensure!(
        parsed.hyphenated().to_string().to_uppercase() == journal.asset_id,
        "noncanonical journal asset ID"
    );
    for name in ["before.json", "after.json", OLD[0], OLD[1], NEW[0], NEW[1]] {
        paths.safe_path(&dir.join(name))?;
    }
    for name in PUBLICATION.into_iter().chain(RETIRED) {
        paths.safe_path(&dir.join(name))?;
    }
    if let Some(identity) = &journal.repair_identity {
        ensure!(
            identity.displaced.is_some() == (journal.version == 11),
            "invalid displacement authority"
        );
        for i in 0..2 {
            ensure!(
                identity.before.files[i].is_some() == journal.old_exists[i],
                "resource identity disagrees with original presence"
            );
            if let Some(moved) = &identity.displaced {
                ensure!(
                    moved[i].is_some() == journal.old_exists[i],
                    "invalid displaced resource identity"
                );
            }
            ensure!(
                identity.publication[i].is_none()
                    || (!journal.remove
                        && (journal.version == 11
                            || (matches!(journal.version, 8 | 12) && !journal.old_exists[i]))),
                "publication authority conflicts with the original resource state"
            );
        }
    }
    Ok((dir, journal))
}
fn save_journal(dir: &Path, journal: &Journal) -> Result<()> {
    atomic_bytes(
        &dir.join("journal.json"),
        &serde_json::to_vec_pretty(journal)?,
    )
}
/// A crash after persisting a prepared journal but before publishing latest
/// leaves *no* authority to restore files. Expose a single such record for
/// explicit abandonment, without displacing the last published rollback.
fn recovery_candidate(paths: &Paths) -> Result<Option<String>> {
    let published = latest(paths)?;
    let mut pending = match &published {
        Some(id) if read_journal(paths, id)?.1.phase.pending() => Some(id.clone()),
        _ => None,
    };
    let parent = paths.state.join("backups");
    paths.safe_path(&parent)?;
    if !parent.try_exists()? {
        return Ok(published);
    }
    for entry in fs::read_dir(&parent)? {
        let entry = entry?;
        let Some(id) = entry.file_name().to_str().map(str::to_owned) else {
            continue;
        };
        if safe_id(&id).is_err() || Some(&id) == published.as_ref() {
            continue;
        }
        let path = entry.path().join("journal.json");
        paths.safe_path(&path)?;
        if !regular_exists(&path)? {
            continue;
        }
        let (_, journal) = read_journal(paths, &id)?;
        if !journal.phase.pending() {
            continue;
        }
        ensure!(
            journal.phase == Phase::Prepared && pending.is_none(),
            "ambiguous unfinished transactions; preserve recovery evidence"
        );
        pending = Some(id);
    }
    Ok(pending.or(published))
}

fn require_ready(paths: &Paths) -> Result<()> {
    super::uninstall::require_ready(paths)?;
    if let Some(id) = recovery_candidate(paths)? {
        let (_, journal) = read_journal(paths, &id)?;
        if journal.phase.pending() {
            return Err(super::protocol::failure(
                crate::macos_live_lockscreen::protocol::ErrorCode::RecoveryRequired,
                format!(
                    "unfinished transaction {id}; inspect and restore it before another import"
                ),
            ));
        }
    }
    Ok(())
}

pub(super) fn preview_ready(paths: &Paths) -> Result<()> {
    require_ready(paths)
}

/// Cleanup never interprets an unfinished or unknown journal as disposable.
pub(super) fn cleanup_terminal(paths: &Paths, id: &str) -> Result<bool> {
    let (_, journal) = read_journal(paths, id)?;
    Ok(!journal.phase.pending())
}

/// Whether `latest` still points at this directory. An invalid pointer is an
/// error so callers retain rather than dispose.
pub(super) fn is_latest(paths: &Paths, id: &str) -> Result<bool> {
    Ok(latest(paths)?.as_deref() == Some(id))
}

pub(super) fn cleanup_detach_latest(paths: &Paths, id: &str) -> Result<()> {
    if latest(paths)?.as_deref() == Some(id) {
        ensure!(
            cleanup_terminal(paths, id)?,
            "unfinished transaction cannot be detached"
        );
        remove_regular(&paths.state.join("latest"))?;
    }
    Ok(())
}

// Retaining a completed deletion is opt-in. Every other caller keeps its
// existing cleanup policy, including recovery-only fixtures and migrations.
#[derive(Clone, Copy, PartialEq, Eq)]
enum Completion {
    Clean,
    Retain,
    UndoRemoval,
}
impl From<bool> for Completion {
    fn from(finalize: bool) -> Self {
        if finalize { Self::Clean } else { Self::Retain }
    }
}

const UNDO_PREFIX: &str = "txn-undo-";

pub(super) fn remove_with_undo(paths: &Paths, plan: &Plan) -> Result<String> {
    ensure!(
        plan.remove && plan.existed,
        "undo requires an existing deletion target"
    );
    execute_checked(
        paths,
        plan,
        None,
        |_| Ok(()),
        |_| Ok(()),
        Completion::UndoRemoval,
    )
}

// Called only under the library writer lease. The cleanup engine independently
// authenticates the snapshots, ownership and retired generation before removal.
fn expire_undo(paths: &Paths) -> Result<()> {
    if let Some(id) = latest(paths)?
        && id.starts_with(UNDO_PREFIX)
    {
        let (_, journal) = read_journal(paths, &id)?;
        ensure!(
            journal.version == 11 && journal.remove && !journal.phase.pending(),
            "unrecognized deletion undo record"
        );
        super::cleanup::finish_transaction(paths, &id);
    }
    Ok(())
}

pub(super) fn execute<F>(paths: &Paths, plan: &Plan, stage: F) -> Result<String>
where
    F: FnOnce(&Path) -> Result<()>,
{
    execute_checked(paths, plan, None, stage, |_| Ok(()), true)
}

pub(super) fn execute_rename(paths: &Paths, plan: &Plan) -> Result<String> {
    execute_checked(
        paths,
        plan,
        Some(Operation::Rename),
        |_| Ok(()),
        |_| Ok(()),
        true,
    )
}

pub(super) fn execute_reorder(paths: &Paths, plan: &Plan) -> Result<String> {
    execute_checked(
        paths,
        plan,
        Some(Operation::Reorder),
        |_| Ok(()),
        |_| Ok(()),
        true,
    )
}

/// The resource maintenance coordinator holds operation.lock for its complete
/// reviewed batch. Each asset still has independently recoverable evidence.
pub(super) fn execute_protection_locked<F>(paths: &Paths, plan: &Plan, stage: F) -> Result<String>
where
    F: FnOnce(&Path) -> Result<()>,
{
    execute_locked(
        paths,
        plan,
        Some(Operation::Protect),
        None,
        stage,
        |_| Ok(()),
        true,
    )
}
pub(super) fn execute_repair_locked<F>(paths: &Paths, plan: &Plan, stage: F) -> Result<String>
where
    F: FnOnce(&Path) -> Result<()>,
{
    execute_locked(
        paths,
        plan,
        Some(Operation::Repair),
        None,
        stage,
        |_| Ok(()),
        true,
    )
}

fn execute_checked<F, G>(
    paths: &Paths,
    plan: &Plan,
    operation: Option<Operation>,
    stage: F,
    checkpoint: G,
    completion: impl Into<Completion>,
) -> Result<String>
where
    F: FnOnce(&Path) -> Result<()>,
    G: FnMut(&str) -> Result<()>,
{
    let completion = completion.into();
    validate_transaction_snapshots(
        paths,
        operation,
        &plan.id,
        plan.remove,
        plan.existed,
        &plan.before,
        &plan.after,
        None,
    )?;
    let _lock = if operation.is_none() && !plan.remove && completion == Completion::Clean {
        Lock::for_encoded_import(paths)?
    } else {
        Lock::acquire(paths)?
    };
    execute_validated_locked(paths, plan, operation, None, stage, checkpoint, completion)
}

pub(super) fn execute_catalog_upgrade_locked(
    paths: &Paths,
    plan: &super::catalog_compatibility::UpgradePlan,
) -> Result<String> {
    execute_locked(
        paths,
        &plan.catalog,
        Some(Operation::CatalogUpgrade),
        Some(plan.write_context()?),
        |_| Ok(()),
        |_| Ok(()),
        false,
    )
}

fn execute_locked<F, G>(
    paths: &Paths,
    plan: &Plan,
    operation: Option<Operation>,
    catalog_upgrade: Option<UpgradeContext<'_>>,
    stage: F,
    checkpoint: G,
    finalize: bool,
) -> Result<String>
where
    F: FnOnce(&Path) -> Result<()>,
    G: FnMut(&str) -> Result<()>,
{
    validate_transaction_snapshots(
        paths,
        operation,
        &plan.id,
        plan.remove,
        plan.existed,
        &plan.before,
        &plan.after,
        catalog_upgrade,
    )?;
    execute_validated_locked(
        paths,
        plan,
        operation,
        catalog_upgrade,
        stage,
        checkpoint,
        finalize.into(),
    )
}

// Only the immutable snapshot comparison is shared by the two admission
// routes. Live catalog, ownership and selection checks stay under the lease.
fn execute_validated_locked<F, G>(
    paths: &Paths,
    plan: &Plan,
    operation: Option<Operation>,
    catalog_upgrade: Option<UpgradeContext<'_>>,
    stage: F,
    checkpoint: G,
    completion: Completion,
) -> Result<String>
where
    F: FnOnce(&Path) -> Result<()>,
    G: FnMut(&str) -> Result<()>,
{
    let metadata_only = operation.is_some() && operation != Some(Operation::Repair);
    if metadata_only {
        ensure!(
            plan.existed && !plan.remove && plan.selected_store.is_none(),
            "invalid metadata-only transaction"
        );
    }
    require_ready(paths)?;
    if super::catalog::read(&paths.manifest)? != plan.before {
        return Err(super::protocol::failure(
            crate::macos_live_lockscreen::protocol::ErrorCode::CatalogChanged,
            "manifest changed since planning; no import performed",
        ));
    }
    if !metadata_only {
        super::ownership::verify_existing(paths, &plan.id)?;
    }
    let backups = paths.state.join("backups");
    paths.safe_path(&backups)?;
    private_directories(&backups)?;
    expire_undo(paths)?;
    let prefix = if completion == Completion::UndoRemoval {
        UNDO_PREFIX
    } else {
        "txn-"
    };
    let temp = private_scratch(&backups, prefix)?;
    let dir = temp.path();
    let id = dir.file_name().unwrap().to_string_lossy().into_owned();
    let targets = paths.resources(&plan.id);
    let repair_identity = if !metadata_only {
        let before = super::ownership::current(paths, &plan.id)?;
        Some(MediaIdentity {
            published: before.clone(),
            before,
            publication: [None, None],
            displaced: if operation.is_none() {
                Some([
                    PublicationIdentity::optional(&targets[0])?,
                    PublicationIdentity::optional(&targets[1])?,
                ])
            } else {
                None
            },
        })
    } else {
        None
    };
    let mut old_exists = [false; 2];
    for (i, target) in targets.iter().enumerate().filter(|_| !metadata_only) {
        paths.safe_path(target)?;
        old_exists[i] = regular_exists(target)?;
        ensure!(
            !old_exists[i] || plan.existed,
            "unowned resource appeared after planning: {}",
            target.display()
        );
        if old_exists[i] && operation != Some(Operation::Repair) {
            copy_synced(target, &dir.join(OLD[i]))?;
        }
    }
    if let Some(identity) = &repair_identity {
        ensure!(
            identity
                .before
                .same_identity(&super::ownership::current(paths, &plan.id)?),
            "managed resources changed during backup"
        );
    }
    copy_bytes_synced(&dir.join("before.json"), &plan.before)?;
    copy_bytes_synced(&dir.join("after.json"), &plan.after)?;
    // All staging failures occur before publication of a journal or any shared
    // resource edit. The temporary backup directory is then removed by RAII.
    if !metadata_only || operation == Some(Operation::Protect) {
        stage(dir)?;
    }
    if !plan.remove && !metadata_only {
        for (i, name) in NEW.iter().enumerate() {
            if operation == Some(Operation::Repair) && old_exists[i] {
                ensure!(
                    !regular_exists(&dir.join(name))?,
                    "repair may stage only missing resources"
                );
                continue;
            }
            ensure!(
                regular_exists(&dir.join(name))?,
                "staged resource missing: {name}"
            );
            File::open(dir.join(name))?.sync_all()?;
        }
    }
    // Repair cannot change a durable generation or the catalog. It must not
    // acquire generation-retirement authority as a side effect.
    let durable_snapshot = if operation.is_none() || operation == Some(Operation::Protect) {
        super::durable::snapshot(paths, &plan.id)?
    } else {
        None
    };
    let mut journal = Journal {
        version: match operation {
            Some(Operation::Rename) => 2,
            Some(Operation::Reorder) => 3,
            Some(Operation::Activate) => bail!("activation uses its own transaction executor"),
            Some(Operation::Repair) => 12,
            Some(Operation::Protect) => 7,
            Some(Operation::CatalogUpgrade) => catalog_upgrade
                .context("catalog upgrade context missing")?
                .transition
                .journal_version(),
            None => 11,
        },
        operation,
        id: id.clone(),
        asset_id: plan.id.clone(),
        remove: plan.remove,
        existed: plan.existed,
        old_exists,
        phase: Phase::Prepared,
        ownership: None,
        activation: None,
        durable_snapshot,
        repair_identity,
        catalog_upgrade: catalog_upgrade.map(|context| context.evidence.clone()),
    };
    save_journal(dir, &journal)?;
    // Publish a durable directory entry before latest can reference it.
    sync_parent(dir)?;
    let dir = temp.keep();
    atomic_bytes(&paths.state.join("latest"), id.as_bytes())?;
    let commit_started = std::time::Instant::now();
    let result = apply_forward(paths, &dir, &mut journal, plan, checkpoint);
    super::diagnostics::stderr(format_args!(
        "[phonto timing] transaction_commit {:.3}s",
        commit_started.elapsed().as_secs_f64()
    ));
    if let Err(error) = result {
        if journal.phase == Phase::Applying || journal.phase == Phase::Committed {
            match restore_inner(paths, &dir, &mut journal, true) {
                Ok(()) => {
                    if completion != Completion::Retain {
                        super::cleanup::finish_transaction(paths, &id);
                    }
                    return Err(
                        error.context(format!("transaction failed and was rolled back ({id})"))
                    );
                }
                Err(restore_error) => {
                    return Err(super::protocol::failure(
                        crate::macos_live_lockscreen::protocol::ErrorCode::RecoveryRequired,
                        format!(
                            "transaction {id} needs recovery; no further writes attempted after recovery conflict. Original error: {error:#}. Recovery: {restore_error:#}"
                        ),
                    ));
                }
            }
        }
        if completion != Completion::Retain {
            super::cleanup::finish_transaction(paths, &id);
        }
        return Err(error).with_context(|| format!("transaction {id} did not commit"));
    }
    if completion == Completion::Clean {
        super::cleanup::finish_transaction(paths, &id);
    }
    Ok(id)
}

fn apply_forward<F>(
    paths: &Paths,
    dir: &Path,
    journal: &mut Journal,
    plan: &Plan,
    mut checkpoint: F,
) -> Result<()>
where
    F: FnMut(&str) -> Result<()>,
{
    let before = plan.before.as_slice();
    let selection_snapshot = plan.selected_store.as_deref();
    let snapshots_unchanged = || -> Result<()> {
        ensure!(
            super::catalog::read(&dir.join("before.json"))? == before
                && super::catalog::read(&dir.join("after.json"))? == plan.after,
            "staged catalog snapshots changed before commit"
        );
        Ok(())
    };
    let preflight = (|| -> Result<()> {
        snapshots_unchanged()?;
        if super::catalog::read(&paths.manifest)? != before {
            return Err(super::protocol::failure(
                crate::macos_live_lockscreen::protocol::ErrorCode::CatalogChanged,
                "manifest changed during staging",
            ));
        }
        if !journal.is_metadata_only() {
            super::ownership::verify_existing(paths, &journal.asset_id)?;
            check_resource_state(paths, dir, journal, State::Before)?;
        }
        if journal.operation == Some(Operation::Protect) {
            super::ownership::verify_existing(paths, &journal.asset_id)?;
            super::durable::verify_cached_generation(
                paths,
                &journal.asset_id,
                &fs::read(dir.join("after.json"))?,
            )?;
        }
        if let Some(evidence) = &journal.catalog_upgrade {
            super::catalog_compatibility::check_environment(paths, evidence)?;
        }
        if journal.operation.is_none() && !journal.remove {
            super::catalog_compatibility::require_compatible(paths)?;
        }
        if journal.remove {
            let now = selection::ensure_not_selected(&paths.selection, &journal.asset_id)?;
            if let Some(previous) = selection_snapshot {
                ensure!(
                    now == previous,
                    "wallpaper selection changed during staging; retry after selecting another wallpaper"
                );
            }
        }
        Ok(())
    })();
    if let Err(error) = preflight {
        journal.phase = Phase::Aborted;
        save_journal(dir, journal)?;
        return Err(error);
    }
    journal.phase = Phase::Applying;
    save_journal(dir, journal)?;
    checkpoint("applying")?;
    let targets = paths.resources(&journal.asset_id);
    let mut written_ownership = super::ownership::Receipt {
        files: [None, None],
    };
    let writes_media = !journal.is_metadata_only();
    for (i, target) in targets.iter().enumerate().filter(|_| writes_media) {
        paths.safe_path(target)?;
        if journal.operation == Some(Operation::Repair) && journal.old_exists[i] {
            // Present resources are outside a missing-resource repair's writes.
        } else if journal.remove && journal.version == 11 {
            displace_original(dir, journal, i, target)?;
        } else {
            ensure!(
                !journal.remove && matches!(journal.version, 11 | 12),
                "missing current publication authority"
            );
            publish_resource(paths, dir, journal, i, target, &mut checkpoint)?;
        }
        written_ownership.files[i] = super::ownership::stamp(target)?;
        if let Some(identity) = journal.repair_identity.as_ref() {
            if journal.remove {
                ensure!(
                    written_ownership.files[i].is_none(),
                    "resource appeared during removal"
                );
            } else if let Some(claim) = &identity.publication[i] {
                ensure!(
                    claim.matches(target, true)?,
                    "published resource was replaced"
                );
            } else {
                ensure!(
                    super::ownership::same_stamp(
                        &identity.before.files[i],
                        &written_ownership.files[i]
                    ),
                    "untouched resource changed during repair"
                );
            }
        }
        if let Some(identity) = &mut journal.repair_identity {
            identity.published.files[i] = written_ownership.files[i].clone();
            save_journal(dir, journal)?;
            checkpoint(if i == 0 {
                "video_identity_saved"
            } else {
                "thumbnail_identity_saved"
            })?;
        }
        checkpoint(if i == 0 { "video" } else { "thumbnail" })?;
    }
    if super::catalog::read(&paths.manifest)? != before {
        if journal.is_metadata_only() {
            // No shared resource or manifest has been changed by metadata editing yet.
            // Preserve the other writer's catalog and leave this attempt aborted,
            // rather than forcing recovery of a change we never committed.
            journal.phase = Phase::Aborted;
            save_journal(dir, journal)?;
        }
        return Err(super::protocol::failure(
            crate::macos_live_lockscreen::protocol::ErrorCode::CatalogChanged,
            "manifest changed before commit; recovery will not overwrite that change",
        ));
    }
    if journal.remove {
        let now = selection::ensure_not_selected(&paths.selection, &journal.asset_id)?;
        if let Some(previous) = selection_snapshot {
            ensure!(now == previous, "wallpaper selection changed before commit");
        }
    }
    if writes_media {
        ensure!(
            written_ownership.same_identity(&super::ownership::current(paths, &journal.asset_id)?),
            "resource changed before catalog publication"
        );
    }
    if journal.operation != Some(Operation::Repair) {
        if let Some(evidence) = &journal.catalog_upgrade
            && let Err(error) = super::catalog_compatibility::check_environment(paths, evidence)
        {
            journal.phase = Phase::Aborted;
            save_journal(dir, journal)?;
            return Err(super::protocol::tag(
                error,
                super::protocol::ErrorCode::CatalogChanged,
            ));
        }
        if journal.operation.is_none() && !journal.remove {
            super::catalog_compatibility::require_compatible(paths)?;
        }
        replace_checked(&paths.manifest, &plan.after, || {
            snapshots_unchanged()?;
            paths.check()?;
            if writes_media {
                ensure!(
                    written_ownership
                        .same_identity(&super::ownership::current(paths, &journal.asset_id)?),
                    "deployment identity changed before catalog replacement"
                );
            }
            if let Some(previous) = selection_snapshot {
                ensure!(
                    selection::ensure_not_selected(&paths.selection, &journal.asset_id)?
                        == previous,
                    "wallpaper selection changed before catalog replacement"
                );
            }
            if super::catalog::read(&paths.manifest)? != before {
                return Err(super::protocol::failure(
                    super::protocol::ErrorCode::CatalogChanged,
                    "catalog changed immediately before replacement",
                ));
            }
            Ok(())
        })?;
    }
    checkpoint("manifest")?;
    journal.phase = Phase::Committed;
    journal.ownership = (!journal.is_metadata_only()).then_some(written_ownership);
    save_journal(dir, journal)?;
    Ok(())
}

pub(super) fn backend_state(paths: &Paths) -> (&'static str, Option<String>) {
    match super::uninstall::maintenance_state(paths) {
        Ok(true) => return ("maintenance_required", None),
        Err(_) => return ("unavailable", None),
        Ok(false) => {}
    }
    match recovery_candidate(paths) {
        Ok(None) => ("ready", None),
        Ok(Some(id)) => match read_journal(paths, &id) {
            Ok((_, journal))
                if id.starts_with(UNDO_PREFIX)
                    && !journal.phase.pending()
                    && journal.phase != Phase::Committed =>
            {
                ("ready", None)
            }
            Ok((_, journal)) => (
                if journal.phase.pending() {
                    "recovery_required"
                } else {
                    "ready"
                },
                Some(id),
            ),
            Err(_) => ("unavailable", Some(id)),
        },
        Err(_) => ("unavailable", None),
    }
}
