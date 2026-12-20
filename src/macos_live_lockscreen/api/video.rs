//! Read-only video commands and private trial encoding.
use super::*;
use crate::macos_live_lockscreen::analysis;
use crate::macos_live_lockscreen::protocol;
use crate::macos_live_lockscreen::upscale;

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
pub(in crate::macos_live_lockscreen) fn probe_at(
    paths: &Paths,
    video: PathBuf,
    edit: EditInput,
) -> Result<Value> {
    Ok(serde_json::to_value(probe_result_at(paths, video, edit)?)?)
}

fn probe_result_at(paths: &Paths, video: PathBuf, edit: EditInput) -> Result<CommandResult> {
    let source = install::source_path(video, false)
        .map_err(|e| protocol::tag(e, ErrorCode::InvalidInput))?;
    let (inspected, count) = source::inspect_with_count(&source, Some(edit))
        .map_err(|e| protocol::tag(e, ErrorCode::InvalidInput))?;
    let info = &inspected.info;
    let normalized = NormalizedEdit::normalize(edit, info.duration_seconds)
        .map_err(|e| protocol::tag(e, ErrorCode::InvalidInput))?;
    let source_id = install::asset_id(&source);
    let variant_id = normalized.variant_id(&source_id);
    let exists = entry_exists(paths, &variant_id)?;
    let output_fps = normalized
        .interpolate_fps
        .map(f64::from)
        .unwrap_or(info.nominal_fps * normalized.speed());
    let capabilities = upscale::Capabilities::inspect(info);
    capabilities.require(info.width, info.height, normalized.output.super_resolution)?;
    let output =
        crate::macos_live_lockscreen::output::OutputPlan::new(info, normalized.output, output_fps)?;
    let output_fps = if normalized.tidy {
        output_fps
    } else {
        count.map_or(output_fps, |n| {
            n as f64 / normalized.duration(info.duration_seconds)
        })
    };
    inspected.verify()?;
    Ok(CommandResult::Probe {
        hdr_format: info.quality.hdr_format(),
        source_token: Some(inspected.confirmation_token()),
        super_resolution: Some(capabilities),
        output: Some(output),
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
    let bytes = match crate::macos_live_lockscreen::catalog::read(&paths.manifest) {
        Ok(b) => b,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(false),
        Err(e) => return Err(e.into()),
    };
    let catalog: Value = crate::macos_live_lockscreen::catalog::parse(&bytes)?;
    install::validate_catalog(&catalog)?;
    Ok(catalog["assets"]
        .as_array()
        .unwrap()
        .iter()
        .any(|a| a["id"].as_str() == Some(id)))
}

/// Read-only cadence and duplicate-frame report; never touches the library.
pub fn diagnose(video: PathBuf, json_mode: bool) -> Result<()> {
    diagnose_at(&video, &Reporter::new(json_mode))
}
pub(in crate::macos_live_lockscreen) fn diagnose_at(
    video: &Path,
    reporter: &Reporter,
) -> Result<()> {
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
/// a real import. Only an explicit, source-pinned preview may hand off a file.
pub fn check(
    video: PathBuf,
    edit: EditInput,
    preview: Option<(uuid::Uuid, String)>,
    json_mode: bool,
) -> Result<()> {
    let scratch = std::env::temp_dir();
    check_media(&video, edit, &scratch, &Reporter::new(json_mode), preview)
}

#[cfg(test)]
pub(in crate::macos_live_lockscreen) fn check_at(
    video: &Path,
    edit: EditInput,
    scratch_root: &Path,
    reporter: &Reporter,
) -> Result<()> {
    check_media(video, edit, scratch_root, reporter, None)
}

pub(in crate::macos_live_lockscreen) fn check_media(
    video: &Path,
    edit: EditInput,
    scratch_root: &Path,
    reporter: &Reporter,
    preview: Option<(uuid::Uuid, String)>,
) -> Result<()> {
    let source = install::source_path(video.to_path_buf(), false)
        .map_err(|e| protocol::tag(e, ErrorCode::InvalidInput))?;
    reporter.progress(ProgressStage::Preparing, None);
    let inspected =
        source::inspect(&source).map_err(|e| protocol::tag(e, ErrorCode::InvalidInput))?;
    let info = &inspected.info;
    let edit = NormalizedEdit::normalize(edit, info.duration_seconds)
        .map_err(|e| protocol::tag(e, ErrorCode::InvalidInput))?;
    let preview_id = if let Some((id, token)) = preview {
        if inspected.confirmation_token() != token
            || edit.duration(info.duration_seconds) > 5.00001
            || id.is_nil()
        {
            return Err(protocol::failure(
                ErrorCode::InvalidInput,
                "Invalid preview duration, request or source identity",
            ));
        }
        Some(id.hyphenated().to_string())
    } else {
        None
    };
    // Reject an unsupported output before starting the analysis pass or
    // creating a scratch directory. A check must accept the same edits as import.
    crate::macos_live_lockscreen::output::OutputPlan::preview(info, edit)?;
    let StagedMedia {
        encoded,
        layers: temporal_layers,
        staging,
    } = prepare_media(
        &inspected,
        edit,
        transaction::private_scratch(scratch_root, "phonto-check-")?,
        reporter,
    )?;
    let frames = encoded.frames;
    let output_duration_seconds = encoded.seconds;
    let output_fps = frames as f64 / output_duration_seconds;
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
    let preview_times = if let Some(id) = &preview_id {
        anyhow::ensure!(
            encoded.short_ledger.len() == frames,
            "Preview frame ledger too large"
        );
        let times: Vec<_> = encoded
            .short_ledger
            .iter()
            .map(|v| unsafe { v.pts.seconds() })
            .collect();
        anyhow::ensure!(
            times
                .iter()
                .all(|t| t.is_finite() && *t >= 0. && *t < output_duration_seconds)
                && times.windows(2).all(|p| p[0] < p[1]),
            "Invalid preview timeline"
        );
        let target = scratch_root.join(format!("phonto-sample-{id}"));
        fs::remove_file(staging.path().join("new-thumbnail.png"))?;
        inspected.verify()?;
        super::super::analysis_control::seal()?;
        // Exclusive directory rename both binds the MOV to this request and
        // avoids following any existing path, including dangling links.
        transaction::rename_exclusive(staging.path(), &target)?;
        let _ = staging.keep();
        Some(times)
    } else {
        None
    };
    reporter.result(CommandResult::Check {
        preview_times,
        preview_id,
        status: CheckStatus::Compatible,
        input_path: source,
        normalized_edit: edit,
        output_duration_seconds,
        output_fps,
        frames,
        temporal_layers,
        output: Some(encoded.output),
        tidy: encoded.tidy,
    });
    Ok(())
}

// Preserve the cooperative terminal result even when cancellation arrives
// during the frame scan or candidate scoring. Invalid selections and decode
// errors still receive the localized, source-only explanation.
fn loop_analysis_error(error: anyhow::Error) -> anyhow::Error {
    if protocol::code(&error) == ErrorCode::Cancelled.as_str() {
        return error;
    }
    protocol::failure_detailed(
        ErrorCode::InvalidInput,
        format!("{error:#}"),
        protocol::UserDetail::new(
            "backend.detail.loop_analysis_failed",
            "Loop analysis did not finish. The source video and wallpaper library are unchanged. Check the selection or try another video.",
        ),
    )
}

#[test]
fn loop_cancellation_keeps_its_typed_outcome_through_the_api_boundary() {
    let stopped =
        protocol::failure(ErrorCode::Cancelled, "stopped by the editor").context("scanning");
    let error = loop_analysis_error(stopped);
    assert_eq!(protocol::code(&error), "cancelled");
    assert!(protocol::detail(&error).is_none());
    let failure = loop_analysis_error(anyhow::anyhow!("Video preparation cancelled"));
    assert_eq!(protocol::code(&failure), "invalid_input");
    assert!(protocol::detail(&failure).is_some());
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
pub(in crate::macos_live_lockscreen) fn analyze_loop_at(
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
            protocol::UserDetail::new(
                "backend.detail.invalid_loop_limits",
                "Loop lengths must be finite, positive values, and the maximum must be at least the minimum.",
            ),
        ));
    }
    let source = install::source_path(video.to_path_buf(), false).map_err(|e| {
        protocol::failure_detailed(
            ErrorCode::InvalidInput,
            format!("{e:#}"),
            protocol::UserDetail::new("backend.detail.loop_source_unavailable", "The source video for loop analysis could not be read. Check that the file is still available."),
        )
    })?;
    let inspected =
        source::inspect(&source).map_err(|e| protocol::tag(e, ErrorCode::InvalidInput))?;
    let edit = NormalizedEdit::normalize(edit, inspected.info.duration_seconds)
        .map_err(|e| protocol::tag(e, ErrorCode::InvalidInput))?;
    reporter.progress(ProgressStage::Analyzing, Some(0.0));
    let last_report = std::cell::Cell::new(Instant::now());
    let report =
        analysis::analyze_inspected(&inspected, edit, min_seconds, max_seconds, &|fraction| {
            if last_report.get().elapsed() >= Duration::from_millis(250) || fraction >= 1.0 {
                reporter.progress(ProgressStage::Analyzing, Some(fraction));
                last_report.set(Instant::now());
            }
        })
        .map_err(loop_analysis_error)?;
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
            analysis::LoopEmptyReason::Static => {
                "The video is essentially static; no loop selection is needed."
            }
            analysis::LoopEmptyReason::NoMatch => "No reliable loop selection was found.",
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
