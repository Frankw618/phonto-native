//! Selection-only commit and recovery checks under the shared writer lease.
use super::*;
use crate::macos_live_lockscreen::activation;
use crate::macos_live_lockscreen::catalog;
use crate::macos_live_lockscreen::cleanup;
use crate::macos_live_lockscreen::protocol;

pub(in crate::macos_live_lockscreen) fn execute_activation(
    paths: &Paths,
    plan: &activation::Plan,
) -> Result<String> {
    execute_activation_checked(paths, plan, |_| Ok(()), true, true)
}

fn execute_activation_checked<F>(
    paths: &Paths,
    plan: &activation::Plan,
    mut checkpoint: F,
    finalize: bool,
    recover_on_error: bool,
) -> Result<String>
where
    F: FnMut(&str) -> Result<()>,
{
    activation::validate_evidence(paths, &plan.id, &plan.before, &plan.after, &plan.evidence)?;
    let _lock = Lock::acquire(paths)?;
    require_ready(paths)?;
    activation::check_live_target(paths, &plan.id, &plan.evidence)?;
    ensure!(
        catalog::selection_bytes(&paths.selection)? == plan.before,
        "selection changed since activation planning"
    );
    let backups = paths.state.join("backups");
    paths.safe_path(&backups)?;
    private_directories(&backups)?;
    expire_undo(paths)?;
    let temp = private_scratch(&backups, "txn-")?;
    let id = temp
        .path()
        .file_name()
        .unwrap()
        .to_string_lossy()
        .into_owned();
    copy_bytes_synced(&temp.path().join("before.json"), &plan.before)?;
    copy_bytes_synced(&temp.path().join("after.json"), &plan.after)?;
    let mut journal = Journal {
        version: 5,
        operation: Some(Operation::Activate),
        id: id.clone(),
        asset_id: plan.id.clone(),
        remove: false,
        existed: true,
        old_exists: [false; 2],
        phase: Phase::Prepared,
        ownership: None,
        activation: Some(plan.evidence.clone()),
        durable_snapshot: None,
        repair_identity: None,
        catalog_upgrade: None,
    };
    save_journal(temp.path(), &journal)?;
    sync_parent(temp.path())?;
    let dir = temp.keep();
    atomic_bytes(&paths.state.join("latest"), id.as_bytes())?;
    let result = (|| -> Result<()> {
        checkpoint("prepared")?;
        check_restore(paths, &dir, &journal)?;
        activation::check_live_target(paths, &plan.id, &plan.evidence)?;
        journal.phase = Phase::Applying;
        save_journal(&dir, &journal)?;
        checkpoint("before_selection")?;
        check_restore(paths, &dir, &journal)?;
        activation::check_live_target(paths, &plan.id, &plan.evidence)?;
        replace_checked(&paths.selection, &plan.after, || {
            paths.check()?;
            ensure!(
                catalog::selection_bytes(&paths.selection)? == plan.before,
                "selection changed before replacement"
            );
            Ok(())
        })?;
        checkpoint("after_selection")?;
        activation::check_live_target(paths, &plan.id, &plan.evidence)?;
        ensure!(
            catalog::selection_bytes(&paths.selection)? == plan.after,
            "selection changed before activation commit"
        );
        journal.phase = Phase::Committed;
        save_journal(&dir, &journal)?;
        Ok(())
    })();
    if let Err(error) = result {
        if recover_on_error {
            match restore_inner(paths, &dir, &mut journal, true) {
                Ok(()) => {
                    if finalize {
                        cleanup::finish_transaction(paths, &id);
                    }
                }
                Err(recovery) => {
                    return Err(protocol::failure(
                        protocol::ErrorCode::RecoveryRequired,
                        format!(
                            "activation {id} requires recovery; preserved later changes. {error:#}; recovery: {recovery:#}"
                        ),
                    ));
                }
            }
        }
        return Err(error).with_context(|| format!("activation transaction {id} did not commit"));
    }
    if finalize {
        cleanup::finish_transaction(paths, &id);
    }
    Ok(id)
}

pub(super) fn check_activation_restore(
    paths: &Paths,
    _dir: &Path,
    journal: &Journal,
    before: &[u8],
    after: &[u8],
) -> Result<()> {
    let evidence = journal
        .activation
        .as_ref()
        .context("activation evidence missing")?;
    activation::validate_evidence(paths, &journal.asset_id, before, after, evidence)?;
    activation::check_recovery_target(paths, &journal.asset_id, evidence)?;
    let current = catalog::selection_bytes(&paths.selection)?;
    let allowed = match journal.phase {
        Phase::Prepared => current == before,
        Phase::Committed => current == after,
        Phase::Applying | Phase::RollingBack => current == before || current == after,
        _ => false,
    };
    ensure!(
        allowed,
        "selection changed outside this transaction; refusing to restore an old store"
    );
    Ok(())
}

#[cfg(test)]
pub(in crate::macos_live_lockscreen) fn activation_fixture<F>(
    paths: &Paths,
    plan: &activation::Plan,
    checkpoint: F,
    recover_on_error: bool,
) -> Result<String>
where
    F: FnMut(&str) -> Result<()>,
{
    execute_activation_checked(paths, plan, checkpoint, false, recover_on_error)
}
