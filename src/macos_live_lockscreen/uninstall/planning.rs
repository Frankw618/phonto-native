//! Read-only bulk removal plan, space admission and retained-state validation.
use super::*;
use crate::macos_live_lockscreen::catalog;

pub(super) fn current_plan(paths: &Paths, available: Option<u64>) -> Result<Plan> {
    paths.check()?;
    let mut report = cleanup::preview_backups(paths)?;
    let cleanup_token = report.plan_token.clone();
    // Complete uninstall separately inventories every durable generation. Do
    // not count a stand-alone orphan cleanup candidate a second time.
    let delegated = report
        .items
        .iter()
        .filter(|item| item.kind == "durable_generation" && item.disposition == "remove")
        .try_fold(0_u64, |sum, item| add_bytes(sum, item.bytes))?;
    report.reclaimable_bytes = report
        .reclaimable_bytes
        .checked_sub(delegated)
        .context("invalid durable cleanup accounting")?;
    report.backup_bytes = report
        .backup_bytes
        .checked_sub(delegated)
        .context("invalid durable backup accounting")?;
    report
        .items
        .retain(|item| !(item.kind == "durable_generation" && item.disposition == "remove"));
    let before = match catalog::read(&paths.manifest) {
        Ok(bytes) => Some(bytes),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => None,
        Err(error) => return Err(error.into()),
    };
    let mut catalog: Value = match &before {
        Some(bytes) => catalog::parse(bytes).context("invalid Apple wallpaper catalog")?,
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
    let deployed_bytes = report.managed_bytes;
    let durable = match crate::macos_live_lockscreen::durable::inventory(paths) {
        Ok(value) => value,
        Err(error) => {
            report
                .blockers
                .push(format!("Durable media requires inspection: {error:#}"));
            BTreeMap::new()
        }
    };
    for (id, snapshot) in &durable {
        let bytes = snapshot.bytes()?;
        report.managed_bytes = add_bytes(report.managed_bytes, bytes)?;
        report.items.push(MaintenanceItem {
            id: id.clone(),
            kind: "durable_media".into(),
            bytes,
            disposition: "remove".into(),
            reason: None,
        });
    }
    report.reclaimable_bytes = add_bytes(report.reclaimable_bytes, report.managed_bytes)?;
    let snapshots = before.as_ref().map_or(0, |v| v.len() as u64)
        + after.as_ref().map_or(0, |v| v.len() as u64);
    let required = add_bytes(add_bytes(deployed_bytes, snapshots)?, SPACE_MARGIN)?;
    let capacity = available
        .map(Ok)
        .unwrap_or_else(|| available_bytes(&paths.state))?;
    if capacity < required {
        report.blockers.push(format!("Insufficient temporary backup space: need at least {required} bytes; {capacity} bytes are available. No wallpaper data has been changed."));
    }
    inspect_state_layout(paths, None, &mut report)?;
    let automation = match automation_snapshot(paths) {
        Ok(value) => value,
        Err(error) => {
            report.blockers.push(format!(
                "Automatic switching must be stopped before uninstall: {error:#}"
            ));
            AutomationSnapshot::default()
        }
    };
    report.plan_token = token(&serde_json::json!({
        "action":"uninstall", "before":before, "selection":selection, "resources":resources,
        "files":fingerprints, "cleanup":cleanup_token, "ownership": receipts,
        "ownership_file":snapshot_file(&paths.state.join(ownership::FILE))?,
        "automation":automation, "durable":durable,
    }))?;
    Ok(Plan {
        before,
        after,
        selection,
        resources,
        report,
        fingerprints,
        automation,
        durable,
    })
}

pub(super) fn inspect_state_layout(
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
                | "automation"
                | crate::macos_live_lockscreen::durable::ROOT
                | crate::macos_live_lockscreen::durable::STAGING_ROOT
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
