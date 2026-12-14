//! Reviewed catalog and ownership changes. The transaction engine owns every write.
use super::*;

pub fn rename(id: String, name: String, dry_run: bool, json_mode: bool) -> Result<()> {
    rename_at(
        &install::current_paths()?,
        &id,
        &name,
        dry_run,
        &Reporter::new(json_mode),
        true,
    )
}

pub(in crate::macos_live_lockscreen) fn rename_at(
    paths: &Paths,
    id: &str,
    name: &str,
    dry_run: bool,
    reporter: &Reporter,
    refresh: bool,
) -> Result<()> {
    let plan = install::make_rename_plan(paths, id, name)
        .map_err(|e| protocol::tag(e, ErrorCode::UnsafeEntry))?;
    transaction::preview_ready(paths)?;
    if plan.before == plan.after {
        reporter.text("This wallpaper already has that name; nothing changed.");
        reporter.result(CommandResult::Rename {
            reload_warning: None,
            status: RenameStatus::Unchanged,
            asset_id: id.to_owned(),
            backup_id: None,
            cleanup: None,
        });
        return Ok(());
    }
    if dry_run {
        reporter.text("Name-only change is ready. Dry run; no files or processes changed.");
        reporter.result(CommandResult::Rename {
            reload_warning: None,
            status: RenameStatus::Planned,
            asset_id: id.to_owned(),
            backup_id: None,
            cleanup: None,
        });
        return Ok(());
    }
    reporter.progress(ProgressStage::Committing, None);
    let backup = transaction::execute_rename(paths, &plan)?;
    let reload_warning = reload_catalog(refresh, reporter);
    reporter.text(&format!("Renamed {id}. Transaction: {backup}"));
    reporter.result(CommandResult::Rename {
        reload_warning,
        status: RenameStatus::Renamed,
        asset_id: id.to_owned(),
        backup_id: None,
        cleanup: Some(cleanup::outcome(paths, &backup)),
    });
    Ok(())
}

pub fn reorder(ids: Vec<String>, dry_run: bool, json_mode: bool) -> Result<()> {
    reorder_at(
        &install::current_paths()?,
        &ids,
        dry_run,
        &Reporter::new(json_mode),
        true,
    )
}

pub(in crate::macos_live_lockscreen) fn reorder_at(
    paths: &Paths,
    ids: &[String],
    dry_run: bool,
    reporter: &Reporter,
    refresh: bool,
) -> Result<()> {
    let plan = install::make_reorder_plan(paths, ids)?;
    transaction::preview_ready(paths)?;
    if plan.before == plan.after {
        reporter.text("Wallpaper order is unchanged; no files changed.");
        reporter.result(CommandResult::Reorder {
            reload_warning: None,
            status: ReorderStatus::Unchanged,
            backup_id: None,
            cleanup: None,
        });
        return Ok(());
    }
    if dry_run {
        reporter.text("Wallpaper order is ready. Dry run; no files or processes changed.");
        reporter.result(CommandResult::Reorder {
            reload_warning: None,
            status: ReorderStatus::Planned,
            backup_id: None,
            cleanup: None,
        });
        return Ok(());
    }
    reporter.progress(ProgressStage::Committing, None);
    let backup = transaction::execute_reorder(paths, &plan)?;
    let reload_warning = reload_catalog(refresh, reporter);
    reporter.text(&format!(
        "Reordered Phonto wallpapers. Transaction: {backup}"
    ));
    reporter.result(CommandResult::Reorder {
        reload_warning,
        status: ReorderStatus::Reordered,
        backup_id: None,
        cleanup: Some(cleanup::outcome(paths, &backup)),
    });
    Ok(())
}

pub fn remove(id: String, dry_run: bool, keep_undo: bool, json_mode: bool) -> Result<()> {
    remove_reviewed(
        &install::current_paths()?,
        &id,
        dry_run,
        &Reporter::new(json_mode),
        true,
        keep_undo,
    )
}
pub(in crate::macos_live_lockscreen) fn remove_at(
    paths: &Paths,
    id: &str,
    dry_run: bool,
    reporter: &Reporter,
    refresh: bool,
) -> Result<()> {
    remove_reviewed(paths, id, dry_run, reporter, refresh, false)
}

