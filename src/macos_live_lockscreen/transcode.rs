//! HEVC Main10 transcoder for live lock-screen video.
//!
//! Drives `VTCompressionSession` directly because `AVAssetWriter`'s
//! `outputSettings` dictionary does not expose the temporal sub-layer
//! property keys. The encoded `CMSampleBuffer`s are then appended to an
//! `AVAssetWriter` configured for pass-through.

mod trial;
use super::{
    edit::{EncodingQuality, NormalizedEdit, SuperResolution},
    frames::{self, Segment, SmoothPlan, TidyOutcome, TidyPlan},
    interpolate::{Interpolator, MAX_BATCH_FRAMES},
    output::OutputPlan,
    protocol::{self, ErrorCode, UserDetail},
    source::{InspectedSource, SourceInfo, VideoInput, copy_sample_data},
    upscale::Upscaler,
};
use super::{
    encoder::{create_session, encoder_diagnostic, temporal_rates},
    writer::SampleSink,
};
use anyhow::{Context, Result, bail, ensure};
use objc2_av_foundation::{AVAssetReader, AVAssetReaderStatus, AVAssetReaderTrackOutput};
use objc2_core_foundation::CFRetained;
use objc2_core_media::{CMTime, CMTimeRange, kCMTimeInvalid};
use objc2_core_video::{CVBuffer, CVPixelBuffer, kCVPixelFormatType_64RGBAHalf};
use objc2_video_toolbox::{VTCompressionSession, VTEncodeInfoFlags};
use std::{
    ffi::c_void,
    io::Write,
    path::Path,
    ptr,
    time::{Duration, Instant},
};

/// Fixed HEVC average targets. Only Extreme depends on output geometry and
/// cadence. Allow Float32 metadata rounding without admitting NTSC rates.
pub(super) fn target_bitrate(
    width: i32,
    height: i32,
    output_fps: f64,
    quality: EncodingQuality,
) -> Result<i32> {
    ensure!(
        width > 0 && height > 0 && width.checked_mul(height).is_some(),
        "invalid encoding dimensions"
    );
    temporal_rates(output_fps)?;
    match quality {
        EncodingQuality::Standard => Ok(30_000_000),
        EncodingQuality::High => Ok(60_000_000),
        EncodingQuality::Ultra => Ok(120_000_000),
        EncodingQuality::Extreme
            if matches!((width, height), (3840, 2160) | (2160, 3840))
                && (output_fps - 240.).abs() <= 240. * f64::from(f32::EPSILON) =>
        {
            Ok(160_000_000)
        }
        EncodingQuality::Extreme => Err(protocol::failure_detailed(
            ErrorCode::InvalidInput,
            "Extreme encoding quality requires 4K at 240 fps",
            UserDetail::new(
                "backend.detail.extreme_unsupported",
                "Extreme requires 4K output at 240 fps. Select a different quality or change the resolution or frame rate.",
            ),
        )),
    }
}

// Only diagnostic tests can override the quality budget, on their own thread.
// The installed helper has no environment-variable or CLI bypass.
#[cfg(test)]
std::thread_local! { static TEST_BITRATE: std::cell::Cell<Option<i32>> = const { std::cell::Cell::new(None) }; }
#[cfg(test)]
std::thread_local! { pub(super) static TEST_CONSTANT_QUALITY: std::cell::Cell<Option<f64>> = const { std::cell::Cell::new(None) }; }
#[cfg(test)]
std::thread_local! { static TEST_DECODE_FORMAT: std::cell::Cell<Option<u32>> = const { std::cell::Cell::new(None) }; }
#[cfg(test)]
std::thread_local! { pub(super) static TEST_LOOKAHEAD: std::cell::Cell<Option<i32>> = const { std::cell::Cell::new(None) }; }
#[cfg(test)]
pub(super) fn with_test_lookahead<T>(frames: i32, body: impl FnOnce() -> T) -> T {
    assert!((0..=32).contains(&frames));
    struct Reset(Option<i32>);
    impl Drop for Reset {
        fn drop(&mut self) {
            TEST_LOOKAHEAD.set(self.0);
        }
    }
    let _reset = Reset(TEST_LOOKAHEAD.replace(Some(frames)));
    body()
}
#[cfg(test)]
pub(super) fn with_test_decode_format<T>(format: u32, body: impl FnOnce() -> T) -> T {
    struct Reset(Option<u32>);
    impl Drop for Reset {
        fn drop(&mut self) {
            TEST_DECODE_FORMAT.set(self.0);
        }
    }
    let _reset = Reset(TEST_DECODE_FORMAT.replace(Some(format)));
    body()
}
#[cfg(test)]
pub(super) fn with_test_constant_quality<T>(quality: f64, body: impl FnOnce() -> T) -> T {
    assert!((0.0..=1.0).contains(&quality));
    struct Reset(Option<f64>);
    impl Drop for Reset {
        fn drop(&mut self) {
            TEST_CONSTANT_QUALITY.set(self.0);
        }
    }
    let _reset = Reset(TEST_CONSTANT_QUALITY.replace(Some(quality)));
    body()
}
#[cfg(test)]
pub(super) fn with_test_bitrate<T>(bitrate: i32, body: impl FnOnce() -> T) -> T {
    assert!(bitrate > 0);
    struct Reset(Option<i32>);
    impl Drop for Reset {
        fn drop(&mut self) {
            TEST_BITRATE.set(self.0);
        }
    }
    let _reset = Reset(TEST_BITRATE.replace(Some(bitrate)));
    body()
}
pub(super) fn encoding(
    message: impl Into<String>,
    detail: super::protocol::UserDetail,
) -> anyhow::Error {
    super::protocol::failure_detailed(
        crate::macos_live_lockscreen::protocol::ErrorCode::EncodingFailed,
        message,
        detail,
    )
}
fn diagnostic(mut fields: serde_json::Value) {
    fields["component"] = serde_json::json!("phonto-transcode");
    if let Ok(mut bytes) = serde_json::to_vec(&fields) {
        bytes.push(b'\n');
        let _ = std::io::stderr().lock().write_all(&bytes);
    }
}

