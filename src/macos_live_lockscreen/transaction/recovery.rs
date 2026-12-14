//! Validate the authorized live state at each rollback step.
use super::*;
use crate::macos_live_lockscreen::catalog;
use crate::macos_live_lockscreen::cleanup;
use crate::macos_live_lockscreen::ownership;
use crate::macos_live_lockscreen::protocol;
use crate::macos_live_lockscreen::uninstall;

#[derive(Clone, Copy)]
pub(super) enum State {
    Before,
    After,
    Either,
}
pub(super) fn check_resource_state(
    paths: &Paths,
    dir: &Path,
    journal: &Journal,
    state: State,
) -> Result<()> {
    if journal.version == 11 {
        return check_media_state(paths, dir, journal, state);
    }
    if journal.version == 1
        && matches!(state, State::After)
        && let Some(receipt) = &journal.ownership
    {
        ensure!(
            receipt.same_identity(&ownership::current(paths, &journal.asset_id)?),
            "legacy terminal identity changed after publication"
        );
    }
    if let Some(identity) = &journal.repair_identity {
        let actual = ownership::current(paths, &journal.asset_id)?;
        for (index, current) in actual.files.iter().enumerate() {
            if let Some(current) = current {
                let recorded = [
                    &identity.before.files[index],
                    &identity.published.files[index],
                ]
                .into_iter()
                .flatten()
                .any(|expected| expected.same_file(current));
                let pending_publication = if !recorded
                    && identity.before.files[index].is_none()
                    && identity.published.files[index].is_none()
                    && let Some(claim) = &identity.publication[index]
                {
                    !regular_exists(&dir.join(PUBLICATION[index]))?
                        && claim.matches(&paths.resources(&journal.asset_id)[index], true)?
                        && files_equal(
                            &paths.resources(&journal.asset_id)[index],
                            &dir.join(NEW[index]),
                        )?
                } else {
                    false
                };
                ensure!(
                    recorded || pending_publication,
                    "resource identity changed outside the repair; refusing recovery over another file"
                );
            }
        }
    }
    for (i, target) in paths.resources(&journal.asset_id).iter().enumerate() {
        paths.safe_path(target)?;
        if journal.untouched(i) {
            let before = &journal
                .repair_identity
                .as_ref()
                .context("repair identity missing")?
                .before
                .files[i];
            ensure!(
                ownership::same_stamp(before, &ownership::stamp(target)?),
                "untouched resource changed during restoration"
            );
            continue;
        }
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
            return Err(protocol::failure(
                protocol::ErrorCode::CatalogChanged,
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

/// Returns true only if the player may need a reload.
pub(in crate::macos_live_lockscreen) fn restore(
    paths: &Paths,
    id: &str,
    dry_run: bool,
) -> Result<bool> {
    paths.check()?;
    uninstall::require_ready(paths)?;
    let _lock = if dry_run {
        None
    } else {
        Some(Lock::acquire(paths)?)
    };
    ensure!(
        recovery_candidate(paths)?.as_deref() == Some(id),
        "only the latest transaction can be restored"
    );
    if !is_latest(paths, id)? {
        let (dir, mut journal) = read_journal(paths, id)?;
        ensure!(
            journal.phase == Phase::Prepared,
            "unpublished transaction is not prepared"
        );
        validated_resources(paths, id)?;
        check_restore_contents(paths, &dir, &journal)?;
        if !dry_run {
            ensure!(
                !is_latest(paths, id)? && read_journal(paths, id)?.1.phase == Phase::Prepared,
                "transaction published during recovery"
            );
            journal.phase = Phase::Aborted;
            save_journal(&dir, &journal)?;
            cleanup::finish_transaction(paths, id);
        }
        return Ok(false);
    }
    let (dir, mut journal) = load_restore(paths, id)?;
    if dry_run {
        check_restore(paths, &dir, &journal)?;
        return Ok(false);
    }
    restore_inner(paths, &dir, &mut journal, false)?;
    cleanup::finish_transaction(paths, id);
    Ok(true)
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
pub(super) fn check_restore(paths: &Paths, dir: &Path, journal: &Journal) -> Result<()> {
    ensure!(
        latest(paths)?.as_deref() == Some(&journal.id),
        "only the latest transaction can be restored"
    );
    check_restore_contents(paths, dir, journal)
}
fn check_restore_contents(paths: &Paths, dir: &Path, journal: &Journal) -> Result<()> {
    let before = fs::read(dir.join("before.json"))?;
    let after = fs::read(dir.join("after.json"))?;
    if journal.operation == Some(Operation::Activate) {
        return check_activation_restore(paths, dir, journal, &before, &after);
    }
    validate_catalog(&catalog::parse(&before)?)?;
    validate_catalog(&catalog::parse(&after)?)?;
    validate_transaction_snapshots(
        paths,
        journal.operation,
        &journal.asset_id,
        journal.remove,
        journal.existed,
        &before,
        &after,
        journal.catalog_upgrade_context()?,
    )?;
    if !journal.is_metadata_only() {
        for i in 0..2 {
            journal.validate_saved_media(dir, i)?;
        }
    }
    let current = catalog::read(&paths.manifest)?;
    let state = match journal.phase {
        Phase::Committed => {
            if !(current == after) {
                return Err(protocol::failure(
                    protocol::ErrorCode::CatalogChanged,
                    "manifest changed after this transaction; refusing to restore an old catalog",
                ));
            }
            State::After
        }
        Phase::Prepared => {
            if !(current == before) {
                return Err(protocol::failure(
                    protocol::ErrorCode::CatalogChanged,
                    "manifest changed since transaction preparation",
                ));
            }
            State::Before
        }
        Phase::Applying | Phase::RollingBack => {
            if !(current == before || current == after) {
                return Err(protocol::failure(
                    protocol::ErrorCode::CatalogChanged,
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
pub(super) fn restore_inner(
    paths: &Paths,
    dir: &Path,
    journal: &mut Journal,
    automatic: bool,
) -> Result<()> {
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
    if journal.operation == Some(Operation::Activate) {
        journal.phase = Phase::RollingBack;
        save_journal(dir, journal)?;
        checkpoint("before_selection")?;
        check_restore(paths, dir, journal)?;
        let original = catalog::selection_bytes(&dir.join("before.json"))?;
        replace_checked(&paths.selection, &original, || {
            ensure!(
                catalog::selection_bytes(&dir.join("before.json"))? == original,
                "selection backup changed"
            );
            check_restore(paths, dir, journal)
        })?;
        journal.phase = if automatic {
            Phase::RolledBack
        } else {
            Phase::Restored
        };
        save_journal(dir, journal)?;
        return Ok(());
    }
    journal.phase = Phase::RollingBack;
    journal.ownership = None;
    save_journal(dir, journal)?;
    let mut written_ownership = ownership::Receipt {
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
        if journal.version == 11 || (journal.version == 12 && !journal.untouched(i)) {
            undo_publication(dir, journal, i, target)?;
        } else if journal.operation == Some(Operation::Repair) && journal.old_exists[i] {
            // The repair never changed this resource, so rollback must not
            // replace its inode or timestamps either.
        } else if journal.old_exists[i] {
            atomic_copy(&dir.join(OLD[i]), target)?;
        } else {
            remove_regular(target)?;
        }
        written_ownership.files[i] = ownership::stamp(target)?;
    }
    checkpoint("before_manifest")?;
    check_restore(paths, dir, journal)?;
    if journal.operation != Some(Operation::Repair) {
        let before = catalog::read(&dir.join("before.json"))?;
        let after = catalog::read(&dir.join("after.json"))?;
        replace_checked(&paths.manifest, &before, || {
            paths.check()?;
            ensure!(
                catalog::read(&dir.join("before.json"))? == before
                    && catalog::read(&dir.join("after.json"))? == after,
                "catalog recovery evidence changed"
            );
            let now = catalog::read(&paths.manifest)?;
            ensure!(
                now == before || now == after,
                "catalog changed before recovery replacement"
            );
            Ok(())
        })?;
    }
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
pub(in crate::macos_live_lockscreen) fn restore_checked_fixture<F>(
    paths: &Paths,
    id: &str,
    checkpoint: F,
) -> Result<()>
where
    F: FnMut(&str) -> Result<()>,
{
    let _lock = Lock::acquire(paths)?;
    let (dir, mut journal) = load_restore(paths, id)?;
    restore_checked(paths, &dir, &mut journal, false, checkpoint)
}
