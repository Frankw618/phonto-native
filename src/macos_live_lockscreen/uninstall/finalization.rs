//! Postcommit maintenance, marker reconciliation and final state removal.
use super::*;
use crate::macos_live_lockscreen::durable;

pub(super) fn allowed_transaction_files(dir: &Path, journal: &Journal) -> BTreeSet<String> {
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

pub(super) fn resolved_marker(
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
        automation: journal.automation.clone(),
    })
}

pub(super) fn remove_known_transaction(paths: &Paths, dir: &Path, journal: &Journal) -> Result<()> {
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

pub(in crate::macos_live_lockscreen) fn finalize_state(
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
    remove_automation_snapshot(paths, &journal.automation)?;
    remove_known_transaction(paths, &dir, &journal)?;
    for name in [
        "backups",
        "setup-backups",
        "cleanup",
        durable::ROOT,
        durable::STAGING_ROOT,
    ] {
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

pub(super) fn absent_state_report(paths: &Paths) -> Result<MaintenanceReport> {
    let catalog = match crate::macos_live_lockscreen::catalog::read(&paths.manifest) {
        Ok(bytes) => {
            let value: Value = crate::macos_live_lockscreen::catalog::parse(&bytes)?;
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

pub(super) fn finalization_report(paths: &Paths) -> Result<MaintenanceReport> {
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
    for name in [
        "backups",
        "setup-backups",
        "cleanup",
        durable::ROOT,
        durable::STAGING_ROOT,
    ] {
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

pub(super) fn check_uninstalled_now(paths: &Paths, journal: &Journal) -> Result<()> {
    match crate::macos_live_lockscreen::catalog::read(&paths.manifest) {
        Ok(bytes) => {
            let catalog: Value = crate::macos_live_lockscreen::catalog::parse(&bytes)?;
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