#[derive(Clone, Copy, Debug)]
pub(super) struct FrameTiming {
    pub pts: CMTime,
    pub duration: CMTime,
}
#[derive(Default)]
struct EncodeReport {
    frames: Vec<FrameTiming>,
    reader_wait: Duration,
    submit_wait: Duration,
    interpolate_wait: Duration,
    flush_wait: Duration,
}

fn retime(pts: CMTime, origin: CMTime, duration: CMTime, edit: NormalizedEdit) -> (CMTime, CMTime) {
    unsafe {
        (
            pts.subtract(origin)
                .multiply_by_ratio(edit.speed_den, edit.speed_num),
            duration.multiply_by_ratio(edit.speed_den, edit.speed_num),
        )
    }
}

/// Track-time bounds of the selected clip.
fn selection_range(info: &SourceInfo, edit: NormalizedEdit) -> (CMTime, CMTime) {
    unsafe {
        let start = info
            .track_start_time
            .add(CMTime::new(edit.start_us, 1_000_000));
        let end = info.track_start_time.add(
            edit.end_us
                .map_or(info.duration_time, |n| CMTime::new(n, 1_000_000)),
        );
        (start, end)
    }
}

/// Submits one frame to the encoder at the given output timing.
#[allow(clippy::too_many_arguments)]
fn submit_frame(
    session: &VTCompressionSession,
    buffer: &CVPixelBuffer,
    pts: CMTime,
    duration: CMTime,
    report: &mut EncodeReport,
    last_pts: &mut Option<CMTime>,
    sink: &SampleSink,
) -> Result<()> {
    sink.check()?;
    if last_pts.is_some_and(|last| unsafe { pts.compare(last) <= 0 }) {
        return Err(encoding(
            "source video has non-monotonic frame timing",
            super::protocol::UserDetail::new(
                "backend.detail.nonmonotonic_source_frames",
                "The source frame timestamps are not strictly increasing, so the frames cannot be encoded in their original order.",
            ),
        ));
    }
    *last_pts = Some(pts);
    let index = report.frames.len();
    let mut flags = VTEncodeInfoFlags::empty();
    let submit_started = Instant::now();
    let status =
        unsafe { session.encode_frame(buffer, pts, duration, None, ptr::null_mut(), &mut flags) };
    report.submit_wait += submit_started.elapsed();
    sink.check()?;
    if status != 0 {
        bail!("VTCompressionSessionEncodeFrame failed at frame {index}: OSStatus {status}");
    }
    ensure!(
        !flags.contains(VTEncodeInfoFlags::FrameDropped),
        "encoder dropped input frame {index}"
    );
    report.frames.push(FrameTiming { pts, duration });
    Ok(())
}

/// Encodes every output slot of one kept source frame: the frame itself where
/// it sits on the grid, and interpolated frames towards `next` elsewhere.
#[allow(clippy::too_many_arguments)]
fn emit_segment(
    session: &VTCompressionSession,
    interpolator: Option<&Interpolator>,
    smooth: &SmoothPlan,
    source: &CVPixelBuffer,
    next: Option<&CVPixelBuffer>,
    segment: &Segment,
    report: &mut EncodeReport,
    last_pts: &mut Option<CMTime>,
    sink: &SampleSink,
) -> Result<()> {
    // A leading original is already complete. Feed it to compression while
    // the converter works on the in-between pictures. Both consumers borrow
    // the same immutable surface. Fractional starts must stay in grid order.
    let mut positions = segment.slots.as_slice();
    if interpolator.is_some_and(|processor| processor.original_first)
        && let Some((&(index, 0.0), remaining)) = positions.split_first()
    {
        super::analysis_control::checkpoint()?;
        let (pts, duration) = smooth.timing(index);
        submit_frame(session, source, pts, duration, report, last_pts, sink)?;
        positions = remaining;
    }
    for slots in positions.chunks(interpolator.map_or(MAX_BATCH_FRAMES, Interpolator::batch_limit))
    {
        super::analysis_control::checkpoint()?;
        sink.check()?;
        let phases: Vec<f32> = slots
            .iter()
            .filter(|(_, phase)| *phase > 0.0)
            .map(|(_, phase)| *phase)
            .collect();
        let mut interpolated = Vec::new();
        if !phases.is_empty() {
            let next = next.context("interpolation slots without a following frame")?;
            let interpolator =
                interpolator.context("interpolation slots without a frame-rate converter")?;
            let interpolate_started = Instant::now();
            interpolated = interpolator.between(source, next, &phases)?;
            report.interpolate_wait += interpolate_started.elapsed();
            // Colour tags travel with the source picture; the encoder reads
            // them from the buffers it is given.
            for frame in &interpolated {
                CVBuffer::propagate_attachments(source, frame);
            }
        }
        let mut generated = interpolated.into_iter();
        for &(index, phase) in slots {
            let (pts, duration) = smooth.timing(index);
            let interpolated = if phase > 0.0 {
                Some(
                    generated
                        .next()
                        .context("fewer interpolated frames than phases")?,
                )
            } else {
                None
            };
            // Compression retains anything it still needs. Return each owned
            // reference to its pool as soon as the submission has consumed it.
            submit_frame(
                session,
                interpolated.as_deref().unwrap_or(source),
                pts,
                duration,
                report,
                last_pts,
                sink,
            )?;
        }
    }
    Ok(())
}

