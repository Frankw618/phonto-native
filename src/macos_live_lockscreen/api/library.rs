//! Read-only library presentation and activation evidence.
use super::*;
use crate::macos_live_lockscreen::activation;
use crate::macos_live_lockscreen::catalog_compatibility;
use crate::macos_live_lockscreen::durable;
use crate::macos_live_lockscreen::processing;
use crate::macos_live_lockscreen::reload;

pub fn list(json_mode: bool) -> Result<()> {
    let reporter = Reporter::new(json_mode);
    let result = list_result_at(&install::current_paths()?)?;
    if let CommandResult::List { items, .. } = &result {
        for item in items {
            reporter.text(&format!("{}  {}", item.id, item.name));
        }
    }
    reporter.result(result);
    Ok(())
}

#[cfg(test)]
pub(in crate::macos_live_lockscreen) fn list_at(paths: &Paths) -> Result<Value> {
    Ok(serde_json::to_value(list_result_at(paths)?)?)
}
fn list_result_at(paths: &Paths) -> Result<CommandResult> {
    paths
        .check()
        .map_err(|e| protocol::tag(e, ErrorCode::UnsafeEntry))?;
    let lease = transaction::Lock::reader(paths)?;
    let bytes = crate::macos_live_lockscreen::catalog::read(&paths.manifest)?;
    let strict = crate::macos_live_lockscreen::catalog::parse(&bytes);
    let writable = strict.is_ok();
    let compatibility = catalog_compatibility::inspect_local(
        paths,
        strict.as_ref().map_err(|e| anyhow::anyhow!("{e:#}")),
    );
    // Keep the list readable for diagnosis only. No path or action from
    // ambiguous JSON may authorize an operation.
    let catalog = match strict {
        Ok(catalog) => catalog,
        Err(_) => serde_json::from_slice(&bytes)
            .map_err(|e| protocol::tag(e.into(), ErrorCode::ValidationFailed))?,
    };
    install::validate_catalog(&catalog)
        .map_err(|e| protocol::tag(e, ErrorCode::ValidationFailed))?;
    let selection = selection::load(&paths.selection);
    let (state, backup_id) = if writable {
        transaction::backend_state(paths)
    } else {
        ("unavailable", None)
    };
    // An unreadable ledger blocks every deletion, so report it the same way.
    let receipts = ownership::read(paths).ok();
    let resource_checks = install::LibraryResourceChecks::new(&catalog, paths);
    let mut items = Vec::new();
    for asset in catalog["assets"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|a| install::own(a))
    {
        let id = asset["id"].as_str().unwrap_or_default();
        let resources = paths.resources(id);
        let safe = writable
            && uuid::Uuid::parse_str(id)
                .is_ok_and(|u| u.hyphenated().to_string().to_uppercase() == id)
            && install::ensure_owned(asset, id, paths).is_ok()
            && resources.iter().all(|p| paths.safe_path(p).is_ok());
        // Inspect only the expected managed files after the ownership/path
        // gate, using one metadata snapshot for both size and resource state.
        let (storage, regular) = if safe {
            managed_storage(&resources)
                .map_or((None, false), |(storage, regular)| (Some(storage), regular))
        } else {
            (None, false)
        };
        let safe = safe && storage.is_some();
        let ownership_changed = safe
            && match &receipts {
                Some(receipts) => receipts.get(id).is_some_and(|saved| {
                    !ownership::current(paths, id)
                        .is_ok_and(|actual| !ownership::identity_changed(saved, &actual))
                }),
                None => true,
            };
        let resource_state = if !safe {
            ResourceState::Unsafe
        } else if regular {
            ResourceState::Ready
        } else {
            ResourceState::Missing
        };
        let selected = match &selection {
            Ok(s) if s.selected(id) => SelectionState::Selected,
            Ok(_) => SelectionState::NotSelected,
            Err(_) => SelectionState::Unknown,
        };
        let selection_contexts = selection
            .as_ref()
            .map(|s| s.contexts(id))
            .unwrap_or_default();
        let reason = if !safe || ownership_changed {
            Some(ErrorCode::UnsafeEntry)
        } else if matches!(selected, SelectionState::Selected) {
            Some(ErrorCode::InUse)
        } else if matches!(selected, SelectionState::Unknown) {
            Some(ErrorCode::SelectionUnknown)
        } else if state == "maintenance_required" {
            Some(ErrorCode::MaintenanceRequired)
        } else if state != "ready" {
            Some(ErrorCode::RecoveryRequired)
        } else {
            None
        };
        // Renaming keeps the same asset and media. Selection/source-file
        // availability therefore must not inherit the deletion restrictions.
        let rename_reason = if !safe || install::ensure_exclusive_owned(asset, id, paths).is_err() {
            Some(ErrorCode::UnsafeEntry)
        } else if state == "maintenance_required" {
            Some(ErrorCode::MaintenanceRequired)
        } else if state == "recovery_required" {
            Some(ErrorCode::RecoveryRequired)
        } else if state != "ready" {
            Some(ErrorCode::BackendUnavailable)
        } else {
            None
        };
        let name = asset["accessibilityLabel"]
            .as_str()
            .or_else(|| asset["localizedNameKey"].as_str())
            .unwrap_or(id);
        let (protection_state, can_repair, durable_bytes) =
            durable::list_info(paths, &resource_checks, asset, safe, ownership_changed);
        let reason = if protection_state == "unsafe" {
            Some(ErrorCode::UnsafeEntry)
        } else {
            reason
        };
        let durable_bytes = (protection_state != "unsafe").then_some(durable_bytes);
        items.push(WallpaperSummary {
            id: id.to_owned(),
            name: name.to_owned(),
            preferred_order: asset["preferredOrder"].as_i64(),
            processing: processing::ProcessingMetadata::from_asset(asset),
            storage,
            thumbnail_path: safe.then(|| resources[1].to_string_lossy().into_owned()),
            video_path: safe.then(|| resources[0].to_string_lossy().into_owned()),
            resource_state,
            selection: selected,
            selection_contexts,
            can_delete: reason.is_none(),
            delete_block_reason: reason,
            can_rename: rename_reason.is_none(),
            rename_block_reason: rename_reason,
            ownership_changed,
            protection_state: Some(protection_state),
            can_repair,
            durable_bytes,
        });
    }
    // System Settings shows a category sorted by preferredOrder, breaking
    // ties by asset ID; present the same order so the app matches the panel
    // even before the first saved reorder normalizes the values.
    items.sort_by(|a, b| {
        (a.preferred_order.unwrap_or(0), &a.id).cmp(&(b.preferred_order.unwrap_or(0), &b.id))
    });
    let backend_state = match state {
        "ready" => BackendState::Ready,
        "recovery_required" => BackendState::RecoveryRequired,
        "maintenance_required" => BackendState::MaintenanceRequired,
        _ => BackendState::Unavailable,
    };
    if lease.is_none() && transaction::Lock::reader(paths)?.is_some() {
        return Err(protocol::failure(
            ErrorCode::Busy,
            "Library initialized during inspection; retry the read",
        ));
    }
    Ok(CommandResult::List {
        items,
        backend_state,
        backup_id,
        capabilities: protocol::Capabilities {
            activation_v1: true,
            resource_maintenance_v1: true,
            catalog_upgrade_v1: true,
        },
        catalog_compatibility: Some(compatibility),
    })
}

