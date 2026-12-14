//! Confirmation tokens, catalog upgrades, resource maintenance, cleanup and uninstall.
use super::*;
use crate::macos_live_lockscreen::catalog_compatibility;
use crate::macos_live_lockscreen::durable;
use crate::macos_live_lockscreen::reload;

pub fn maintain_resources(
    ids: Vec<String>,
    dry_run: bool,
    plan_token: Option<&str>,
    json_mode: bool,
) -> Result<()> {
    let paths = install::current_paths()?;
    let (status, report) = if dry_run {
        (
            durable::MaintenanceStatus::Planned,
            durable::preview(&paths, &ids)?,
        )
    } else {
        durable::apply(
            &paths,
            &ids,
            plan_token.context("resource maintenance requires a preview token")?,
        )?
    };
    let repaired = report
        .items
        .iter()
        .filter(|item| matches!(item.action.as_str(), "protect" | "repair"))
        .take(report.completed_count)
        .any(|item| item.action == "repair");
    let reload_warning = if repaired {
        reload::playback("Resources were restored")
    } else {
        None
    };
    Reporter::new(json_mode).result(CommandResult::Resources {
        status,
        report,
        reload_warning,
    });
    Ok(())
}

pub fn upgrade_catalog(dry_run: bool, plan_token: Option<&str>, json_mode: bool) -> Result<()> {
    let paths = install::current_paths()?;
    Reporter::new(json_mode).result(upgrade_catalog_at(&paths, dry_run, plan_token, true)?);
    Ok(())
}

pub(in crate::macos_live_lockscreen) fn upgrade_catalog_at(
    paths: &Paths,
    dry_run: bool,
    plan_token: Option<&str>,
    refresh: bool,
) -> Result<CommandResult> {
    use catalog_compatibility::{self, UpgradeStatus};
    let (status, report, backup_id) = if dry_run {
        let plan = catalog_compatibility::prepare(paths)?;
        (
            if plan.report.changes_required {
                UpgradeStatus::Planned
            } else {
                UpgradeStatus::Unchanged
            },
            plan.report,
            None,
        )
    } else {
        catalog_compatibility::apply(paths, required_plan_token(plan_token)?)?
    };
    let reload_warning = if status == UpgradeStatus::Upgraded && refresh {
        reload::playback("Catalog compatibility was updated")
    } else {
        None
    };
    Ok(CommandResult::CatalogUpgrade {
        status,
        report,
        backup_id,
        reload_warning,
    })
}

pub(super) fn required_plan_token(token: Option<&str>) -> Result<&str> {
    token.filter(|value| !value.is_empty()).ok_or_else(|| {
        protocol::failure(
            ErrorCode::InvalidInput,
            "Run a read-only preview first and pass its --plan-token to confirm this operation",
        )
    })
}

pub fn cleanup_backups(dry_run: bool, token: Option<&str>, json_mode: bool) -> Result<()> {
    let paths = install::current_paths()?;
    let report = if dry_run {
        cleanup::preview(&paths)?
    } else {
        cleanup::apply(&paths, required_plan_token(token)?)?
    };
    let status = if dry_run {
        MaintenanceStatus::Planned
    } else if report.cleanup_pending || !report.blockers.is_empty() {
        MaintenanceStatus::Partial
    } else {
        MaintenanceStatus::Cleaned
    };
    let reporter = Reporter::new(json_mode);
    reporter.text(&format!(
        "Backup cleanup: {status:?}. Retained: {} bytes.",
        report.retained_bytes
    ));
    reporter.result(CommandResult::Cleanup { status, report });
    Ok(())
}

pub fn uninstall_wallpapers(
    dry_run: bool,
    recover: bool,
    token: Option<&str>,
    json_mode: bool,
) -> Result<()> {
    let paths = install::current_paths()?;
    let report = if recover {
        if !dry_run {
            required_plan_token(token)?;
        }
        uninstall::recover(&paths, dry_run, token)?
    } else if dry_run {
        uninstall::preview(&paths)?
    } else {
        uninstall::execute(&paths, required_plan_token(token)?)?
    };
    let status = if dry_run {
        MaintenanceStatus::Planned
    } else if report.cleanup_pending || !report.blockers.is_empty() {
        MaintenanceStatus::Partial
    } else if recover {
        MaintenanceStatus::Restored
    } else {
        MaintenanceStatus::Uninstalled
    };
    let reporter = Reporter::new(json_mode);
    let reload_warning = reload_catalog(!dry_run, &reporter);
    reporter.text(&format!("Wallpaper uninstall: {status:?}. App removal and final state cleanup are separate final steps."));
    reporter.result(CommandResult::Uninstall {
        status,
        report,
        reload_warning,
    });
    Ok(())
}

pub fn finalize_uninstall(dry_run: bool, token: Option<&str>, json_mode: bool) -> Result<()> {
    if !dry_run {
        required_plan_token(token)?;
    }
    let report = uninstall::finalize_state(&install::current_paths()?, dry_run, token)?;
    let status = if dry_run {
        MaintenanceStatus::Planned
    } else if report.cleanup_pending || !report.blockers.is_empty() {
        MaintenanceStatus::Partial
    } else {
        MaintenanceStatus::Finalized
    };
    let reporter = Reporter::new(json_mode);
    reporter.text(&format!("Uninstall state finalization: {status:?}."));
    reporter.result(CommandResult::FinalizeUninstall { status, report });
    Ok(())
}
