//! Stable application boundary. Swift never reads or writes Apple's manifest.

mod library;
pub use library::*;
mod management;
pub use management::*;
mod video;
pub use video::*;
mod maintenance;
pub use maintenance::*;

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

pub struct ImportOptions {
    pub video: PathBuf,
    pub name: Option<String>,
    pub remove: bool,
    pub dry_run: bool,
    pub verify: bool,
    pub edit: EditInput,
    pub if_exists: IfExists,
    pub expected_variant: Option<String>,
    pub source_token: Option<String>,
    pub json: bool,
}
pub fn import(options: ImportOptions) -> Result<()> {
    import_inspected_at(&install::current_paths()?, options, true)
}

pub(super) fn import_inspected_at(
    paths: &Paths,
    options: ImportOptions,
    refresh: bool,
) -> Result<()> {
    import_with_probe(
        paths,
        Reporter::new(options.json),
        options,
        |path| {
            let inspected = source::inspect(path)?;
            Ok((inspected.info.clone(), Some(inspected)))
        },
        refresh,
    )
}

#[cfg(test)]
pub(super) fn import_at<F>(
    paths: &Paths,
    options: ImportOptions,
    probe_source: F,
    refresh: bool,
) -> Result<()>
where
    F: FnOnce(&Path) -> Result<source::SourceInfo>,
{
    import_with_probe(
        paths,
        Reporter::new(options.json),
        options,
        |path| probe_source(path).map(|info| (info, None)),
        refresh,
    )
}

