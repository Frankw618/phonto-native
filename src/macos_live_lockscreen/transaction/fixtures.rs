//! Transaction tests use the same staged writer and recovery checks as production.
use super::*;
use crate::macos_live_lockscreen::catalog;
use crate::macos_live_lockscreen::catalog_compatibility;

/// Historical-backup fixtures deliberately exercise the legacy recovery contract.
pub(in crate::macos_live_lockscreen) fn execute_retained_fixture<F>(
    paths: &Paths,
    plan: &Plan,
    stage: F,
) -> Result<String>
where
    F: FnOnce(&Path) -> Result<()>,
{
    execute_checked(paths, plan, None, stage, |_| Ok(()), false)
}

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

pub(in crate::macos_live_lockscreen) fn execute_rename_retained_fixture(
    paths: &Paths,
    plan: &Plan,
) -> Result<String> {
    metadata_retained_fixture(paths, plan, false)
}

pub(in crate::macos_live_lockscreen) fn execute_reorder_retained_fixture(
    paths: &Paths,
    plan: &Plan,
) -> Result<String> {
    metadata_retained_fixture(paths, plan, true)
}

pub(in crate::macos_live_lockscreen) fn resource_checked_fixture<F, G>(
    paths: &Paths,
    plan: &Plan,
    repair: bool,
    stage: F,
    checkpoint: G,
) -> Result<String>
where
    F: FnOnce(&Path) -> Result<()>,
    G: FnMut(&str) -> Result<()>,
{
    execute_checked(
        paths,
        plan,
        Some(if repair {
            Operation::Repair
        } else {
            Operation::Protect
        }),
        stage,
        checkpoint,
        true,
    )
}

pub(in crate::macos_live_lockscreen) fn catalog_upgrade_checked_fixture<F>(
    paths: &Paths,
    plan: &catalog_compatibility::UpgradePlan,
    checkpoint: F,
) -> Result<String>
where
    F: FnMut(&str) -> Result<()>,
{
    let _lock = Lock::acquire(paths)?;
    execute_locked(
        paths,
        &plan.catalog,
        Some(Operation::CatalogUpgrade),
        Some(plan.write_context()?),
        |_| Ok(()),
        checkpoint,
        false,
    )
}

pub(in crate::macos_live_lockscreen) fn interrupted_fixture(
    paths: &Paths,
    plan: &Plan,
    stop: &str,
) -> Result<String> {
    // Interrupt the real writer after journal publication. The fixture may not
    // assemble a weaker recovery journal than production.
    let mut reached = false;
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        execute_checked(
            paths,
            plan,
            None,
            |dir| {
                if !plan.remove {
                    copy_bytes_synced(&dir.join(NEW[0]), b"new video")?;
                    copy_bytes_synced(&dir.join(NEW[1]), b"new thumb")?;
                }
                Ok(())
            },
            |point| {
                if point == stop {
                    reached = true;
                    panic!("simulated process interruption");
                }
                Ok(())
            },
            false,
        )
    }));
    if stop == "none" {
        return result.unwrap();
    }
    ensure!(reached && result.is_err(), "fixture checkpoint not reached");
    latest(paths)?.context("missing interrupted transaction")
}

pub(in crate::macos_live_lockscreen) fn import_checked_fixture(
    paths: &Paths,
    plan: &Plan,
    stage: impl FnOnce(&Path) -> Result<()>,
    checkpoint: impl FnMut(&str) -> Result<()>,
) -> Result<String> {
    execute_checked(paths, plan, None, stage, checkpoint, true)
}

pub(in crate::macos_live_lockscreen) fn failing_fixture(
    paths: &Paths,
    plan: &Plan,
    stop: &str,
) -> Result<String> {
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

pub(in crate::macos_live_lockscreen) fn rename_checked_fixture<F>(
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
        Some(Operation::Rename),
        |_| Ok(()),
        checkpoint,
        true,
    )
}

pub(in crate::macos_live_lockscreen) fn reorder_checked_fixture<F>(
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

pub(in crate::macos_live_lockscreen) fn deletion_checked_fixture<F>(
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

pub(in crate::macos_live_lockscreen) fn interrupted_rename_fixture(
    paths: &Paths,
    plan: &Plan,
    stop: &str,
) -> Result<String> {
    interrupted_metadata_fixture(paths, plan, stop, Operation::Rename)
}

pub(in crate::macos_live_lockscreen) fn interrupted_reorder_fixture(
    paths: &Paths,
    plan: &Plan,
    stop: &str,
) -> Result<String> {
    interrupted_metadata_fixture(paths, plan, stop, Operation::Reorder)
}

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
        None,
    )?;
    let _lock = Lock::acquire(paths)?;
    require_ready(paths)?;
    ensure!(
        catalog::read(&paths.manifest)? == plan.before,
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
            Operation::Activate => bail!("use the activation fixture"),
            Operation::Repair | Operation::Protect | Operation::CatalogUpgrade => {
                bail!("use the resource maintenance fixture")
            }
        },
        operation: Some(operation),
        id: id.clone(),
        asset_id: plan.id.clone(),
        remove: false,
        existed: true,
        old_exists: [false; 2],
        phase: Phase::Prepared,
        ownership: None,
        activation: None,
        durable_snapshot: None,
        repair_identity: None,
        catalog_upgrade: None,
    };
    save_journal(&dir, &journal)?;
    atomic_bytes(&paths.state.join("latest"), id.as_bytes())?;
    if stop != "prepared" {
        let result = apply_forward(paths, &dir, &mut journal, plan, |point| {
            if point == stop {
                bail!("simulated rename interruption");
            }
            Ok(())
        });
        ensure!(result.is_err(), "rename checkpoint not reached");
    }
    Ok(id)
}
