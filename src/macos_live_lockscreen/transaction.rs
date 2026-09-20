//! Journaled local transactions. The lock coordinates Phonto instances, not
//! Apple's processes. Byte comparisons detect external edits; no API can lock
//! Apple's manifest against every external writer during the final rename.
use super::{
    install::{Paths, Plan, validate_catalog},
    selection,
};
use anyhow::{Context, Result, bail, ensure};
use serde::{Deserialize, Serialize};
use std::{
    fs::{self, File, OpenOptions},
    io::{Read, Write},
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
}
impl Journal {
    fn is_metadata_only(&self) -> bool {
        self.operation.is_some()
    }
}
const OLD: [&str; 2] = ["old-video.mov", "old-thumbnail.png"];
const NEW: [&str; 2] = ["new-video.mov", "new-thumbnail.png"];

pub(super) struct Lock {
    _file: File,
}
impl Lock {
    pub(super) fn acquire(paths: &Paths) -> Result<Self> {
        paths.check()?;
        fs::create_dir_all(&paths.state)?;
        let path = paths.state.join("operation.lock");
        paths.safe_path(&path)?;
        let file = OpenOptions::new()
            .read(true)
            .write(true)
            .create(true)
            .truncate(false)
            .open(&path)?;
        file.try_lock().map_err(|e| {
            super::protocol::failure(
                crate::macos_live_lockscreen::protocol::ErrorCode::Busy,
                format!("another Phonto transaction is running: {e}"),
            )
        })?;
        Ok(Self { _file: file })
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
        _ => false,
    };
    ensure!(
        supported && journal.id == id,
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
    Ok((dir, journal))
}
fn save_journal(dir: &Path, journal: &Journal) -> Result<()> {
    atomic_bytes(
        &dir.join("journal.json"),
        &serde_json::to_vec_pretty(journal)?,
    )
}
fn require_ready(paths: &Paths) -> Result<()> {
    super::uninstall::require_ready(paths)?;
    if let Some(id) = latest(paths)? {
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

pub(super) struct ResourceProof {
    pub id: String,
    pub snapshots: [Option<PathBuf>; 2],
    pub ownership: Option<super::ownership::Receipt>,
}

pub(super) fn validated_resources(paths: &Paths, id: &str) -> Result<Vec<ResourceProof>> {
    let (dir, journal) = read_journal(paths, id)?;
    let before = fs::read(dir.join("before.json"))?;
    let after = fs::read(dir.join("after.json"))?;
    validate_transaction_snapshots(
        paths,
        journal.operation,
        &journal.asset_id,
        journal.remove,
        journal.existed,
        &before,
        &after,
    )?;
    if journal.is_metadata_only() {
        for name in OLD.into_iter().chain(NEW) {
            ensure!(
                !regular_exists(&dir.join(name))?,
                "metadata journal unexpectedly contains media"
            );
        }
        return Ok(Vec::new());
    }
    for i in 0..2 {
        ensure!(
            regular_exists(&dir.join(OLD[i]))? == journal.old_exists[i],
            "journal does not match saved resource presence"
        );
        if !journal.remove {
            ensure!(
                regular_exists(&dir.join(NEW[i]))?,
                "staged resource backup is missing"
            );
        }
    }
    let mut result = Vec::new();
    for names in [OLD, NEW] {
        let mut files = [None, None];
        for i in 0..2 {
            let path = dir.join(names[i]);
            if regular_exists(&path)? {
                files[i] = Some(path);
            }
        }
        result.push(ResourceProof {
            id: journal.asset_id.clone(),
            snapshots: files,
            ownership: journal.ownership.clone(),
        });
    }
    Ok(result)
}

/// Before GC removes the last media proof, retain only identities of live
/// resources that still match that proof. Failure leaves the journal intact.
pub(super) fn preserve_ownership(paths: &Paths, id: &str) -> Result<()> {
    use super::{install, ownership};
    let (dir, journal) = read_journal(paths, id)?;
    ensure!(
        !journal.phase.pending(),
        "unfinished ownership evidence must be retained"
    );
    let candidates = validated_resources(paths, id)?;
    if journal.is_metadata_only() {
        return Ok(());
    }
    let actual = ownership::current(paths, &journal.asset_id)?;
    if actual.files.iter().all(Option::is_none) {
        return ownership::forget_absent(paths, &journal.asset_id);
    }
    let receipts = ownership::read(paths)?;
    if receipts
        .get(&journal.asset_id)
        .is_some_and(|saved| ownership::verify(saved, &actual).is_ok())
    {
        return Ok(());
    }
    if let Some(expected) = &journal.ownership {
        ownership::verify(expected, &actual)?;
    }
    if journal.ownership.is_none() && !receipts.contains_key(&journal.asset_id) {
        ensure!(
            !super::cleanup::historical_resources(paths)?
                .iter()
                .any(|proof| { proof.id == journal.asset_id && proof.ownership.is_some() }),
            "a legacy snapshot cannot replace recorded transaction identities"
        );
    }
    let catalog: serde_json::Value = serde_json::from_slice(&fs::read(&paths.manifest)?)?;
    validate_catalog(&catalog)?;
    if let Some(asset) = catalog["assets"]
        .as_array()
        .unwrap()
        .iter()
        .find(|asset| asset["id"].as_str() == Some(&journal.asset_id))
    {
        install::ensure_exclusive_owned(asset, &journal.asset_id, paths)?;
    }
    let replace = journal.ownership.is_some() && latest(paths)?.as_deref() == Some(id);
    let targets = paths.resources(&journal.asset_id);
    let matches = |files: &[Option<std::path::PathBuf>; 2]| -> Result<bool> {
        for index in 0..2 {
            if actual.files[index].is_some() {
                let Some(proof) = &files[index] else {
                    return Ok(false);
                };
                if !files_equal(&targets[index], proof)? {
                    return Ok(false);
                }
            }
        }
        Ok(true)
    };
    if receipts.contains_key(&journal.asset_id) {
        ensure!(
            replace,
            "live media no longer matches its receipt; older recovery proof must be retained"
        );
        let expected = if journal.phase == Phase::Committed && !journal.remove {
            NEW
        } else {
            OLD
        };
        let files = expected.map(|name| {
            let file = dir.join(name);
            file.exists().then_some(file)
        });
        ensure!(
            matches(&files)?,
            "live media does not match the terminal transaction outcome"
        );
    } else {
        let mut proven = false;
        for candidate in &candidates {
            proven |= matches(&candidate.snapshots)?;
        }
        ensure!(
            proven,
            "live managed media has no matching recovery proof; cleanup refused"
        );
    }
    ownership::record_proven(paths, &journal.asset_id, actual, replace)
}

/// Historical-backup fixtures deliberately exercise the legacy recovery contract.
#[cfg(test)]
pub(super) fn execute_retained_fixture<F>(paths: &Paths, plan: &Plan, stage: F) -> Result<String>
where
    F: FnOnce(&Path) -> Result<()>,
{
    execute_checked(paths, plan, None, stage, |_| Ok(()), false)
}

#[cfg(test)]
fn metadata_retained_fixture(paths: &Paths, plan: &Plan, reorder: bool) -> Result<String> {
    execute_checked(
        paths,
        plan,
        Some(if reorder {
            Operation::Reorder
        } else {
            Operation::Rename
        }),
        |_| Ok(()),
        |_| Ok(()),
        false,
    )
}

#[cfg(test)]
pub(super) fn execute_rename_retained_fixture(paths: &Paths, plan: &Plan) -> Result<String> {
    metadata_retained_fixture(paths, plan, false)
}

#[cfg(test)]
pub(super) fn execute_reorder_retained_fixture(paths: &Paths, plan: &Plan) -> Result<String> {
    metadata_retained_fixture(paths, plan, true)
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

fn execute_checked<F, G>(
    paths: &Paths,
    plan: &Plan,
    operation: Option<Operation>,
    stage: F,
    checkpoint: G,
    finalize: bool,
) -> Result<String>
where
    F: FnOnce(&Path) -> Result<()>,
    G: FnMut(&str) -> Result<()>,
{
    let metadata_only = operation.is_some();
    if metadata_only {
        ensure!(
            plan.existed && !plan.remove && plan.selected_store.is_none(),
            "invalid metadata-only transaction"
        );
    }
    validate_transaction_snapshots(
        paths,
        operation,
        &plan.id,
        plan.remove,
        plan.existed,
        &plan.before,
        &plan.after,
    )?;
    let _lock = Lock::acquire(paths)?;
    require_ready(paths)?;
    if fs::read(&paths.manifest)? != plan.before {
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
    fs::create_dir_all(&backups)?;
    let temp = tempfile::Builder::new()
        .prefix("txn-")
        .tempdir_in(&backups)?;
    let dir = temp.path();
    let id = dir.file_name().unwrap().to_string_lossy().into_owned();
    let targets = paths.resources(&plan.id);
    let mut old_exists = [false; 2];
    for (i, target) in targets.iter().enumerate().filter(|_| !metadata_only) {
        paths.safe_path(target)?;
        old_exists[i] = regular_exists(target)?;
        ensure!(
            !old_exists[i] || plan.existed,
            "unowned resource appeared after planning: {}",
            target.display()
        );
        if old_exists[i] {
            copy_synced(target, &dir.join(OLD[i]))?;
        }
    }
    copy_bytes_synced(&dir.join("before.json"), &plan.before)?;
    copy_bytes_synced(&dir.join("after.json"), &plan.after)?;
    // All staging failures occur before publication of a journal or any shared
    // resource edit. The temporary backup directory is then removed by RAII.
    if !metadata_only {
        stage(dir)?;
    }
    if !plan.remove && !metadata_only {
        for name in NEW {
            ensure!(
                regular_exists(&dir.join(name))?,
                "staged resource missing: {name}"
            );
            File::open(dir.join(name))?.sync_all()?;
        }
    }
    let mut journal = Journal {
        version: match operation {
            Some(Operation::Rename) => 2,
            Some(Operation::Reorder) => 3,
            None => 1,
        },
        operation,
        id: id.clone(),
        asset_id: plan.id.clone(),
        remove: plan.remove,
        existed: plan.existed,
        old_exists,
        phase: Phase::Prepared,
        ownership: None,
    };
    save_journal(dir, &journal)?;
    // Publish a durable directory entry before latest can reference it.
    sync_parent(dir)?;
    let dir = temp.keep();
    atomic_bytes(&paths.state.join("latest"), id.as_bytes())?;
    let commit_started = std::time::Instant::now();
    let result = apply_forward(
        paths,
        &dir,
        &mut journal,
        plan.selected_store.as_deref(),
        checkpoint,
    );
    eprintln!(
        "[phonto timing] transaction_commit {:.3}s",
        commit_started.elapsed().as_secs_f64()
    );
    if let Err(error) = result {
        if journal.phase == Phase::Applying || journal.phase == Phase::Committed {
            match restore_inner(paths, &dir, &mut journal, true) {
                Ok(()) => {
                    if finalize {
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
        if finalize {
            super::cleanup::finish_transaction(paths, &id);
        }
        return Err(error).with_context(|| format!("transaction {id} did not commit"));
    }
    if finalize {
        super::cleanup::finish_transaction(paths, &id);
    }
    Ok(id)
}

fn apply_forward<F>(
    paths: &Paths,
    dir: &Path,
    journal: &mut Journal,
    selection_snapshot: Option<&[u8]>,
    mut checkpoint: F,
) -> Result<()>
where
    F: FnMut(&str) -> Result<()>,
{
    let before = fs::read(dir.join("before.json"))?;
    let preflight = (|| -> Result<()> {
        if fs::read(&paths.manifest)? != before {
            return Err(super::protocol::failure(
                crate::macos_live_lockscreen::protocol::ErrorCode::CatalogChanged,
                "manifest changed during staging",
            ));
        }
        if !journal.is_metadata_only() {
            super::ownership::verify_existing(paths, &journal.asset_id)?;
            check_resource_state(paths, dir, journal, State::Before)?;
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
    for (i, target) in targets
        .iter()
        .enumerate()
        .filter(|_| !journal.is_metadata_only())
    {
        paths.safe_path(target)?;
        if journal.remove {
            remove_regular(target)?;
        } else {
            atomic_copy(&dir.join(NEW[i]), target)?;
        }
        written_ownership.files[i] = super::ownership::stamp(target)?;
        checkpoint(if i == 0 { "video" } else { "thumbnail" })?;
    }
    if fs::read(&paths.manifest)? != before {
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
    atomic_copy(&dir.join("after.json"), &paths.manifest)?;
    checkpoint("manifest")?;
    journal.phase = Phase::Committed;
    journal.ownership = (!journal.is_metadata_only()).then_some(written_ownership);
    save_journal(dir, journal)?;
    Ok(())
}

#[derive(Clone, Copy)]
enum State {
    Before,
    After,
    Either,
}
fn check_resource_state(paths: &Paths, dir: &Path, journal: &Journal, state: State) -> Result<()> {
    for (i, target) in paths.resources(&journal.asset_id).iter().enumerate() {
        paths.safe_path(target)?;
        let before = matches_file(
            target,
            if journal.old_exists[i] {
                Some(dir.join(OLD[i]))
            } else {
                None
            },
        )?;
        let after = matches_file(
            target,
            if journal.remove {
                None
            } else {
                Some(dir.join(NEW[i]))
            },
        )?;
        let matches = match state {
            State::Before => before,
            State::After => after,
            State::Either => before || after,
        };
        if !matches {
            return Err(super::protocol::failure(
                crate::macos_live_lockscreen::protocol::ErrorCode::CatalogChanged,
                format!(
                    "resource changed outside this transaction: {}",
                    target.display()
                ),
            ));
        }
    }
    Ok(())
}
fn matches_file(path: &Path, expected: Option<PathBuf>) -> Result<bool> {
    if !regular_exists(path)? {
        return Ok(expected.is_none());
    }
    match expected {
        Some(expected) => files_equal(path, &expected),
        None => Ok(false),
    }
}
pub(super) fn regular_exists(path: &Path) -> Result<bool> {
    match fs::symlink_metadata(path) {
        Ok(meta) => {
            ensure!(
                meta.is_file() && !meta.file_type().is_symlink(),
                "expected a regular file: {}",
                path.display()
            );
            Ok(true)
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(false),
        Err(e) => Err(e.into()),
    }
}
pub(super) fn files_equal(a: &Path, b: &Path) -> Result<bool> {
    ensure!(
        regular_exists(b)?,
        "backup file is missing: {}",
        b.display()
    );
    let mut a = File::open(a)?;
    let mut b = File::open(b)?;
    if a.metadata()?.len() != b.metadata()?.len() {
        return Ok(false);
    }
    let mut left = [0; 65536];
    let mut right = [0; 65536];
    loop {
        let n = a.read(&mut left)?;
        if n == 0 {
            return Ok(true);
        }
        b.read_exact(&mut right[..n])?;
        if left[..n] != right[..n] {
            return Ok(false);
        }
    }
}

pub(super) fn restore(paths: &Paths, id: &str, dry_run: bool) -> Result<()> {
    paths.check()?;
    // This branch performs no directory creation, lock acquisition or journal edit.
    if dry_run {
        let (dir, journal) = load_restore(paths, id)?;
        check_restore(paths, &dir, &journal)?;
        return Ok(());
    }
    let _lock = Lock::acquire(paths)?;
    let (dir, mut journal) = load_restore(paths, id)?;
    restore_inner(paths, &dir, &mut journal, false)?;
    super::cleanup::finish_transaction(paths, id);
    Ok(())
}
fn load_restore(paths: &Paths, id: &str) -> Result<(PathBuf, Journal)> {
    ensure!(
        latest(paths)?.as_deref() == Some(id),
        "only the latest transaction can be restored"
    );
    let (dir, journal) = read_journal(paths, id)?;
    ensure!(
        matches!(
            journal.phase,
            Phase::Prepared | Phase::Applying | Phase::Committed | Phase::RollingBack
        ),
        "backup is already restored, rolled back or aborted"
    );
    Ok((dir, journal))
}
fn check_restore(paths: &Paths, dir: &Path, journal: &Journal) -> Result<()> {
    ensure!(
        latest(paths)?.as_deref() == Some(&journal.id),
        "only the latest transaction can be restored"
    );
    let before = fs::read(dir.join("before.json"))?;
    let after = fs::read(dir.join("after.json"))?;
    validate_catalog(&serde_json::from_slice(&before)?)?;
    validate_catalog(&serde_json::from_slice(&after)?)?;
    validate_transaction_snapshots(
        paths,
        journal.operation,
        &journal.asset_id,
        journal.remove,
        journal.existed,
        &before,
        &after,
    )?;
    for (i, name) in OLD
        .iter()
        .enumerate()
        .filter(|_| !journal.is_metadata_only())
    {
        ensure!(
            regular_exists(&dir.join(name))? == journal.old_exists[i],
            "journal does not match saved resource presence"
        );
    }
    let current = fs::read(&paths.manifest)?;
    let state = match journal.phase {
        Phase::Committed => {
            if !(current == after) {
                return Err(super::protocol::failure(
                    crate::macos_live_lockscreen::protocol::ErrorCode::CatalogChanged,
                    "manifest changed after this transaction; refusing to restore an old catalog",
                ));
            }
            State::After
        }
        Phase::Prepared => {
            if !(current == before) {
                return Err(super::protocol::failure(
                    crate::macos_live_lockscreen::protocol::ErrorCode::CatalogChanged,
                    "manifest changed since transaction preparation",
                ));
            }
            State::Before
        }
        Phase::Applying | Phase::RollingBack => {
            if !(current == before || current == after) {
                return Err(super::protocol::failure(
                    crate::macos_live_lockscreen::protocol::ErrorCode::CatalogChanged,
                    "manifest changed outside the interrupted transaction",
                ));
            }
            State::Either
        }
        _ => bail!("this transaction cannot be restored"),
    };
    if !journal.is_metadata_only() {
        check_resource_state(paths, dir, journal, state)?;
    }
    // Reversing a fresh install removes an entry. Never remove one that the user
    // has subsequently selected, even when recovering an interrupted import.
    if !journal.is_metadata_only() && !journal.remove && !journal.existed {
        selection::ensure_not_selected(&paths.selection, &journal.asset_id)?;
    }
    Ok(())
}
fn restore_inner(paths: &Paths, dir: &Path, journal: &mut Journal, automatic: bool) -> Result<()> {
    restore_checked(paths, dir, journal, automatic, |_| Ok(()))
}

fn restore_checked<F>(
    paths: &Paths,
    dir: &Path,
    journal: &mut Journal,
    automatic: bool,
    mut checkpoint: F,
) -> Result<()>
where
    F: FnMut(&str) -> Result<()>,
{
    check_restore(paths, dir, journal)?;
    journal.phase = Phase::RollingBack;
    journal.ownership = None;
    save_journal(dir, journal)?;
    let mut written_ownership = super::ownership::Receipt {
        files: [None, None],
    };
    // Recheck all persisted snapshots before each destructive step. A concurrent
    // external edit is never silently accepted as a state to roll back over.
    for (i, target) in paths
        .resources(&journal.asset_id)
        .iter()
        .enumerate()
        .filter(|_| !journal.is_metadata_only())
    {
        checkpoint(if i == 0 {
            "before_video"
        } else {
            "before_thumbnail"
        })?;
        check_restore(paths, dir, journal)?;
        if journal.old_exists[i] {
            atomic_copy(&dir.join(OLD[i]), target)?;
        } else {
            remove_regular(target)?;
        }
        written_ownership.files[i] = super::ownership::stamp(target)?;
    }
    checkpoint("before_manifest")?;
    check_restore(paths, dir, journal)?;
    atomic_copy(&dir.join("before.json"), &paths.manifest)?;
    journal.phase = if automatic {
        Phase::RolledBack
    } else {
        Phase::Restored
    };
    journal.ownership = (!journal.is_metadata_only()).then_some(written_ownership);
    save_journal(dir, journal)?;
    Ok(())
}

#[cfg(test)]
pub(super) fn restore_checked_fixture<F>(paths: &Paths, id: &str, checkpoint: F) -> Result<()>
where
    F: FnMut(&str) -> Result<()>,
{
    let _lock = Lock::acquire(paths)?;
    let (dir, mut journal) = load_restore(paths, id)?;
    restore_checked(paths, &dir, &mut journal, false, checkpoint)
}

fn validate_transaction_snapshots(
    paths: &Paths,
    operation: Option<Operation>,
    id: &str,
    remove: bool,
    existed: bool,
    before: &[u8],
    after: &[u8],
) -> Result<()> {
    match operation {
        Some(Operation::Rename) => validate_rename_snapshots(paths, id, before, after),
        Some(Operation::Reorder) => validate_reorder_snapshots(paths, id, before, after),
        None => validate_resource_snapshots(paths, id, remove, existed, before, after),
    }
}

/// Version 1 imports may replace only their target asset and repair the owned
/// category. This independently checks persisted data, including legacy backups;
/// it never rebuilds a plan using the current catalog or an original video path.
fn validate_resource_snapshots(
    paths: &Paths,
    id: &str,
    remove: bool,
    existed: bool,
    before: &[u8],
    after: &[u8],
) -> Result<()> {
    use super::install::{canonical_id, ensure_owned};
    use serde_json::Value;
    canonical_id(id)?;
    ensure!(!remove || existed, "deletion journal has no existing asset");
    let mut before: Value = serde_json::from_slice(before)?;
    let mut after: Value = serde_json::from_slice(after)?;
    validate_catalog(&before)?;
    validate_catalog(&after)?;
    for (catalog, expected) in [(&before, existed), (&after, !remove)] {
        let target = catalog["assets"]
            .as_array()
            .unwrap()
            .iter()
            .find(|asset| asset["id"].as_str() == Some(id));
        ensure!(
            target.is_some() == expected,
            "journal operation does not match snapshot asset presence"
        );
        if let Some(asset) = target {
            ensure_owned(asset, id, paths)?;
        }
    }
    validate_resource_categories(&before, &after)?;
    // Preserve all non-target assets, including their unknown fields and relative
    // order. Historical imports appended the target; newer imports insert it
    // after the last owned asset, so its own array position is not prescribed.
    for catalog in [&mut before, &mut after] {
        catalog["assets"]
            .as_array_mut()
            .unwrap()
            .retain(|asset| asset["id"].as_str() != Some(id));
        catalog["categories"]
            .as_array_mut()
            .unwrap()
            .retain(|category| category["id"].as_str() != Some(super::install::CATEGORY));
    }
    ensure!(
        before == after,
        "resource backup changes unrelated catalog fields or entry order"
    );
    Ok(())
}

/// Known repair fields may be stale or missing in the old owned category. Merge
/// only their canonical new values, retaining every unknown field and nested
/// subcategory. Removing the final owned asset legitimately removes its category.
fn validate_resource_categories(
    before: &serde_json::Value,
    after: &serde_json::Value,
) -> Result<()> {
    use super::install::{CATEGORY, SUBCATEGORY, own};
    use serde_json::{Value, json};
    let find_category = |catalog: &Value| {
        catalog["categories"]
            .as_array()
            .unwrap()
            .iter()
            .find(|category| category["id"].as_str() == Some(CATEGORY))
            .cloned()
    };
    let original = find_category(before);
    let actual = find_category(after);
    for category in [&original, &actual].into_iter().flatten() {
        ensure!(
            category["localizedNameKey"].as_str() == Some("Phonto"),
            "resource backup has a Phonto category ID collision"
        );
    }
    let representative = after["assets"]
        .as_array()
        .unwrap()
        .iter()
        .find(|asset| own(asset));
    let Some(representative) = representative else {
        ensure!(
            actual.is_none(),
            "resource backup leaves an empty Phonto category"
        );
        return Ok(());
    };
    let id = representative["id"]
        .as_str()
        .context("representative has no ID")?;
    let preview = representative["previewImage"]
        .as_str()
        .filter(|value| !value.is_empty())
        .context("representative has no preview")?;
    let mut expected = original.unwrap_or_else(|| json!({}));
    let mut subcategories = match expected.get("subcategories") {
        Some(value) => value
            .as_array()
            .context("Phonto subcategories are not an array")?
            .clone(),
        None => Vec::new(),
    };
    ensure!(
        subcategories
            .iter()
            .filter(|c| c["id"].as_str() == Some(SUBCATEGORY))
            .count()
            <= 1,
        "duplicate Phonto subcategory in resource backup"
    );
    let sub_index = subcategories
        .iter()
        .position(|c| c["id"].as_str() == Some(SUBCATEGORY));
    let mut subcategory = sub_index
        .map(|i| subcategories[i].clone())
        .unwrap_or_else(|| json!({}));
    if sub_index.is_some() {
        ensure!(
            subcategory["localizedNameKey"].as_str() == Some("Phonto"),
            "resource backup has a Phonto subcategory ID collision"
        );
    }
    for (target, fields) in [
        (
            &mut subcategory,
            json!({"id":SUBCATEGORY,"representativeAssetID":id,"previewImage":preview,"localizedDescriptionKey":"Phonto","localizedNameKey":"Phonto","preferredOrder":0}),
        ),
        (
            &mut expected,
            json!({"id":CATEGORY,"representativeAssetID":id,"previewImage":preview,"localizedDescriptionKey":"Phonto","localizedNameKey":"Phonto","preferredOrder":-1}),
        ),
    ] {
        target
            .as_object_mut()
            .context("Phonto category is not an object")?
            .extend(fields.as_object().unwrap().clone());
    }
    if let Some(index) = sub_index {
        subcategories[index] = subcategory;
    } else {
        subcategories.push(subcategory);
    }
    expected["subcategories"] = Value::Array(subcategories);
    ensure!(
        actual.as_ref() == Some(&expected),
        "resource backup changes unrelated Phonto category fields or subcategories"
    );
    Ok(())
}

/// Independently restrict saved reorder snapshots before committing or restoring.
/// Assets are compared by ID; their allowed positions are the original owned slots.
fn validate_reorder_snapshots(paths: &Paths, id: &str, before: &[u8], after: &[u8]) -> Result<()> {
    use super::install::{CATEGORY, SUBCATEGORY, canonical_id, ensure_owned, own};
    use serde_json::Value;
    ensure!(
        id == CATEGORY,
        "reorder journal must target the Phonto category"
    );
    let mut before: Value = serde_json::from_slice(before)?;
    let mut after: Value = serde_json::from_slice(after)?;
    validate_catalog(&before)?;
    validate_catalog(&after)?;
    let original = before["assets"].as_array().unwrap();
    let reordered = after["assets"].as_array().unwrap();
    ensure!(
        original.len() == reordered.len(),
        "reorder changed the asset count"
    );
    let mut originals = std::collections::HashMap::new();
    for asset in original.iter().filter(|asset| own(asset)) {
        let id = asset["id"].as_str().unwrap();
        canonical_id(id)?;
        ensure_owned(asset, id, paths)?;
        let mut comparable = asset.clone();
        comparable.as_object_mut().unwrap().remove("preferredOrder");
        originals.insert(id, comparable);
    }
    let mut rank = 0i64;
    for (left, right) in original.iter().zip(reordered) {
        ensure!(
            own(left) == own(right),
            "reorder moved a non-Phonto asset slot"
        );
        if !own(right) {
            ensure!(left == right, "reorder changed a non-Phonto asset");
            continue;
        }
        let id = right["id"].as_str().unwrap();
        canonical_id(id)?;
        ensure_owned(right, id, paths)?;
        ensure!(
            right["preferredOrder"].as_i64() == Some(rank),
            "reorder has nonsequential preferredOrder"
        );
        rank = rank.checked_add(1).context("reorder rank overflow")?;
        let mut comparable = right.clone();
        comparable.as_object_mut().unwrap().remove("preferredOrder");
        ensure!(
            originals.remove(id).as_ref() == Some(&comparable),
            "reorder changed owned asset fields or IDs"
        );
    }
    ensure!(
        rank > 0 && originals.is_empty(),
        "reorder changed the owned asset set"
    );
    let representative = reordered.iter().find(|asset| own(asset)).unwrap().clone();
    // Remove only the explicitly permitted representative fields, retaining all
    // nested unknown data and other subcategories in both snapshots.
    for (catalog, require_representative) in [(&mut before, false), (&mut after, true)] {
        let category = catalog["categories"]
            .as_array_mut()
            .unwrap()
            .iter_mut()
            .find(|category| category["id"].as_str() == Some(CATEGORY))
            .context("reorder category missing")?;
        ensure!(
            category["localizedNameKey"].as_str() == Some("Phonto"),
            "reorder category ID collision"
        );
        if require_representative {
            ensure!(
                category["representativeAssetID"] == representative["id"]
                    && category["previewImage"] == representative["previewImage"],
                "reorder category representative is not its first owned asset"
            );
        }
        category
            .as_object_mut()
            .unwrap()
            .remove("representativeAssetID");
        category.as_object_mut().unwrap().remove("previewImage");
        let subcategories = category["subcategories"]
            .as_array_mut()
            .context("reorder subcategories missing")?;
        ensure!(
            subcategories
                .iter()
                .filter(|category| category["id"].as_str() == Some(SUBCATEGORY))
                .count()
                == 1,
            "reorder subcategory missing or duplicated"
        );
        let subcategory = subcategories
            .iter_mut()
            .find(|category| category["id"].as_str() == Some(SUBCATEGORY))
            .unwrap();
        ensure!(
            subcategory["localizedNameKey"].as_str() == Some("Phonto"),
            "reorder subcategory ID collision"
        );
        if require_representative {
            ensure!(
                subcategory["representativeAssetID"] == representative["id"]
                    && subcategory["previewImage"] == representative["previewImage"],
                "reorder subcategory representative is not its first owned asset"
            );
        }
        subcategory
            .as_object_mut()
            .unwrap()
            .remove("representativeAssetID");
        subcategory.as_object_mut().unwrap().remove("previewImage");
        catalog.as_object_mut().unwrap().remove("assets");
    }
    ensure!(before == after, "reorder changed unrelated catalog fields");
    Ok(())
}

/// A rename backup can only reverse the two display-name fields. Validate
/// persisted snapshots before recovery too, without reading any video data.
fn validate_rename_snapshots(paths: &Paths, id: &str, before: &[u8], after: &[u8]) -> Result<()> {
    let mut before: serde_json::Value = serde_json::from_slice(before)?;
    let mut after: serde_json::Value = serde_json::from_slice(after)?;
    for catalog in [&mut before, &mut after] {
        validate_catalog(catalog)?;
        let asset = catalog["assets"]
            .as_array_mut()
            .unwrap()
            .iter_mut()
            .find(|asset| asset["id"].as_str() == Some(id))
            .context("rename snapshot is missing its existing asset")?;
        super::install::ensure_owned(asset, id, paths)?;
        let object = asset
            .as_object_mut()
            .context("rename asset is not an object")?;
        object.remove("accessibilityLabel");
        object.remove("localizedNameKey");
    }
    ensure!(
        before == after,
        "rename backup changes more than display-name fields"
    );
    Ok(())
}

fn copy_bytes_synced(path: &Path, bytes: &[u8]) -> Result<()> {
    let mut file = OpenOptions::new().write(true).create_new(true).open(path)?;
    file.write_all(bytes)?;
    file.sync_all()?;
    Ok(())
}
pub(super) fn copy_synced(source: &Path, target: &Path) -> Result<()> {
    fs::copy(source, target)?;
    File::open(target)?.sync_all()?;
    Ok(())
}
pub(super) fn sync_parent(path: &Path) -> Result<()> {
    File::open(path.parent().context("path has no parent")?)?.sync_all()?;
    Ok(())
}
pub(super) fn atomic_bytes(target: &Path, bytes: &[u8]) -> Result<()> {
    atomic_write(target, |temp| {
        temp.write_all(bytes)?;
        Ok(())
    })
}
pub(super) fn atomic_copy(source: &Path, target: &Path) -> Result<()> {
    atomic_write(target, |temp| {
        std::io::copy(&mut File::open(source)?, temp)?;
        Ok(())
    })
}
fn atomic_write(
    target: &Path,
    write_contents: impl FnOnce(&mut tempfile::NamedTempFile) -> Result<()>,
) -> Result<()> {
    let parent = target.parent().context("target has no parent")?;
    fs::create_dir_all(parent)?;
    let mut temp = tempfile::NamedTempFile::new_in(parent)?;
    if let Ok(meta) = fs::metadata(target) {
        temp.as_file().set_permissions(meta.permissions())?;
    }
    write_contents(&mut temp)?;
    temp.as_file().sync_all()?;
    temp.persist(target).map_err(|e| e.error)?;
    sync_parent(target)
}
pub(super) fn remove_regular(path: &Path) -> Result<()> {
    if regular_exists(path)? {
        fs::remove_file(path)?;
        sync_parent(path)?;
    }
    Ok(())
}

#[cfg(test)]
pub(super) fn interrupted_fixture(paths: &Paths, plan: &Plan, stop: &str) -> Result<String> {
    let _lock = Lock::acquire(paths)?;
    let backups = paths.state.join("backups");
    fs::create_dir_all(&backups)?;
    let dir = tempfile::Builder::new()
        .prefix("txn-")
        .tempdir_in(&backups)?
        .keep();
    let id = dir.file_name().unwrap().to_string_lossy().into_owned();
    let mut old_exists = [false; 2];
    for (i, target) in paths.resources(&plan.id).iter().enumerate() {
        old_exists[i] = regular_exists(target)?;
        ensure!(
            !old_exists[i] || plan.existed,
            "unowned resource appeared after planning: {}",
            target.display()
        );
        if old_exists[i] {
            copy_synced(target, &dir.join(OLD[i]))?;
        }
        copy_bytes_synced(
            &dir.join(NEW[i]),
            if i == 0 { b"new video" } else { b"new thumb" },
        )?;
    }
    copy_bytes_synced(&dir.join("before.json"), &plan.before)?;
    copy_bytes_synced(&dir.join("after.json"), &plan.after)?;
    let mut journal = Journal {
        version: 1,
        operation: None,
        id: id.clone(),
        asset_id: plan.id.clone(),
        remove: plan.remove,
        existed: plan.existed,
        old_exists,
        phase: Phase::Prepared,
        ownership: None,
    };
    save_journal(&dir, &journal)?;
    atomic_bytes(&paths.state.join("latest"), id.as_bytes())?;
    let result = apply_forward(
        paths,
        &dir,
        &mut journal,
        plan.selected_store.as_deref(),
        |point| {
            if point == stop {
                bail!("simulated process interruption");
            }
            Ok(())
        },
    );
    if stop != "none" {
        ensure!(result.is_err(), "fixture checkpoint not reached");
    } else {
        result?;
    }
    Ok(id)
}

#[cfg(test)]
pub(super) fn failing_fixture(paths: &Paths, plan: &Plan, stop: &str) -> Result<String> {
    execute_checked(
        paths,
        plan,
        None,
        |dir| {
            for name in NEW {
                fs::write(dir.join(name), b"new resource")?;
            }
            Ok(())
        },
        |point| {
            if point == stop {
                bail!("injected commit failure");
            }
            Ok(())
        },
        true,
    )
}

#[cfg(test)]
pub(super) fn rename_checked_fixture<F>(paths: &Paths, plan: &Plan, checkpoint: F) -> Result<String>
where
    F: FnMut(&str) -> Result<()>,
{
    execute_checked(
        paths,
        plan,
        Some(Operation::Rename),
        |_| Ok(()),
        checkpoint,
        true,
    )
}

#[cfg(test)]
pub(super) fn reorder_checked_fixture<F>(
    paths: &Paths,
    plan: &Plan,
    checkpoint: F,
) -> Result<String>
where
    F: FnMut(&str) -> Result<()>,
{
    execute_checked(
        paths,
        plan,
        Some(Operation::Reorder),
        |_| Ok(()),
        checkpoint,
        true,
    )
}

#[cfg(test)]
pub(super) fn deletion_checked_fixture<F>(
    paths: &Paths,
    plan: &Plan,
    checkpoint: F,
) -> Result<String>
where
    F: FnMut(&str) -> Result<()>,
{
    ensure!(
        plan.remove && plan.existed,
        "fixture requires an existing deletion plan"
    );
    execute_checked(paths, plan, None, |_| Ok(()), checkpoint, true)
}

#[cfg(test)]
pub(super) fn interrupted_rename_fixture(paths: &Paths, plan: &Plan, stop: &str) -> Result<String> {
    interrupted_metadata_fixture(paths, plan, stop, Operation::Rename)
}

#[cfg(test)]
pub(super) fn interrupted_reorder_fixture(
    paths: &Paths,
    plan: &Plan,
    stop: &str,
) -> Result<String> {
    interrupted_metadata_fixture(paths, plan, stop, Operation::Reorder)
}

#[cfg(test)]
fn interrupted_metadata_fixture(
    paths: &Paths,
    plan: &Plan,
    stop: &str,
    operation: Operation,
) -> Result<String> {
    validate_transaction_snapshots(
        paths,
        Some(operation),
        &plan.id,
        plan.remove,
        plan.existed,
        &plan.before,
        &plan.after,
    )?;
    let _lock = Lock::acquire(paths)?;
    require_ready(paths)?;
    ensure!(
        fs::read(&paths.manifest)? == plan.before,
        "fixture catalog changed"
    );
    let backups = paths.state.join("backups");
    fs::create_dir_all(&backups)?;
    let dir = tempfile::Builder::new()
        .prefix("txn-")
        .tempdir_in(backups)?
        .keep();
    let id = dir.file_name().unwrap().to_string_lossy().into_owned();
    copy_bytes_synced(&dir.join("before.json"), &plan.before)?;
    copy_bytes_synced(&dir.join("after.json"), &plan.after)?;
    let mut journal = Journal {
        version: match operation {
            Operation::Rename => 2,
            Operation::Reorder => 3,
        },
        operation: Some(operation),
        id: id.clone(),
        asset_id: plan.id.clone(),
        remove: false,
        existed: true,
        old_exists: [false; 2],
        phase: Phase::Prepared,
        ownership: None,
    };
    save_journal(&dir, &journal)?;
    atomic_bytes(&paths.state.join("latest"), id.as_bytes())?;
    if stop != "prepared" {
        let result = apply_forward(paths, &dir, &mut journal, None, |point| {
            if point == stop {
                bail!("simulated rename interruption");
            }
            Ok(())
        });
        ensure!(result.is_err(), "rename checkpoint not reached");
    }
    Ok(id)
}

pub(super) fn backend_state(paths: &Paths) -> (&'static str, Option<String>) {
    match super::uninstall::maintenance_state(paths) {
        Ok(true) => return ("maintenance_required", None),
        Err(_) => return ("unavailable", None),
        Ok(false) => {}
    }
    match latest(paths) {
        Ok(None) => ("ready", None),
        Ok(Some(id)) => match read_journal(paths, &id) {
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

#[cfg(test)]
mod atomic_write_tests {
    use super::*;
    use std::os::unix::fs::{MetadataExt, PermissionsExt};

    #[test]
    fn atomic_bytes_preserves_existing_target_permissions() {
        let root = tempfile::tempdir().unwrap();
        let target = root.path().join("target");
        fs::write(&target, b"old contents").unwrap();
        fs::set_permissions(&target, fs::Permissions::from_mode(0o640)).unwrap();

        atomic_bytes(&target, b"new contents").unwrap();

        assert_eq!(fs::read(&target).unwrap(), b"new contents");
        assert_eq!(
            fs::metadata(&target).unwrap().permissions().mode() & 0o777,
            0o640
        );
        assert_eq!(fs::read_dir(root.path()).unwrap().count(), 1);
    }

    #[test]
    fn atomic_copy_preserves_target_permissions_instead_of_source_permissions() {
        let root = tempfile::tempdir().unwrap();
        let source = root.path().join("source");
        let target = root.path().join("target");
        fs::write(&source, b"new contents").unwrap();
        fs::write(&target, b"old contents").unwrap();
        fs::set_permissions(&source, fs::Permissions::from_mode(0o600)).unwrap();
        fs::set_permissions(&target, fs::Permissions::from_mode(0o640)).unwrap();

        atomic_copy(&source, &target).unwrap();

        assert_eq!(fs::read(&target).unwrap(), b"new contents");
        assert_eq!(
            fs::metadata(&target).unwrap().permissions().mode() & 0o777,
            0o640
        );
        assert_eq!(fs::read(&source).unwrap(), b"new contents");
        assert_eq!(
            fs::metadata(&source).unwrap().permissions().mode() & 0o777,
            0o600
        );
        assert_eq!(fs::read_dir(root.path()).unwrap().count(), 2);
    }

    #[test]
    fn atomic_copy_source_open_failure_keeps_target_and_removes_temporary_file() {
        let root = tempfile::tempdir().unwrap();
        let source = root.path().join("missing-source");
        let target = root.path().join("target");
        fs::write(&target, b"old contents").unwrap();

        let error = atomic_copy(&source, &target).unwrap_err();

        assert_eq!(
            error.downcast_ref::<std::io::Error>().unwrap().kind(),
            std::io::ErrorKind::NotFound
        );
        assert_eq!(fs::read(&target).unwrap(), b"old contents");
        assert_eq!(fs::read_dir(root.path()).unwrap().count(), 1);

        let nested = root.path().join("new-parent/target");
        assert!(atomic_copy(&source, &nested).is_err());
        assert!(nested.parent().unwrap().is_dir());
        assert_eq!(fs::read_dir(nested.parent().unwrap()).unwrap().count(), 0);
    }

    #[test]
    fn atomic_write_partial_failure_keeps_target_and_removes_temporary_file() {
        let root = tempfile::tempdir().unwrap();
        let target = root.path().join("target");
        fs::write(&target, b"old contents").unwrap();
        fs::set_permissions(&target, fs::Permissions::from_mode(0o640)).unwrap();
        let original = fs::metadata(&target).unwrap();
        let mut temporary_path = None;

        let error = atomic_write(&target, |temp| {
            temporary_path = Some(temp.path().to_path_buf());
            assert_eq!(
                temp.as_file().metadata()?.permissions().mode() & 0o777,
                0o640
            );
            temp.write_all(b"partial replacement")?;
            assert_eq!(fs::read(&target)?, b"old contents");
            Err(std::io::Error::other("injected partial write failure").into())
        })
        .unwrap_err();

        assert_eq!(error.to_string(), "injected partial write failure");
        assert_eq!(
            error.downcast_ref::<std::io::Error>().unwrap().kind(),
            std::io::ErrorKind::Other
        );
        assert_eq!(fs::read(&target).unwrap(), b"old contents");
        let current = fs::metadata(&target).unwrap();
        assert_eq!(current.ino(), original.ino());
        assert_eq!(current.permissions().mode() & 0o777, 0o640);
        assert!(!temporary_path.unwrap().exists());
        assert_eq!(fs::read_dir(root.path()).unwrap().count(), 1);
    }
}