pub(super) fn import_with_probe<F>(
    paths: &Paths,
    reporter: Reporter,
    options: ImportOptions,
    probe_source: F,
    refresh: bool,
) -> Result<()>
where
    F: FnOnce(&Path) -> Result<(source::SourceInfo, Option<source::InspectedSource>)>,
{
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
    super::catalog_compatibility::require_compatible(paths)?;
    reporter.progress(ProgressStage::Preparing, None);
    let (info, inspected) = timed("probe", || probe_source(&source))
        .map_err(|e| protocol::tag(e, ErrorCode::InvalidInput))?;
    let edit = NormalizedEdit::normalize(options.edit, info.duration_seconds)
        .map_err(|e| protocol::tag(e, ErrorCode::InvalidInput))?;
    let id = edit.variant_id(&install::asset_id(&source));
    if options
        .expected_variant
        .as_ref()
        .is_some_and(|expected| expected != &id)
        || options.source_token.as_ref().is_some_and(|token| {
            inspected
                .as_ref()
                .is_none_or(|s| s.confirmation_token() != *token)
        })
    {
        return Err(protocol::failure_detailed(
            ErrorCode::InvalidInput,
            "Source or edit changed since confirmation",
            protocol::UserDetail::new(
                "backend.detail.source_changed",
                "The video changed after confirmation. Select it again before importing.",
            ),
        ));
    }
    let display = options.name.unwrap_or_else(|| {
        source
            .file_stem()
            .unwrap_or_default()
            .to_string_lossy()
            .into_owned()
    });
    let mut plan = install::make_processed_catalog_plan(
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
        if let Some(inspected) = &inspected {
            inspected.verify()?;
        }
        reporter.text("This edit is already imported; skipped without changing the library.");
        reporter.result(CommandResult::Install {
            reload_warning: None,
            status: InstallStatus::Skipped,
            asset_id: id,
            backup_id: None,
            tidy: None,
            cleanup: None,
        });
        return Ok(());
    }
    let output = super::output::OutputPlan::preview(&info, edit)?;
    super::capacity::preflight(paths, &plan, output, edit.duration(info.duration_seconds))?;
    if options.dry_run {
        reporter.text("Dry run only; no files or wallpaper processes changed.");
        reporter.result(CommandResult::Install {
            reload_warning: None,
            status: InstallStatus::Planned,
            asset_id: id,
            backup_id: None,
            tidy: None,
            cleanup: None,
        });
        return Ok(());
    }
    // A long native encode must not monopolize the library writer lease.
    // Only ephemeral media exist here. The locked transaction rechecks the
    // catalog, ownership, compatibility and source before publishing anything.
    let inspected = match inspected {
        Some(value) => value,
        None => source::inspect(&source)?,
    };
    let executable = std::env::current_exe()?;
    let backend = source::FileGuard::capture(&executable)?;
    let (scratch, _lease) = reserve_import_scratch(paths)?;
    let staged = prepare_media(&inspected, edit, scratch, &reporter)?;
    // No cancellation beyond this boundary. Once admitted, publish or roll
    // back normally even if the manager's pipe closes.
    super::analysis_control::seal()?;
    let durable_reference = super::durable::prepare_import(&mut plan)?;
    reporter.progress(ProgressStage::Committing, None);
    let backup = timed("transaction_total", || {
        transaction::execute(paths, &plan, |dir| {
            backend.verify(&executable).map_err(|_|protocol::failure(ErrorCode::Busy,
                "The running Phonto installation changed during encoding. Reopen Phonto before importing."))?;
            inspected.verify()?;
            super::catalog_compatibility::require_compatible(paths)?;
            super::capacity::before_commit(paths, &plan, staged.staging.path())?;
            let files = staged.transfer(dir)?;
            super::durable::publish(paths, &id, &durable_reference, &files)?;
            inspected.verify()
        })
    })?;
    let tidy = staged.encoded.tidy;
    let reload_warning = reload_catalog(refresh, &reporter);
    if let Some(outcome) = &tidy {
        reporter.text(&format!(
            "Tidied frames: dropped {} repeats; {:.3} fps over {:.3} s",
            outcome.dropped_frames, outcome.output_fps, outcome.output_seconds
        ));
    }
    reporter.text(&format!("Imported {id}. Transaction: {backup}"));
    reporter.result(CommandResult::Install {
        reload_warning,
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

struct StagedMedia {
    staging: tempfile::TempDir,
    encoded: transcode::TranscodeReport,
    layers: media::LayerReport,
}
impl StagedMedia {
    fn transfer(&self, dir: &Path) -> Result<[PathBuf; 2]> {
        let files = [dir.join("new-video.mov"), dir.join("new-thumbnail.png")];
        for target in &files {
            let source = self
                .staging
                .path()
                .join(target.file_name().context("invalid staging name")?);
            anyhow::ensure!(
                transaction::regular_exists(&source)? && !transaction::regular_exists(target)?,
                "unavailable staging input or conflicting transaction file"
            );
            if let Err(e) = fs::rename(&source, target) {
                if e.kind() != std::io::ErrorKind::CrossesDevices {
                    return Err(e.into());
                }
                transaction::copy_synced(&source, target)?;
                anyhow::ensure!(
                    transaction::files_equal(&source, target)?,
                    "staging copy mismatch"
                );
            }
        }
        Ok(files)
    }
}

/// Reserve an unpublished staging directory under the short writer lease.
/// The directory lease spans the whole encode. A crash releases it, allowing
/// existing shape- and identity-checked cleanup to reclaim partial output.
pub(super) fn reserve_import_scratch(paths: &Paths) -> Result<(tempfile::TempDir, fs::File)> {
    let _lock = transaction::Lock::acquire(paths)?;
    transaction::preview_ready(paths)?;
    let root = paths.state.join("backups");
    paths.safe_path(&root)?;
    transaction::private_directories(&root)?;
    let dir = transaction::private_scratch(&root, "txn-encode-")?;
    let lease = fs::File::open(dir.path())?;
    lease
        .try_lock()
        .context("Cannot lease import staging directory")?;
    Ok((dir, lease))
}

fn prepare_media(
    inspected: &source::InspectedSource,
    edit: NormalizedEdit,
    staging: tempfile::TempDir,
    reporter: &Reporter,
) -> Result<StagedMedia> {
    let mov = staging.path().join("new-video.mov");
    let png = staging.path().join("new-thumbnail.png");
    reporter.progress(ProgressStage::Transcoding, Some(0.0));
    let encoded = transcode::transcode_inspected(inspected, &mov, edit, &|p| {
        reporter.progress(ProgressStage::Transcoding, Some(p))
    })
    .map_err(|e| protocol::tag(e, ErrorCode::EncodingFailed))?;
    super::analysis_control::checkpoint()?;
    reporter.progress(ProgressStage::Verifying, None);
    let layers = timed("staged_video_validation", || {
        media::verify_output(&mov, Some(&encoded))
    })
    .map_err(|e| protocol::tag(e, ErrorCode::ValidationFailed))?;
    super::analysis_control::checkpoint()?;
    reporter.progress(ProgressStage::Thumbnail, None);
    timed("thumbnail", || {
        install::extract_thumbnail(&mov, &png)
            .map_err(|e| protocol::tag(e, ErrorCode::EncodingFailed))?;
        media::verify_png(&png).map_err(|e| protocol::tag(e, ErrorCode::ValidationFailed))
    })?;
    inspected.verify()?;
    Ok(StagedMedia {
        staging,
        encoded,
        layers,
    })
}

fn reload_catalog(refresh: bool, reporter: &Reporter) -> Option<String> {
    if !refresh {
        return None;
    }
    reporter.progress(ProgressStage::Refreshing, None);
    let warning = super::reload::catalog();
    if let Some(message) = &warning {
        reporter.text(message);
    }
    warning
}

fn timed<T>(stage: &str, operation: impl FnOnce() -> Result<T>) -> Result<T> {
    let started = std::time::Instant::now();
    let result = operation();
    super::diagnostics::stderr(format_args!(
        "[phonto timing] {stage} {:.3}s",
        started.elapsed().as_secs_f64()
    ));
    result
}