/// How source frames map onto output frames.
#[derive(Clone, Copy)]
enum Cadence<'a> {
    /// Every visible frame keeps the source's own rational cadence.
    Source,
    /// The tidy plan decides which frames survive and when they play.
    Tidy(&'a TidyPlan),
    /// Kept frames sit on a constant grid with interpolated frames between.
    /// The converter is only created when some slot actually needs it.
    Smooth(&'a SmoothPlan, Option<&'a Interpolator>),
}

#[allow(clippy::too_many_arguments)]
fn encode_all(
    reader: &AVAssetReader,
    reader_output: &AVAssetReaderTrackOutput,
    session: &VTCompressionSession,
    info: &SourceInfo,
    edit: NormalizedEdit,
    cadence: Cadence<'_>,
    mut upscaler: Option<Upscaler>,
    progress: &dyn Fn(f64),
    sink: &SampleSink,
) -> Result<EncodeReport> {
    let (start, end) = selection_range(info, edit);
    let source_end = unsafe { info.track_start_time.add(info.duration_time) };
    // Decoded video samples may omit duration. Allow one following PTS beyond
    // the selection to establish its last visible interval, then stop reading
    // at that first outside sample. The output is still clipped to `end`.
    unsafe { reader.setTimeRange(CMTimeRange::new(start, source_end.subtract(start))) };
    if !unsafe { reader.startReading() } {
        bail!("AVAssetReader startReading failed: {:?}", unsafe {
            reader.error()
        });
    }
    let mut report = EncodeReport::default();
    let read_started = Instant::now();
    let mut current = unsafe { reader_output.copyNextSampleBuffer() };
    report.reader_wait += read_started.elapsed();
    let mut origin = None;
    let mut last_pts = None;
    let mut previous_duration = None;
    // With interpolation a kept frame is encoded once its successor is known;
    // the last kept frame's successor is the first one, because the output
    // loops. Only a synthesizing plan needs that first frame kept alive.
    let mut prepare = |buffer: CFRetained<CVPixelBuffer>, pts| -> Result<_> {
        match &mut upscaler {
            Some(processor) => processor.render(&buffer, pts),
            None => Ok(buffer),
        }
    };
    let mut pending: Option<(CFRetained<CVPixelBuffer>, &Segment)> = None;
    let needs_first =
        matches!(cadence, Cadence::Smooth(plan, Some(_)) if plan.needs_seam_reference());
    let mut first_kept: Option<CFRetained<CVPixelBuffer>> = None;
    let mut last_report = std::time::Instant::now();
    while let Some(sample) = current {
        super::analysis_control::checkpoint()?;
        sink.check()?;
        let pts = unsafe { sample.presentation_time_stamp() };
        let supplied = unsafe { sample.duration() };
        if !unsafe { pts.seconds() }.is_finite() {
            bail!("source frame has invalid presentation time");
        }
        // This sample was the prior frame's lookahead. Do not request a
        // second outside sample, and never submit this frame to the encoder.
        if unsafe { pts.compare(end) } >= 0 {
            break;
        }
        let read_started = Instant::now();
        let next = unsafe { reader_output.copyNextSampleBuffer() };
        report.reader_wait += read_started.elapsed();
        let duration = next
            .as_ref()
            .map(|s| unsafe { s.presentation_time_stamp() })
            .filter(|p| unsafe { p.seconds().is_finite() && p.compare(pts) > 0 })
            .map(|p| unsafe { p.subtract(pts) })
            .or_else(|| unsafe {
                (supplied.seconds().is_finite() && supplied.seconds() > 0.0).then_some(supplied)
            })
            .or_else(|| unsafe {
                // At actual EOF the inspected source span supplies the end
                // of a VFR final hold; a previous frame's interval cannot.
                (next.is_none()
                    && reader.status() == AVAssetReaderStatus::Completed
                    && source_end.compare(pts) > 0)
                    .then(|| source_end.subtract(pts))
            })
            .or(previous_duration)
            // A lone sample (or a reader that omits durations) still needs a
            // finite length; the nominal cadence is the only remaining estimate.
            .unwrap_or_else(|| unsafe { CMTime::new(1, info.nominal_fps.round().max(1.0) as i32) });
        previous_duration = Some(duration);
        let visible_start = if unsafe { pts.compare(start) } < 0 {
            start
        } else {
            pts
        };
        let sample_end = unsafe { pts.add(duration) };
        let visible_end = if unsafe { sample_end.compare(end) } > 0 {
            end
        } else {
            sample_end
        };
        let visible = unsafe { visible_end.compare(visible_start) } > 0;
        let relative_us = || {
            let relative = unsafe { pts.subtract(info.track_start_time).seconds() };
            (relative * 1_000_000.0).round() as i64
        };
        if let Cadence::Smooth(smooth, interpolator) = cadence {
            if let Some(segment) = visible.then(|| smooth.segment(relative_us())).flatten() {
                let Some(pb) = (unsafe { sample.image_buffer() }) else {
                    bail!("decoded frame has no pixel buffer");
                };
                let pb = prepare(pb, pts)?;
                if let Some((previous, previous_segment)) = pending.take() {
                    emit_segment(
                        session,
                        interpolator,
                        smooth,
                        &previous,
                        Some(&pb),
                        previous_segment,
                        &mut report,
                        &mut last_pts,
                        sink,
                    )?;
                }
                if needs_first && first_kept.is_none() {
                    first_kept = Some(pb.clone());
                }
                pending = Some((pb, segment));
            }
        } else {
            // With a tidy plan, the plan decides which frames survive and when
            // they play; without one every visible frame keeps the source's own
            // rational cadence. Converting every 1/24s interval to a microsecond
            // float approximation prevents some VT encoders from recognizing the
            // requested temporal layers, so plain retiming stays rational.
            let timing = if visible {
                match cadence {
                    Cadence::Tidy(plan) => plan.timing(relative_us()),
                    _ => {
                        let base = *origin.get_or_insert(visible_start);
                        Some(retime(
                            visible_start,
                            base,
                            unsafe { visible_end.subtract(visible_start) },
                            edit,
                        ))
                    }
                }
            } else {
                None
            };
            if let Some((mapped_pts, mapped_duration)) = timing {
                let Some(pb) = (unsafe { sample.image_buffer() }) else {
                    bail!("decoded frame has no pixel buffer");
                };
                let pb = prepare(pb, pts)?;
                submit_frame(
                    session,
                    &pb,
                    mapped_pts,
                    mapped_duration,
                    &mut report,
                    &mut last_pts,
                    sink,
                )?;
            }
        }
        if visible && last_report.elapsed() >= std::time::Duration::from_millis(250) {
            progress(
                unsafe { visible_end.subtract(start).seconds() / end.subtract(start).seconds() }
                    .clamp(0.0, 1.0),
            );
            last_report = std::time::Instant::now();
        }
        current = next;
    }
    if unsafe { reader.status() } == AVAssetReaderStatus::Failed {
        bail!("AVAssetReader failed: {:?}", unsafe { reader.error() });
    }
    if unsafe { reader.status() } == AVAssetReaderStatus::Reading {
        unsafe { reader.cancelReading() };
    }
    // The seam refers to already scaled pictures. Release the native model,
    // per-tile temporal references and decoder lookahead before rendering it.
    drop(upscaler);
    if let (Some((previous, segment)), Cadence::Smooth(smooth, interpolator)) =
        (pending.take(), cadence)
    {
        // The tail interpolates back to the first kept frame (loop seam).
        emit_segment(
            session,
            interpolator,
            smooth,
            &previous,
            first_kept.as_deref(),
            segment,
            &mut report,
            &mut last_pts,
            sink,
        )?;
    }
    drop(first_kept);
    if report.frames.len() < 2 {
        return Err(encoding(
            "clip contains fewer than two video frames; choose a longer time range",
            super::protocol::UserDetail::new(
                "backend.detail.selection_too_few_frames",
                "The selection contains fewer than two frames. Extend the selection.",
            ),
        ));
    }
    let flush_started = Instant::now();
    let status = unsafe { session.complete_frames(kCMTimeInvalid) };
    report.flush_wait = flush_started.elapsed();
    if status != 0 {
        bail!("VTCompressionSessionCompleteFrames failed: OSStatus {status}");
    }
    progress(1.0);
    Ok(report)
}