fn remove_reviewed(
    paths: &Paths,
    id: &str,
    dry_run: bool,
    reporter: &Reporter,
    refresh: bool,
    keep_undo: bool,
) -> Result<()> {
    let plan = install::make_catalog_plan(paths, id, None, true)
        .map_err(|e| protocol::tag(e, ErrorCode::UnsafeEntry))?;
    transaction::preview_ready(paths)?;
    if dry_run {
        reporter.text("Deletion is permitted in the current state. Dry run only.");
        reporter.result(CommandResult::Remove {
            reload_warning: None,
            status: RemoveStatus::Planned,
            asset_id: id.to_owned(),
            backup_id: None,
            cleanup: None,
        });
        return Ok(());
    }
    reporter.progress(ProgressStage::Committing, None);
    let backup = if keep_undo {
        transaction::remove_with_undo(paths, &plan)?
    } else {
        transaction::execute(paths, &plan, |_| Ok(()))?
    };
    let reload_warning = reload_catalog(refresh, reporter);
    reporter.text(&format!("Removed {id}. Transaction: {backup}"));
    reporter.result(CommandResult::Remove {
        reload_warning,
        status: RemoveStatus::Removed,
        asset_id: id.to_owned(),
        cleanup: (!keep_undo).then(|| cleanup::outcome(paths, &backup)),
        backup_id: keep_undo.then_some(backup),
    });
    Ok(())
}
pub fn restore(id: String, dry_run: bool, json_mode: bool) -> Result<()> {
    let reporter = Reporter::new(json_mode);
    let paths = install::current_paths()?;
    let reload_warning = reload_catalog(transaction::restore(&paths, &id, dry_run)?, &reporter);
    reporter.text(if dry_run {
        "Backup can be restored; dry run only."
    } else {
        "Backup restored."
    });
    reporter.result(CommandResult::Restore {
        reload_warning,
        status: if dry_run {
            RestoreStatus::Planned
        } else {
            RestoreStatus::Restored
        },
        backup_id: if dry_run { Some(id.clone()) } else { None },
        restored_id: Some(id.clone()),
        cleanup: if dry_run {
            None
        } else {
            Some(cleanup::outcome(&paths, &id))
        },
    });
    Ok(())
}

pub fn adopt_ownership(
    id: String,
    dry_run: bool,
    token: Option<&str>,
    json_mode: bool,
) -> Result<()> {
    let reporter = Reporter::new(json_mode);
    let result = adopt_ownership_result_at(&install::current_paths()?, &id, dry_run, token)?;
    if let CommandResult::Adopt { status, .. } = &result {
        reporter.text(match status {
            AdoptStatus::Planned => {
                "The current managed files can be confirmed as Phonto's. Dry run only; nothing changed."
            }
            AdoptStatus::Adopted => "Ownership of the current managed files was confirmed.",
        });
    }
    reporter.result(result);
    Ok(())
}

#[cfg(test)]
pub(in crate::macos_live_lockscreen) fn adopt_at(
    paths: &Paths,
    id: &str,
    dry_run: bool,
    token: Option<&str>,
) -> Result<Value> {
    Ok(serde_json::to_value(adopt_ownership_result_at(
        paths, id, dry_run, token,
    )?)?)
}

/// Adoption never reads media or originals: it re-records the identities of
/// files the catalog still exclusively attributes to Phonto, and only with the
/// token of a preview that saw the same catalog entry, receipt, and files.
fn adopt_ownership_result_at(
    paths: &Paths,
    id: &str,
    dry_run: bool,
    token: Option<&str>,
) -> Result<CommandResult> {
    if dry_run {
        return Ok(ownership::adoption_plan(paths, id)?.result(AdoptStatus::Planned));
    }
    let expected = required_plan_token(token)?;
    let _lock = transaction::Lock::acquire(paths)?;
    let plan = ownership::adoption_plan(paths, id)?;
    if plan.token != expected {
        return Err(protocol::failure(
            ErrorCode::CatalogChanged,
            "Ownership preview changed. Review a fresh preview before confirming.",
        ));
    }
    ownership::record_proven(paths, id, plan.current.clone(), true)?;
    Ok(plan.result(AdoptStatus::Adopted))
}
