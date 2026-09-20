//! Stable application boundary. Swift never reads or writes Apple's manifest.
use super::{
    cleanup,
    edit::{EditInput, NormalizedEdit},
    frames,
    install::{self, Paths},
    media, ownership,
    protocol::{
        self, AdoptStatus, BackendState, CheckStatus, CommandResult, ErrorCode, FrameDuration,
        InstallStatus, MaintenanceStatus, ManagedStorage, ProgressStage, RemoveStatus,
        RenameStatus, ReorderStatus, Reporter, ResourceState, RestoreStatus, SelectionState,
        VerifyStatus, WallpaperSummary,
    },
    selection, source, transaction, transcode, uninstall,
};
use anyhow::{Context, Result};
use serde_json::Value;
use std::{
    fs,
    path::{Path, PathBuf},
    time::{Duration, Instant},
};

#[derive(clap::ValueEnum, Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum IfExists {
    Skip,
    #[default]
    Replace,
}

pub fn emit_error(json: bool, error: &anyhow::Error) {
    let backup = install::current_paths()
        .ok()
        .and_then(|p| transaction::backend_state(&p).1);
    Reporter::new(json).error(error, backup);
}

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
pub(super) fn list_at(paths: &Paths) -> Result<Value> {
    Ok(serde_json::to_value(list_result_at(paths)?)?)
}
fn list_result_at(paths: &Paths) -> Result<CommandResult> {
    paths
        .check()
        .map_err(|e| protocol::tag(e, ErrorCode::UnsafeEntry))?;
    let catalog: Value = serde_json::from_slice(&fs::read(&paths.manifest)?)
        .map_err(|e| protocol::tag(e.into(), ErrorCode::ValidationFailed))?;
    install::validate_catalog(&catalog)
        .map_err(|e| protocol::tag(e, ErrorCode::ValidationFailed))?;
    let selection = selection::load(&paths.selection);
    let (state, backup_id) = transaction::backend_state(paths);
    // An unreadable ledger blocks every deletion, so report it the same way.
    let receipts = ownership::read(paths).ok();
    let mut items = Vec::new();
    for asset in catalog["assets"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|a| install::own(a))
    {
        let id = asset["id"].as_str().unwrap_or_default();
        let resources = paths.resources(id);
        let safe = uuid::Uuid::parse_str(id)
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
        let rename_reason = if !safe {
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
        items.push(WallpaperSummary {
            id: id.to_owned(),
            name: name.to_owned(),
            preferred_order: asset["preferredOrder"].as_i64(),
            processing: super::processing::ProcessingMetadata::from_asset(asset),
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
    Ok(CommandResult::List {
        items,
        backend_state,
        backup_id,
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

pub fn probe(video: PathBuf, edit: EditInput, json_mode: bool) -> Result<()> {
    let reporter = Reporter::new(json_mode);
    let result = probe_result_at(&install::current_paths()?, video, edit)?;
    if let CommandResult::Probe {
        duration_seconds,
        nominal_fps,
        output_duration_seconds,
        output_fps,
        ..
    } = &result
    {
        reporter.text(&format!("{duration_seconds} seconds, {nominal_fps} fps; edited output {output_duration_seconds} seconds at {output_fps} fps"));
    }
    reporter.result(result);
    Ok(())
}

#[cfg(test)]
pub(super) fn probe_at(paths: &Paths, video: PathBuf, edit: EditInput) -> Result<Value> {
    Ok(serde_json::to_value(probe_result_at(paths, video, edit)?)?)
}

fn probe_result_at(paths: &Paths, video: PathBuf, edit: EditInput) -> Result<CommandResult> {
    let source = install::source_path(video, false)
        .map_err(|e| protocol::tag(e, ErrorCode::InvalidInput))?;
    let info = source::probe(&source).map_err(|e| protocol::tag(e, ErrorCode::InvalidInput))?;
    let normalized = NormalizedEdit::normalize(edit, info.duration_seconds)
        .map_err(|e| protocol::tag(e, ErrorCode::InvalidInput))?;
    let source_id = install::asset_id(&source);
    let variant_id = normalized.variant_id(&source_id);
    let exists = entry_exists(paths, &variant_id)?;
    let output_fps = normalized
        .interpolate_fps
        .map(f64::from)
        .unwrap_or(info.nominal_fps * normalized.speed());
    Ok(CommandResult::Probe {
        input_path: source,
        duration_seconds: info.duration_seconds,
        nominal_fps: info.nominal_fps,
        width: info.width,
        height: info.height,
        display_width: info.display_width,
        display_height: info.display_height,
        track_start_seconds: info.track_start_seconds,
        normalized_edit: normalized,
        output_duration_seconds: normalized.duration(info.duration_seconds),
        output_fps,
        source_id,
        variant_id,
        exists,
    })
}
fn entry_exists(paths: &Paths, id: &str) -> Result<bool> {
    let bytes = match fs::read(&paths.manifest) {
        Ok(b) => b,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(false),
        Err(e) => return Err(e.into()),
    };
    let catalog: Value = serde_json::from_slice(&bytes)?;
    install::validate_catalog(&catalog)?;
    Ok(catalog["assets"]
        .as_array()
        .unwrap()
        .iter()
        .any(|a| a["id"].as_str() == Some(id)))
}

pub struct ImportOptions {
    pub video: PathBuf,
    pub name: Option<String>,
    pub remove: bool,
    pub dry_run: bool,
    pub verify: bool,
    pub edit: EditInput,
    pub if_exists: IfExists,
    pub json: bool,
}
pub fn import(options: ImportOptions) -> Result<()> {
    import_at(&install::current_paths()?, options, source::probe, true)
}
pub(super) fn import_at<F>(
    paths: &Paths,
    options: ImportOptions,
    probe_source: F,
    refresh: bool,
) -> Result<()>
where
    F: FnOnce(&Path) -> Result<source::SourceInfo>,
{
    let reporter = Reporter::new(options.json);
    if (options.remove || options.verify) && options.edit.specified() {
        return Err(protocol::failure(
            ErrorCode::InvalidInput,
            "edit options apply to imports; remove edited variants by their ID",
        ));
    }
    let source = install::source_path(options.video, options.remove || options.verify)
        .map_err(|e| protocol::tag(e, ErrorCode::InvalidInput))?;
    if options.remove {
        return remove_at(
            paths,
            &install::asset_id(&source),
            options.dry_run,
            &reporter,
            refresh,
        );
    }
    if options.verify {
        install::verify_installed(paths, &install::asset_id(&source))
            .map_err(|e| protocol::tag(e, ErrorCode::ValidationFailed))?;
        reporter.text("Static validation passed; this is not a lock/unlock playback test.");
        reporter.result(CommandResult::Verify {
            status: VerifyStatus::Verified,
            asset_id: install::asset_id(&source),
            backup_id: None,
        });
        return Ok(());
    }
    reporter.progress(ProgressStage::Preparing, None);
    let info = timed("probe", || probe_source(&source))
        .map_err(|e| protocol::tag(e, ErrorCode::InvalidInput))?;
    let edit = NormalizedEdit::normalize(options.edit, info.duration_seconds)
        .map_err(|e| protocol::tag(e, ErrorCode::InvalidInput))?;
    let id = edit.variant_id(&install::asset_id(&source));
    let display = options.name.unwrap_or_else(|| {
        source
            .file_stem()
            .unwrap_or_default()
            .to_string_lossy()
            .into_owned()
    });
    let plan = install::make_processed_catalog_plan(
        paths,
        &id,
        &display,
        super::processing::ProcessingMetadata::new(info.duration_seconds, edit),
    )
    .map_err(|e| protocol::tag(e, ErrorCode::UnsafeEntry))?;
    transaction::preview_ready(paths)?;
    if options.if_exists == IfExists::Skip && plan.existed {
        install::verify_installed(paths, &id)
            .map_err(|e| protocol::tag(e, ErrorCode::ValidationFailed))?;
        reporter.text("This edit is already imported; skipped without changing the library.");
        reporter.result(CommandResult::Install {
            status: InstallStatus::Skipped,
            asset_id: id,
            backup_id: None,
            tidy: None,
            cleanup: None,
        });
        return Ok(());
    }
    if options.dry_run {
        reporter.text("Dry run only; no files or wallpaper processes changed.");
        reporter.result(CommandResult::Install {
            status: InstallStatus::Planned,
            asset_id: id,
            backup_id: None,
            tidy: None,
            cleanup: None,
        });
        return Ok(());
    }
    let mut tidy = None;
    let backup = timed("transaction_total", || {
        transaction::execute(paths, &plan, |dir| {
            let mov = dir.join("new-video.mov");
            let png = dir.join("new-thumbnail.png");
            reporter.progress(ProgressStage::Transcoding, Some(0.0));
            let encoded = transcode::transcode_edited(&source, &mov, edit, &|p| {
                reporter.progress(ProgressStage::Transcoding, Some(p))
            })
            .map_err(|e| protocol::tag(e, ErrorCode::EncodingFailed))?;
            tidy = encoded.tidy;
            reporter.progress(ProgressStage::Verifying, None);
            timed("staged_video_validation", || media::verify_mov(&mov))
                .map_err(|e| protocol::tag(e, ErrorCode::ValidationFailed))?;
            reporter.progress(ProgressStage::Thumbnail, None);
            timed("thumbnail", || {
                install::extract_thumbnail(&mov, &png)
                    .map_err(|e| protocol::tag(e, ErrorCode::EncodingFailed))?;
                media::verify_png(&png).map_err(|e| protocol::tag(e, ErrorCode::ValidationFailed))
            })?;
            reporter.progress(ProgressStage::Committing, None);
            Ok(())
        })
    })?;
    if refresh {
        reporter.progress(ProgressStage::Refreshing, None);
        timed("refresh", || {
            install::kick_aerials();
            Ok(())
        })?;
    }
    if let Some(outcome) = &tidy {
        reporter.text(&format!(
            "Tidied frames: dropped {} repeats; {:.3} fps over {:.3} s",
            outcome.dropped_frames, outcome.output_fps, outcome.output_seconds
        ));
    }
    reporter.text(&format!("Imported {id}. Transaction: {backup}"));
    reporter.result(CommandResult::Install {
        status: if plan.existed {
            InstallStatus::Updated
        } else {
            InstallStatus::Imported
        },
        asset_id: id,
        backup_id: None,
        cleanup: Some(cleanup::outcome(paths, &backup)),
        tidy,
    });
    Ok(())
}

/// Read-only cadence and duplicate-frame report; never touches the library.
pub fn diagnose(video: PathBuf, json_mode: bool) -> Result<()> {
    diagnose_at(&video, &Reporter::new(json_mode))
}
pub(super) fn diagnose_at(video: &Path, reporter: &Reporter) -> Result<()> {
    let source = install::source_path(video.to_path_buf(), false)
        .map_err(|e| protocol::tag(e, ErrorCode::InvalidInput))?;
    reporter.progress(ProgressStage::Analyzing, Some(0.0));
    let mut last_report = Instant::now();
    let report = frames::diagnose(&source, &mut |fraction| {
        if last_report.elapsed() >= Duration::from_millis(250) || fraction >= 1.0 {
            reporter.progress(ProgressStage::Analyzing, Some(fraction));
            last_report = Instant::now();
        }
    })
    .map_err(|e| protocol::tag(e, ErrorCode::InvalidInput))?;
    reporter.text(&format!(
        "{} frames, {:.3} s, nominal {:.3} fps, {}x{} (display {}x{})",
        report.frames,
        report.duration_seconds,
        report.nominal_fps,
        report.width,
        report.height,
        report.display_width,
        report.display_height
    ));
    for (seconds, count) in &report.frame_durations {
        reporter.text(&format!("  interval {seconds:.6} s × {count}"));
    }
    reporter.text(&format!(
        "irregular timing: {}; repeated frames: {} ({:.1}%); effective {:.3} fps; typical step {:.3}; tidy recommended: {}",
        report.irregular_timing,
        report.duplicate_frames,
        report.duplicate_ratio * 100.0,
        report.effective_fps,
        report.typical_distance,
        report.recommend_tidy
    ));
    reporter.text(&format!(
        "consecutive distance percentiles p05 {:.3}, p25 {:.3}, p50 {:.3}, p75 {:.3}, p95 {:.3}",
        report.distance_percentiles[0],
        report.distance_percentiles[1],
        report.distance_percentiles[2],
        report.distance_percentiles[3],
        report.distance_percentiles[4]
    ));
    match &report.temporal_layers {
        Some(layers) => reporter.text(&format!(
            "HEVC temporal layers: hvcC={}, VPS={:?}, VCL counts={:?}",
            layers.declared_layers, layers.vps_layers, layers.vcl_counts
        )),
        None => reporter.text("not an HEVC movie; no temporal-layer report"),
    }
    reporter.result(CommandResult::Diagnose {
        input_path: source,
        duration_seconds: report.duration_seconds,
        nominal_fps: report.nominal_fps,
        width: report.width,
        height: report.height,
        display_width: report.display_width,
        display_height: report.display_height,
        frames: report.frames,
        frame_durations: report
            .frame_durations
            .iter()
            .map(|&(seconds, count)| FrameDuration { seconds, count })
            .collect(),
        irregular_timing: report.irregular_timing,
        duplicate_frames: report.duplicate_frames,
        duplicate_ratio: report.duplicate_ratio,
        effective_fps: report.effective_fps,
        typical_distance: report.typical_distance,
        distance_percentiles: report.distance_percentiles,
        recommend_tidy: report.recommend_tidy,
        temporal_layers: report.temporal_layers,
    });
    Ok(())
}

/// Trial import into scratch space: the same encode, checks and thumbnail as
/// a real import, with every staged file removed afterwards.
pub fn check(video: PathBuf, edit: EditInput, json_mode: bool) -> Result<()> {
    let scratch = std::env::temp_dir();
    check_at(&video, edit, &scratch, &Reporter::new(json_mode))
}
pub(super) fn check_at(
    video: &Path,
    edit: EditInput,
    scratch_root: &Path,
    reporter: &Reporter,
) -> Result<()> {
    let source = install::source_path(video.to_path_buf(), false)
        .map_err(|e| protocol::tag(e, ErrorCode::InvalidInput))?;
    reporter.progress(ProgressStage::Preparing, None);
    let info = source::probe(&source).map_err(|e| protocol::tag(e, ErrorCode::InvalidInput))?;
    let edit = NormalizedEdit::normalize(edit, info.duration_seconds)
        .map_err(|e| protocol::tag(e, ErrorCode::InvalidInput))?;
    let staging = tempfile::Builder::new()
        .prefix("phonto-check-")
        .tempdir_in(scratch_root)?;
    let mov = staging.path().join("check.mov");
    let png = staging.path().join("check.png");
    reporter.progress(ProgressStage::Transcoding, Some(0.0));
    let encoded = transcode::transcode_edited(&source, &mov, edit, &|p| {
        reporter.progress(ProgressStage::Transcoding, Some(p))
    })
    .map_err(|e| protocol::tag(e, ErrorCode::EncodingFailed))?;
    let frames = encoded.frames;
    reporter.progress(ProgressStage::Verifying, None);
    media::verify_mov(&mov).map_err(|e| protocol::tag(e, ErrorCode::ValidationFailed))?;
    reporter.progress(ProgressStage::Thumbnail, None);
    install::extract_thumbnail(&mov, &png)
        .map_err(|e| protocol::tag(e, ErrorCode::EncodingFailed))?;
    media::verify_png(&png).map_err(|e| protocol::tag(e, ErrorCode::ValidationFailed))?;
    let temporal_layers = media::layer_report(&mov)?
        .context("checked movie has no HEVC sample description")
        .map_err(|e| protocol::tag(e, ErrorCode::ValidationFailed))?;
    let (output_duration_seconds, output_fps) = match &encoded.tidy {
        Some(outcome) => (outcome.output_seconds, outcome.output_fps),
        None => (
            edit.duration(info.duration_seconds),
            info.nominal_fps * edit.speed(),
        ),
    };
    if let Some(outcome) = &encoded.tidy {
        reporter.text(&format!(
            "Tidied frames: dropped {} repeats",
            outcome.dropped_frames
        ));
    }
    reporter.text(&format!(
        "Compatible: {frames} frames, {output_duration_seconds:.3} s at {output_fps:.3} fps; VCL layer counts {:?}. Nothing was written to the wallpaper library.",
        temporal_layers.vcl_counts
    ));
    reporter.result(CommandResult::Check {
        status: CheckStatus::Compatible,
        input_path: source,
        normalized_edit: edit,
        output_duration_seconds,
        output_fps,
        frames,
        temporal_layers,
        tidy: encoded.tidy,
    });
    Ok(())
}

fn timed<T>(stage: &str, operation: impl FnOnce() -> Result<T>) -> Result<T> {
    let started = std::time::Instant::now();
    let result = operation();
    eprintln!(
        "[phonto timing] {stage} {:.3}s",
        started.elapsed().as_secs_f64()
    );
    result
}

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

pub(super) fn rename_at(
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
            status: RenameStatus::Planned,
            asset_id: id.to_owned(),
            backup_id: None,
            cleanup: None,
        });
        return Ok(());
    }
    reporter.progress(ProgressStage::Committing, None);
    let backup = transaction::execute_rename(paths, &plan)?;
    if refresh {
        reporter.progress(ProgressStage::Refreshing, None);
        install::kick_aerials();
    }
    reporter.text(&format!("Renamed {id}. Transaction: {backup}"));
    reporter.result(CommandResult::Rename {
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

pub(super) fn reorder_at(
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
            status: ReorderStatus::Unchanged,
            backup_id: None,
            cleanup: None,
        });
        return Ok(());
    }
    if dry_run {
        reporter.text("Wallpaper order is ready. Dry run; no files or processes changed.");
        reporter.result(CommandResult::Reorder {
            status: ReorderStatus::Planned,
            backup_id: None,
            cleanup: None,
        });
        return Ok(());
    }
    reporter.progress(ProgressStage::Committing, None);
    let backup = transaction::execute_reorder(paths, &plan)?;
    if refresh {
        reporter.progress(ProgressStage::Refreshing, None);
        install::kick_aerials();
    }
    reporter.text(&format!(
        "Reordered Phonto wallpapers. Transaction: {backup}"
    ));
    reporter.result(CommandResult::Reorder {
        status: ReorderStatus::Reordered,
        backup_id: None,
        cleanup: Some(cleanup::outcome(paths, &backup)),
    });
    Ok(())
}

pub fn remove(id: String, dry_run: bool, json_mode: bool) -> Result<()> {
    remove_at(
        &install::current_paths()?,
        &id,
        dry_run,
        &Reporter::new(json_mode),
        true,
    )
}
pub(super) fn remove_at(
    paths: &Paths,
    id: &str,
    dry_run: bool,
    reporter: &Reporter,
    refresh: bool,
) -> Result<()> {
    let plan = install::make_catalog_plan(paths, id, None, true)
        .map_err(|e| protocol::tag(e, ErrorCode::UnsafeEntry))?;
    transaction::preview_ready(paths)?;
    if dry_run {
        reporter.text("Deletion is permitted in the current state. Dry run only.");
        reporter.result(CommandResult::Remove {
            status: RemoveStatus::Planned,
            asset_id: id.to_owned(),
            backup_id: None,
            cleanup: None,
        });
        return Ok(());
    }
    reporter.progress(ProgressStage::Committing, None);
    let backup = transaction::execute(paths, &plan, |_| Ok(()))?;
    if refresh {
        reporter.progress(ProgressStage::Refreshing, None);
        install::kick_aerials();
    }
    reporter.text(&format!("Removed {id}. Transaction: {backup}"));
    reporter.result(CommandResult::Remove {
        status: RemoveStatus::Removed,
        asset_id: id.to_owned(),
        backup_id: None,
        cleanup: Some(cleanup::outcome(paths, &backup)),
    });
    Ok(())
}
pub fn restore(id: String, dry_run: bool, json_mode: bool) -> Result<()> {
    let reporter = Reporter::new(json_mode);
    let paths = install::current_paths()?;
    transaction::restore(&paths, &id, dry_run)?;
    if !dry_run {
        reporter.progress(ProgressStage::Refreshing, None);
        install::kick_aerials();
    }
    reporter.text(if dry_run {
        "Backup can be restored; dry run only."
    } else {
        "Backup restored."
    });
    reporter.result(CommandResult::Restore {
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
pub(super) fn adopt_at(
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

fn required_plan_token(token: Option<&str>) -> Result<&str> {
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
    if !dry_run {
        install::kick_aerials();
    }
    let reporter = Reporter::new(json_mode);
    reporter.text(&format!("Wallpaper uninstall: {status:?}. App removal and final state cleanup are separate final steps."));
    reporter.result(CommandResult::Uninstall { status, report });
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

/// Source-only preparation; neither successful analysis nor its error path reads the catalog.
pub fn analyze_loop(
    video: PathBuf,
    edit: EditInput,
    min_seconds: f64,
    max_seconds: f64,
    json_mode: bool,
) -> Result<()> {
    analyze_loop_at(
        &video,
        edit,
        min_seconds,
        max_seconds,
        &Reporter::new(json_mode),
    )
}
pub(super) fn analyze_loop_at(
    video: &Path,
    edit: EditInput,
    min_seconds: f64,
    max_seconds: f64,
    reporter: &Reporter,
) -> Result<()> {
    if !min_seconds.is_finite()
        || !max_seconds.is_finite()
        || min_seconds <= 0.0
        || min_seconds > max_seconds
    {
        return Err(protocol::failure_detailed(
            ErrorCode::InvalidInput,
            "invalid loop length limits",
            super::protocol::UserDetail::new(
                "backend.detail.invalid_loop_limits",
                "Loop lengths must be finite, positive values, and the maximum must be at least the minimum.",
            ),
        ));
    }
    let source = install::source_path(video.to_path_buf(), false).map_err(|e| {
        protocol::failure_detailed(
            ErrorCode::InvalidInput,
            format!("{e:#}"),
            super::protocol::UserDetail::new("backend.detail.loop_source_unavailable", "The source video for loop analysis could not be read. Check that the file is still available."),
        )
    })?;
    let info = source::probe(&source).map_err(|e| protocol::tag(e, ErrorCode::InvalidInput))?;
    let edit = NormalizedEdit::normalize(edit, info.duration_seconds)
        .map_err(|e| protocol::tag(e, ErrorCode::InvalidInput))?;
    reporter.progress(ProgressStage::Analyzing, Some(0.0));
    let last_report = std::cell::Cell::new(Instant::now());
    let report = super::analysis::analyze(&source, edit, min_seconds, max_seconds, &|fraction| {
        if last_report.get().elapsed() >= Duration::from_millis(250) || fraction >= 1.0 {
            reporter.progress(ProgressStage::Analyzing, Some(fraction));
            last_report.set(Instant::now());
        }
    })
    .map_err(|e| {
        protocol::failure_detailed(
            ErrorCode::InvalidInput,
            format!("{e:#}"),
            super::protocol::UserDetail::new("backend.detail.loop_analysis_failed", "Loop analysis did not finish. The source video and wallpaper library are unchanged. Check the selection or try another video."),
        )
    })?;
    reporter.progress(ProgressStage::Analyzing, Some(1.0));
    for candidate in &report.candidates {
        reporter.text(&format!(
            "{:.6}–{:.6} s · match {:.1}% · {} frames",
            candidate.start_seconds,
            candidate.end_seconds,
            candidate.score * 100.0,
            candidate.frames
        ));
    }
    if let Some(reason) = &report.reason {
        reporter.text(match reason {
            super::analysis::LoopEmptyReason::Static => {
                "The video is essentially static; no loop selection is needed."
            }
            super::analysis::LoopEmptyReason::NoMatch => "No reliable loop selection was found.",
        });
    }
    if let Some(seam) = report.selection_seam {
        reporter.text(&format!(
            "Current selection loops onto itself with match {:.1}%",
            seam * 100.0
        ));
    }
    reporter.result(CommandResult::LoopAnalysis {
        input_path: source,
        duration_seconds: report.duration_seconds,
        nominal_fps: report.nominal_fps,
        frames: report.frames,
        candidates: report.candidates,
        reason: report.reason,
        selection_seam: report.selection_seam,
    });
    Ok(())
}