pub(super) fn validate_frame_timings(
    expected: &[FrameTiming],
    actual: &[FrameTiming],
) -> Result<()> {
    ensure!(
        expected.len() == actual.len(),
        "encoder frame count mismatch: submitted {}, received {}",
        expected.len(),
        actual.len()
    );
    for (index, (input, output)) in expected.iter().zip(actual).enumerate() {
        ensure!(
            unsafe { output.pts.seconds() }.is_finite()
                && unsafe { output.duration.seconds() }.is_finite(),
            "encoded frame {index} has invalid timing"
        );
        ensure!(
            unsafe { output.duration.seconds() } > 0.0,
            "encoded frame {index} has no positive duration"
        );
        ensure!(
            unsafe { input.pts.compare(output.pts) } == 0,
            "encoder changed PTS for frame {index}"
        );
        ensure!(
            unsafe { input.duration.compare(output.duration) } == 0,
            "encoder changed duration for frame {index}"
        );
    }
    Ok(())
}

#[derive(Debug)]
pub(super) struct TranscodeReport {
    pub seconds: f64,
    pub frames: usize,
    pub short_ledger: Vec<FrameTiming>,
    pub output: OutputPlan,
    pub tidy: Option<TidyOutcome>,
}

fn encode_progress_fraction(tidied: bool, retry: bool, fraction: f64) -> f64 {
    // Keep most of the bar available for the normal single pass. An unusual
    // retry uses the remaining space. The caller suppresses regressions.
    let fraction = if retry {
        0.93 + 0.06 * fraction
    } else {
        0.93 * fraction
    };
    if tidied {
        0.3 + 0.7 * fraction
    } else {
        fraction
    }
}