pub fn activate(id: String, dry_run: bool, json_mode: bool) -> Result<()> {
    let result = activation_result_at(&install::current_paths()?, &id, dry_run, true)?;
    Reporter::new(json_mode).result(result);
    Ok(())
}

pub(in crate::macos_live_lockscreen) fn activation_result_at(
    paths: &Paths,
    id: &str,
    dry_run: bool,
    refresh: bool,
) -> Result<CommandResult> {
    use protocol::ActivationStatus;
    let plan = {
        let _reader = transaction::Lock::reader(paths)?;
        let plan = activation::plan(paths, id)?;
        transaction::preview_ready(paths)?;
        plan
    };
    let mut status = ActivationStatus::Unchanged;
    let mut backup_id = None;
    let mut cleanup = None;
    let mut reload_warning = None;
    if plan.changed_nodes > 0 {
        status = ActivationStatus::Planned;
        if !dry_run {
            let id = transaction::execute_activation(paths, &plan)?;
            status = ActivationStatus::Activated;
            cleanup = Some(cleanup::outcome(paths, &id));
            backup_id = transaction::backend_state(paths)
                .1
                .filter(|latest| latest == &id);
            if refresh {
                reload_warning = reload::playback("Selection was saved");
            }
        }
    }
    Ok(CommandResult::Activate {
        status,
        asset_id: id.into(),
        scope: "all_displays_and_spaces".into(),
        slots: vec!["desktop".into(), "screen_saver".into()],
        changed_nodes: plan.changed_nodes,
        backup_id,
        reload_warning,
        cleanup,
    })
}

/// Call only after checking ownership and every resource's ancestor path.
/// Missing files contribute zero; all other inspection failures hide both
/// storage information and paths. Do not open media or consult source paths.
fn managed_storage(resources: &[PathBuf; 2]) -> Option<(ManagedStorage, bool)> {
    let mut sizes = [0; 2];
    let mut complete = true;
    for (index, path) in resources.iter().enumerate() {
        match fs::symlink_metadata(path) {
            Ok(metadata) if metadata.is_file() && !metadata.file_type().is_symlink() => {
                sizes[index] = metadata.len();
            }
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => complete = false,
            _ => return None,
        }
    }
    // Clients sum these fields; an unrepresentable total is unavailable.
    sizes[0].checked_add(sizes[1])?;
    Some((
        ManagedStorage {
            video_bytes: sizes[0],
            thumbnail_bytes: sizes[1],
            // Successful deletion removes both managed files and its temporary
            // recovery copies. This remains a logical, not physical estimate.
            reclaimable_bytes: sizes[0] + sizes[1],
        },
        complete,
    ))
}