struct PreparationProgress {
    last: Instant,
}
impl PreparationProgress {
    fn take(&mut self, now: Instant, fraction: f64) -> Option<f64> {
        if now.duration_since(self.last) >= Duration::from_millis(250) || fraction >= 1.0 {
            self.last = now;
            Some(fraction.clamp(0.0, 1.0) * 0.3)
        } else {
            None
        }
    }
}

/// Encodes the edited clip into `output`. With `edit.tidy` the clip is first
/// sampled to verify repeated pictures while retaining their original
/// timing. For eligible hardware the private layer trial selects the initial
/// session. The same frame count, quality and timing checks apply to retries.
#[cfg(test)]
pub(super) fn transcode_edited(
    input: &Path,
    output: &Path,
    edit: NormalizedEdit,
    progress: &dyn Fn(f64),
) -> Result<TranscodeReport> {
    let inspected = super::source::inspect(input)?;
    transcode_inspected(&inspected, output, edit, progress)
}

pub(super) fn transcode_inspected(
    inspected: &InspectedSource,
    output: &Path,
    edit: NormalizedEdit,
    progress: &dyn Fn(f64),
) -> Result<TranscodeReport> {
    inspected.verify()?;
    let _pressure = super::memory_pressure::Monitor::start();
    let preparation_started = Instant::now();
    let mut dense_texture = false;
    let plan = if edit.tidy {
        // Share this inspected input with the analysis pass; re-probing the
        // same track here used to scan its compressed samples twice.
        let analysis_input = inspected.open_input()?;
        let info = &inspected.info;
        let (start, end) = selection_range(info, edit);
        let range = unsafe { CMTimeRange::new(start, end.subtract(start)) };
        let mut preparation_progress = PreparationProgress {
            last: Instant::now(),
        };
        let assess_texture =
            edit.interpolate_fps.is_some() && trial::candidate(info, edit).is_some();
        let samples = frames::scan(
            analysis_input,
            Some(range),
            true,
            assess_texture.then_some(&mut dense_texture),
            &mut |fraction| {
                if let Some(fraction) = preparation_progress.take(Instant::now(), fraction) {
                    progress(fraction);
                }
            },
        )?;
        progress(0.3);
        let plan = frames::tidy_plan(
            &samples.times,
            &samples.signatures,
            info.nominal_fps,
            edit.speed(),
            edit.start()..edit.end(info.duration_seconds),
            &samples.exact_repeats,
        );
        diagnostic(serde_json::json!({
            "event": "tidy",
            "preserve_encoder_order":dense_texture,
            "source_frames": samples.times.len(),
            "kept_frames": plan.kept,
            "dropped_frames": plan.dropped,
            "output_fps": plan.output_fps,
            "output_seconds": plan.output_seconds,
            "preparation_ms": preparation_started.elapsed().as_secs_f64() * 1000.0
        }));
        Some(plan)
    } else {
        None
    };
    let mut generated_count = 0;
    let smooth = match (&plan, edit.interpolate_fps) {
        (Some(plan), Some(rate)) => {
            let smooth = frames::smooth_plan(plan, rate);
            generated_count = smooth.synthesized_frames();
            diagnostic(serde_json::json!({
                "event": "interpolate",
                "rate": smooth.rate,
                "output_frames": smooth.frames,
                "synthesized_frames": generated_count
            }));
            #[cfg(test)]
            if std::env::var_os("PHONTO_TEST_PLAN_JSON").is_some() {
                diagnostic(
                    serde_json::json!({"event":"original_slots", "slots":smooth.original_slots()}),
                );
            }
            Some(smooth)
        }
        _ => None,
    };
    inspected.verify()?;
    super::analysis_control::checkpoint()?;
    let synthesize = generated_count != 0;
    let (first_mode, mut prepared) =
        trial::prepare(&inspected.info, edit, output, dense_texture, synthesize);
    let high_water = std::cell::Cell::new(0.0_f64);
    let mut attempt = |compatibility: bool, retry: bool| {
        inspected.verify()?;
        let result = encode_once(
            inspected,
            output,
            edit,
            &|fraction| {
                let value = encode_progress_fraction(plan.is_some(), retry, fraction);
                if value > high_water.get() {
                    high_water.set(value);
                    progress(value);
                }
            },
            compatibility,
            plan.as_ref(),
            Conversion {
                smooth: smooth.as_ref(),
                synthesize,
                prepared: prepared.take(),
            },
        );
        inspected.verify()?;
        result
    };
    super::analysis_control::checkpoint()?;
    let result = attempt(first_mode, false);
    super::analysis_control::checkpoint()?;
    let encoded = match result {
        Ok(pass) if trial::layered(&pass.layers) => pass,
        Err(error) if !first_mode => return Err(error),
        _ => {
            diagnostic(serde_json::json!({"event":"retry",
                "reason":"primary encoder did not produce a usable temporal stream",
                "mode":if first_mode {"offline"} else {"real_time"}}));
            let next = attempt(!first_mode, true)?;
            if first_mode && !trial::layered(&next.layers) {
                // If the compatibility session failed transiently, retain the
                // original complete offline -> compatibility recovery route.
                attempt(true, true)?
            } else {
                next
            }
        }
    };
    inspected.info.quality.verify_hdr(output)?;
    progress(1.0);
    inspected.verify()?;
    Ok(TranscodeReport {
        seconds: encoded.seconds,
        frames: encoded.frames,
        short_ledger: encoded.short_ledger,
        output: encoded.output,
        tidy: plan.as_ref().map(|plan| {
            let mut outcome = plan.outcome();
            if let Some(smooth) = &smooth {
                outcome.output_fps = f64::from(smooth.rate);
                outcome.output_seconds = smooth.frames as f64 / f64::from(smooth.rate);
                outcome.interpolated_fps = Some(smooth.rate);
                outcome.synthesized_frames = Some(generated_count);
            }
            outcome
        }),
    })
}

fn duration_seconds(frames: &[FrameTiming]) -> Result<f64> {
    let last = frames.last().context("empty frame ledger")?;
    let seconds = unsafe { last.pts.add(last.duration).seconds() };
    ensure!(
        seconds.is_finite() && seconds > 0.0,
        "invalid output length"
    );
    Ok(seconds)
}

struct EncodedPass {
    seconds: f64,
    output: OutputPlan,
    frames: usize,
    short_ledger: Vec<FrameTiming>,
    layers: super::media::LayerReport,
}

struct Conversion<'a> {
    smooth: Option<&'a SmoothPlan>,
    synthesize: bool,
    prepared: Option<Interpolator>,
}

fn encode_once(
    inspected: &InspectedSource,
    output: &Path,
    edit: NormalizedEdit,
    progress: &dyn Fn(f64),
    real_time: bool,
    plan: Option<&TidyPlan>,
    conversion: Conversion<'_>,
) -> Result<EncodedPass> {
    let started = Instant::now();
    // This is a staging file, never the source or installed managed wallpaper.
    let _ = std::fs::remove_file(output);
    if let Some(parent) = output.parent() {
        std::fs::create_dir_all(parent)?;
    }
    let open_started = Instant::now();
    let Conversion {
        smooth,
        synthesize,
        prepared,
    } = conversion;
    let mode = edit.output.super_resolution;
    let decode = || {
        if mode.temporal() || (mode == SuperResolution::Off && synthesize) {
            inspected.open_input_as(kCVPixelFormatType_64RGBAHalf)
        } else {
            inspected.open_input()
        }
    };
    #[cfg(test)]
    let opened = match TEST_DECODE_FORMAT.get() {
        Some(format) => inspected.open_input_as(format),
        None => decode(),
    };
    #[cfg(not(test))]
    let opened = decode();
    let VideoInput {
        info,
        reader,
        track_output: reader_output,
    } = opened?;
    let source_fps = info.nominal_fps;
    let open_elapsed = open_started.elapsed();
    // The session is configured for the cadence it will actually receive.
    let output_fps = smooth
        .map(|smooth| f64::from(smooth.rate))
        .or_else(|| plan.map(|plan| plan.output_fps))
        .unwrap_or(source_fps * edit.speed());
    let output_plan = OutputPlan::new(&info, edit.output, output_fps)?;
    let (width, height, bitrate) = (
        output_plan.width,
        output_plan.height,
        output_plan.bitrate_bps,
    );
    #[cfg(test)]
    let bitrate = TEST_BITRATE.get().unwrap_or(bitrate);
    let (sink, writer) = SampleSink::start(output, output_plan.transform(&info))?;
    let sink_ptr = (&*sink as *const SampleSink) as *mut c_void;
    let session_started = Instant::now();
    let session = create_session(
        width,
        height,
        output_fps,
        sink_ptr,
        real_time,
        bitrate,
        &info.quality,
    )?;
    if info.quality.hdr_format().is_some() {
        // Only unchanged pictures may carry original per-frame metadata.
        let passthrough = mode == SuperResolution::Off && !synthesize;
        let accepted = super::encoder::request_dynamic_hdr(&session.0, passthrough);
        diagnostic(
            serde_json::json!({"event":"hdr_policy","preserve_input":passthrough,"accepted":accepted}),
        );
    }
    let upscaler = Upscaler::new(&info, output_plan, mode, synthesize)?;
    let warmed = prepared.is_some();
    let interpolator = match prepared {
        Some(value) => Some(value),
        None => synthesize
            .then(|| Interpolator::new(width, height, &info.quality))
            .transpose()?,
    };
    if let Some(processor) = &interpolator {
        diagnostic(
            serde_json::json!({"event":"memory_plan","overlapped_setup":warmed,"original_first":processor.original_first,
            "destination_limit":processor.batch_limit()}),
        );
    }
    let encoder = encoder_diagnostic(&session.0);
    let session_elapsed = session_started.elapsed();
    diagnostic(
        serde_json::json!({"event":"encoder","hardware_encoder":encoder["hardware_encoder"],
        "encoder_id":encoder["encoder_id"],"copy_sample_data":copy_sample_data(),"width":width,"height":height,
        "session_average_bitrate":encoder["session_average_bitrate"],
        "session_constant_quality":encoder["session_constant_quality"],"session_lookahead":encoder["session_lookahead"],
        "output_nominal_fps":output_fps,"interpolate_fps":smooth.map(|smooth| smooth.rate),
        "super_resolution":mode,"quality":edit.output.quality,"target_bitrate":bitrate,"real_time":real_time}),
    );
    let encode_started = Instant::now();
    let encoding_result = encode_all(
        &reader,
        &reader_output,
        &session.0,
        &info,
        edit,
        match (plan, smooth) {
            (_, Some(smooth)) => Cadence::Smooth(smooth, interpolator.as_ref()),
            (Some(plan), None) => Cadence::Tidy(plan),
            (None, None) => Cadence::Source,
        },
        upscaler,
        progress,
        &sink,
    );
    let encode_elapsed = encode_started.elapsed();
    drop(interpolator);
    drop(reader_output);
    drop(reader);
    // End all native callback production before closing input or dropping sink.
    drop(session);
    let writer_finish_started = Instant::now();
    let writing_result = writer.finish();
    let writer_finish_wait = writer_finish_started.elapsed();
    let report = encoding_result.map_err(|error| match &writing_result {
        Err(writer_error) => error.context(format!("staging writer also failed: {writer_error:#}")),
        Ok(_) => error,
    })?;
    sink.validate_callbacks()?;
    let written = writing_result?;
    let integrity_started = Instant::now();
    validate_frame_timings(&report.frames, &written.frames)?;
    let integrity_elapsed = integrity_started.elapsed();
    let (peak_samples, peak_bytes) = sink.peaks();
    let first = report.frames.first().context("no submitted video frames")?;
    let last = report.frames.last().unwrap();
    diagnostic(
        serde_json::json!({"event":"complete","real_time":real_time,"hardware_encoder":encoder["hardware_encoder"],"encoder_id":encoder["encoder_id"],
        "copy_sample_data":copy_sample_data(),"open_ms":open_elapsed.as_secs_f64()*1000.0,
        "session_setup_ms":session_elapsed.as_secs_f64()*1000.0,"integrity_check_ms":integrity_elapsed.as_secs_f64()*1000.0,
        "encode_stage_ms":encode_elapsed.as_secs_f64()*1000.0,"reader_wait_ms":report.reader_wait.as_secs_f64()*1000.0,
        "encode_submit_wait_ms":report.submit_wait.as_secs_f64()*1000.0,"interpolate_wait_ms":report.interpolate_wait.as_secs_f64()*1000.0,
        "encode_flush_wait_ms":report.flush_wait.as_secs_f64()*1000.0,
        "mux_ms":written.work.as_secs_f64()*1000.0,"mux_overlaps_encode":true,
        "writer_finish_wait_ms":writer_finish_wait.as_secs_f64()*1000.0,
        "writer_peak_samples":peak_samples,"writer_peak_bytes":peak_bytes,
        "total_ms":started.elapsed().as_secs_f64()*1000.0,
        "input_frames":report.frames.len(),"encoded_frames":written.frames.len(),"written_frames":written.frames.len(),
        "first_pts_seconds":unsafe {first.pts.seconds()},"end_seconds":unsafe {last.pts.add(last.duration).seconds()},
        "output_bytes":std::fs::metadata(output)?.len()}),
    );
    Ok(EncodedPass {
        seconds: duration_seconds(&report.frames)?,
        output: output_plan,
        frames: written.frames.len(),
        // Move the existing ledger for short previews. Long imports release
        // their timing allocation here and never expand it into JSON.
        short_ledger: if report.frames.len() <= 4096 {
            report.frames
        } else {
            Vec::new()
        },
        layers: written.layers,
    })
}

#[cfg(test)]
mod timing_tests {
    use super::{Duration, Instant, PreparationProgress};
    #[test]
    fn preparation_progress_is_throttled_and_keeps_the_final_boundary() {
        let start = Instant::now();
        let mut progress = PreparationProgress { last: start };
        for (milliseconds, fraction) in [(0, 0.0), (100, 0.1), (249, 0.4)] {
            assert!(
                progress
                    .take(start + Duration::from_millis(milliseconds), fraction)
                    .is_none()
            );
        }
        assert_eq!(
            progress.take(start + Duration::from_millis(250), 0.5),
            Some(0.15)
        );
        assert_eq!(
            progress.take(start + Duration::from_millis(499), 0.75),
            None,
            "a published update starts a fresh throttle interval"
        );
        let next = progress
            .take(start + Duration::from_millis(500), 0.75)
            .unwrap();
        assert!((next - 0.225).abs() < f64::EPSILON);
        assert_eq!(
            progress.take(start + Duration::from_millis(501), 1.0),
            Some(0.3)
        );
    }

    use super::temporal_rates;
    #[test]
    fn retry_progress_is_monotonic_and_reserves_completion() {
        for tidied in [false, true] {
            let mut previous = if tidied { 0.3 } else { 0.0 };
            for real_time in [false, true] {
                for fraction in [0.0, 0.25, 0.5, 0.75, 1.0] {
                    let reported = super::encode_progress_fraction(tidied, real_time, fraction);
                    assert!(
                        reported >= previous,
                        "encoding progress regressed from {previous} to {reported}"
                    );
                    assert!(
                        reported < 1.0,
                        "encoding progress completed before the final attempt was accepted"
                    );
                    previous = reported;
                }
            }
        }
    }

    #[test]
    fn fixed_quality_targets_ignore_pixels_and_cadence_except_for_extreme_eligibility() {
        use super::{EncodingQuality::*, target_bitrate};
        for (w, h) in [
            (640, 360),
            (1920, 1080),
            (3840, 2160),
            (2160, 3840),
            (7680, 4320),
        ] {
            for fps in [23.976, 60., 120., 240_000. / 1001., 240., 480.] {
                for (q, mbps) in [(Standard, 30), (High, 60), (Ultra, 120)] {
                    assert_eq!(target_bitrate(w, h, fps, q).unwrap(), mbps * 1_000_000);
                }
                let extreme = target_bitrate(w, h, fps, Extreme);
                if w.max(h) == 3840 && fps == 240. {
                    assert_eq!(extreme.unwrap(), 160_000_000);
                } else {
                    assert!(extreme.is_err());
                }
            }
        }
        for fps in [240_f32.next_up(), 240_f32.next_down()] {
            assert_eq!(
                target_bitrate(3840, 2160, f64::from(fps), Extreme).unwrap(),
                160_000_000
            );
        }
        for (w, h) in [(3840, 2158), (4096, 2160), (7680, 1080)] {
            assert!(target_bitrate(w, h, 240., Extreme).is_err());
        }
        for fps in [0.0, -1.0, f64::NAN, f64::INFINITY, f64::MAX] {
            assert!(target_bitrate(3840, 2160, fps, Standard).is_err());
        }
        for (w, h) in [(0, 2160), (3840, -1), (i32::MAX, i32::MAX)] {
            assert!(target_bitrate(w, h, 240.0, Standard).is_err());
        }
    }
    #[test]
    fn retiming_preserves_exact_fractional_frame_intervals() {
        use objc2_core_media::CMTime;
        let edit = crate::macos_live_lockscreen::edit::NormalizedEdit {
            output: Default::default(),
            start_us: 1_250_000,
            end_us: Some(4_750_000),
            speed_num: 1,
            speed_den: 2,
            tidy: false,
            interpolate_fps: None,
        };
        let (pts, duration) = super::retime(
            unsafe { CMTime::new(31, 24) },
            unsafe { CMTime::new(1_250_000, 1_000_000) },
            unsafe { CMTime::new(1, 24) },
            edit,
        );
        assert_eq!(unsafe { pts.compare(CMTime::new(1, 12)) }, 0);
        assert_eq!(unsafe { duration.compare(CMTime::new(1, 12)) }, 0);
    }
    #[test]
    fn source_cadence_controls_the_temporal_base_rate() {
        assert_eq!(
            temporal_rates(24000.0 / 1001.0).unwrap(),
            (12000.0 / 1001.0, 48)
        );
        assert_eq!(temporal_rates(30.0).unwrap(), (15.0, 60));
        assert_eq!(temporal_rates(60.0).unwrap(), (30.0, 120));
    }
    #[test]
    fn missing_or_invalid_source_cadence_is_not_silently_replaced() {
        for fps in [
            0.0,
            -24.0,
            f64::NAN,
            f64::INFINITY,
            f64::NEG_INFINITY,
            f64::MAX,
        ] {
            assert!(temporal_rates(fps).is_err());
        }
    }
}

#[cfg(test)]
mod integrity_tests {
    use super::*;
    fn frame(value: i64, scale: i32) -> FrameTiming {
        FrameTiming {
            pts: unsafe { CMTime::new(value, scale) },
            duration: unsafe { CMTime::new(1, 120) },
        }
    }
    #[test]
    fn encoded_frame_count_and_timing_must_match_submitted_frames() {
        let expected = [frame(0, 120), frame(1, 120)];
        validate_frame_timings(&expected, &[frame(0, 120), frame(25, 3000)]).unwrap();
        assert!(validate_frame_timings(&expected, &expected[..1]).is_err());
        assert!(validate_frame_timings(&expected, &[frame(0, 120), frame(2, 120)]).is_err());
        let mut changed = expected;
        changed[1].duration = unsafe { CMTime::new(1, 60) };
        assert!(validate_frame_timings(&expected, &changed).is_err());
        changed[1].duration = unsafe { kCMTimeInvalid };
        assert!(validate_frame_timings(&expected, &changed).is_err());
    }
}
