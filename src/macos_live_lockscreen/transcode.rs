//! HEVC Main10 transcoder for live lock-screen video.
//!
//! Drives `VTCompressionSession` directly because `AVAssetWriter`'s
//! `outputSettings` dictionary does not expose the temporal sub-layer
//! property keys. The encoded `CMSampleBuffer`s are then appended to an
//! `AVAssetWriter` configured for pass-through.

use std::ffi::c_void;
use std::io::Write;
use std::path::Path;
use std::ptr::{self, NonNull};
use std::sync::{
    Mutex,
    atomic::{AtomicUsize, Ordering},
};
use std::time::{Duration, Instant};

use super::{
    edit::NormalizedEdit,
    frames::{self, Segment, SmoothPlan, TidyOutcome, TidyPlan},
    interpolate::{Interpolator, MAX_BATCH_FRAMES},
    source::{self, SourceInfo, VideoInput, copy_sample_data, open_input, open_input_as},
};
use anyhow::{Context, Result, anyhow, bail, ensure};
use objc2::rc::Retained;
use objc2_av_foundation::{
    AVAssetReader, AVAssetReaderStatus, AVAssetReaderTrackOutput, AVAssetWriter,
    AVAssetWriterInput, AVAssetWriterStatus, AVFileTypeQuickTimeMovie, AVMediaTypeVideo,
};
use objc2_core_foundation::{
    CFBoolean, CFNumber, CFNumberType, CFRetained, CFString, CFType, CGAffineTransform,
    kCFBooleanFalse, kCFBooleanTrue,
};
use objc2_core_media::{
    CMSampleBuffer, CMTime, CMTimeRange, kCMTimeInvalid, kCMVideoCodecType_HEVC,
};
use objc2_core_video::{CVBuffer, CVPixelBuffer, kCVPixelFormatType_64RGBAHalf};
use objc2_foundation::{NSString, NSURL};
use objc2_video_toolbox::{
    VTCompressionSession, VTEncodeInfoFlags, VTSessionCopyProperty, VTSessionSetProperty,
    kVTCompressionPropertyKey_AllowFrameReordering, kVTCompressionPropertyKey_AverageBitRate,
    kVTCompressionPropertyKey_BaseLayerFrameRate, kVTCompressionPropertyKey_EncoderID,
    kVTCompressionPropertyKey_ExpectedFrameRate, kVTCompressionPropertyKey_MaxKeyFrameInterval,
    kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, kVTCompressionPropertyKey_ProfileLevel,
    kVTCompressionPropertyKey_RealTime,
    kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder,
    kVTProfileLevel_HEVC_Main10_AutoLevel,
};

/// A quality floor per encoded pixel, shared by all import modes. Do not
/// divide the 4K budget down for tidied clips: their fine detail still needs
/// room even when the number of distinct frames is lower.
pub(super) fn target_bitrate(width: i32, height: i32, output_fps: f64) -> Result<i32> {
    ensure!(width > 0 && height > 0, "invalid encoding dimensions");
    ensure!(
        output_fps.is_finite() && output_fps > 0.0,
        "invalid output frame rate"
    );
    let pixels = f64::from(width) * f64::from(height);
    let bitrate = (60_000_000.0 * pixels / (3840.0 * 2160.0) * (output_fps / 240.0).max(1.0))
        .max(15_000_000.0)
        .round();
    ensure!(
        bitrate.is_finite() && bitrate <= f64::from(i32::MAX),
        "encoding bitrate exceeds supported range"
    );
    Ok(bitrate as i32)
}

// Only diagnostic tests can override the quality budget, on their own thread.
// The installed helper has no environment-variable or CLI bypass.
#[cfg(test)]
std::thread_local! { static TEST_BITRATE: std::cell::Cell<Option<i32>> = const { std::cell::Cell::new(None) }; }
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
const MAX_KEYFRAME_INTERVAL_SECS: f64 = 2.0;
const TEMPORAL_LAYER_COUNT: i32 = 2;

fn encoding(message: impl Into<String>, detail: super::protocol::UserDetail) -> anyhow::Error {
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
struct FrameTiming {
    pts: CMTime,
    duration: CMTime,
}
#[derive(Default)]
struct EncodeReport {
    frames: Vec<FrameTiming>,
    reader_wait: Duration,
    submit_wait: Duration,
    interpolate_wait: Duration,
    flush_wait: Duration,
}

struct SampleSink {
    samples: Mutex<Vec<CFRetained<CMSampleBuffer>>>,
    first_error: Mutex<i32>,
    dropped: AtomicUsize,
    empty_success: AtomicUsize,
}

unsafe extern "C-unwind" fn output_callback(
    refcon: *mut c_void,
    _src_refcon: *mut c_void,
    status: i32,
    flags: VTEncodeInfoFlags,
    sample: *mut CMSampleBuffer,
) {
    if refcon.is_null() {
        return;
    }
    let sink = unsafe { &*(refcon as *const SampleSink) };
    if flags.contains(VTEncodeInfoFlags::FrameDropped) {
        sink.dropped.fetch_add(1, Ordering::Relaxed);
    }
    if status != 0 {
        let mut fe = sink.first_error.lock().unwrap();
        if *fe == 0 {
            *fe = status;
        }
        return;
    }
    if let Some(nn) = NonNull::new(sample) {
        // VT drops its reference once we return; retain for the writer pass.
        let retained: CFRetained<CMSampleBuffer> = unsafe { CFRetained::retain(nn) };
        sink.samples.lock().unwrap().push(retained);
    } else {
        sink.empty_success.fetch_add(1, Ordering::Relaxed);
    }
}

fn cfnum_i32(v: i32) -> CFRetained<CFNumber> {
    unsafe {
        CFNumber::new(
            None,
            CFNumberType::SInt32Type,
            &v as *const i32 as *const c_void,
        )
        .expect("CFNumberCreate i32")
    }
}

fn cfnum_f64(v: f64) -> CFRetained<CFNumber> {
    unsafe {
        CFNumber::new(
            None,
            CFNumberType::Float64Type,
            &v as *const f64 as *const c_void,
        )
        .expect("CFNumberCreate f64")
    }
}

fn vt_set(session: &CFType, key: &CFString, value: &CFType, name: &str) -> Result<()> {
    let st = unsafe { VTSessionSetProperty(session, key, Some(value)) };
    if st != 0 {
        bail!("VTSessionSetProperty({name}) failed: OSStatus {st}");
    }
    Ok(())
}

fn create_session(
    width: i32,
    height: i32,
    source_fps: f64,
    sink_ptr: *mut c_void,
    real_time: bool,
    bitrate: i32,
) -> Result<CFRetained<VTCompressionSession>> {
    let mut raw: *mut VTCompressionSession = ptr::null_mut();
    let st = unsafe {
        VTCompressionSession::create(
            None,
            width,
            height,
            kCMVideoCodecType_HEVC,
            None,
            None,
            None,
            Some(output_callback),
            sink_ptr,
            NonNull::new(&mut raw as *mut _).unwrap(),
        )
    };
    if st != 0 || raw.is_null() {
        return Err(encoding(
            format!("VTCompressionSessionCreate failed: OSStatus {st}"),
            super::protocol::UserDetail::new("backend.detail.encoder_session_failed", format!("The system video encoding session could not be created (OSStatus {st}). Try again; if it still fails, try another video.")).argument("status", st),
        ));
    }
    let session = unsafe { CFRetained::from_raw(NonNull::new(raw).unwrap()) };
    configure_session(&session, source_fps, real_time, bitrate)?;
    Ok(session)
}

fn copied_session_property(
    session: &VTCompressionSession,
    key: &CFString,
) -> Option<CFRetained<CFType>> {
    let mut raw: *const CFType = std::ptr::null();
    let status = unsafe {
        VTSessionCopyProperty(session, key, None, (&mut raw as *mut *const CFType).cast())
    };
    if status != 0 {
        return None;
    }
    NonNull::new(raw.cast_mut()).map(|pointer| unsafe { CFRetained::from_raw(pointer) })
}

fn encoder_diagnostic(session: &VTCompressionSession) -> serde_json::Value {
    let hardware = unsafe {
        copied_session_property(
            session,
            kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder,
        )
    }
    .and_then(|value| value.downcast::<CFBoolean>().ok())
    .map(|value| value.value());
    let encoder_id =
        unsafe { copied_session_property(session, kVTCompressionPropertyKey_EncoderID) }
            .and_then(|value| value.downcast::<CFString>().ok())
            .map(|value| value.to_string());
    serde_json::json!({"hardware_encoder":hardware,"encoder_id":encoder_id})
}

fn temporal_rates(source_fps: f64) -> Result<(f64, i32)> {
    if !source_fps.is_finite()
        || source_fps <= 0.0
        || source_fps * MAX_KEYFRAME_INTERVAL_SECS > f64::from(i32::MAX)
    {
        bail!(
            "source video has no usable nominal frame rate; cannot configure temporal layers safely"
        );
    }
    Ok((
        source_fps / f64::from(TEMPORAL_LAYER_COUNT),
        (source_fps * MAX_KEYFRAME_INTERVAL_SECS).ceil() as i32,
    ))
}

fn configure_session(
    session: &VTCompressionSession,
    source_fps: f64,
    real_time: bool,
    bitrate: i32,
) -> Result<()> {
    let (base_fps, keyframe_interval) = temporal_rates(source_fps)?;
    let s: &CFType = session;
    unsafe {
        let profile_level: &CFType = kVTProfileLevel_HEVC_Main10_AutoLevel;
        vt_set(
            s,
            kVTCompressionPropertyKey_ProfileLevel,
            profile_level,
            "ProfileLevel",
        )?;

        let avg = cfnum_i32(bitrate);
        vt_set(
            s,
            kVTCompressionPropertyKey_AverageBitRate,
            &avg,
            "AverageBitRate",
        )?;

        let fps = cfnum_f64(source_fps);
        vt_set(
            s,
            kVTCompressionPropertyKey_ExpectedFrameRate,
            &fps,
            "ExpectedFrameRate",
        )?;

        let kfi = cfnum_i32(keyframe_interval);
        vt_set(
            s,
            kVTCompressionPropertyKey_MaxKeyFrameInterval,
            &kfi,
            "MaxKeyFrameInterval",
        )?;

        let kfid = cfnum_f64(MAX_KEYFRAME_INTERVAL_SECS);
        vt_set(
            s,
            kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration,
            &kfid,
            "MaxKeyFrameIntervalDuration",
        )?;

        let false_val: &CFType = kCFBooleanFalse.context("kCFBooleanFalse")?;
        let true_val: &CFType = kCFBooleanTrue.context("kCFBooleanTrue")?;
        // The offline pipeline gives the best quality but, for some inputs,
        // ignores the temporal-layer request; the real-time pipeline honours it.
        vt_set(
            s,
            kVTCompressionPropertyKey_RealTime,
            if real_time { true_val } else { false_val },
            "RealTime",
        )?;
        vt_set(
            s,
            kVTCompressionPropertyKey_AllowFrameReordering,
            false_val,
            "AllowFrameReordering",
        )?;

        // Two temporal sub-layers in the VPS (`vps_max_sub_layers_minus1 = 1`).
        // The lock-screen player needs this shape to re-arm across lock cycles.
        let ntl_key = CFString::from_str("NumberOfTemporalLayers");
        let ntl_val = cfnum_i32(TEMPORAL_LAYER_COUNT);
        let st = VTSessionSetProperty(s, &ntl_key, Some(&ntl_val));
        if st != 0 {
            bail!("NumberOfTemporalLayers failed: OSStatus {st}");
        }
        // Preserve input timestamps and split the actual source cadence. A
        // fixed 30fps base layer absorbs every frame of a 24/30fps source,
        // leaving the second temporal layer unused despite a two-layer VPS.
        let blfr = cfnum_f64(base_fps);
        vt_set(
            s,
            kVTCompressionPropertyKey_BaseLayerFrameRate,
            &blfr,
            "BaseLayerFrameRate",
        )?;
    }
    Ok(())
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
fn submit_frame(
    session: &VTCompressionSession,
    buffer: &CVPixelBuffer,
    pts: CMTime,
    duration: CMTime,
    report: &mut EncodeReport,
    last_pts: &mut Option<CMTime>,
) -> Result<()> {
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
) -> Result<()> {
    for slots in segment.slots.chunks(MAX_BATCH_FRAMES) {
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
        let mut generated = interpolated.iter();
        for &(index, phase) in slots {
            let (pts, duration) = smooth.timing(index);
            let buffer: &CVPixelBuffer = if phase > 0.0 {
                generated
                    .next()
                    .context("fewer interpolated frames than phases")?
            } else {
                source
            };
            submit_frame(session, buffer, pts, duration, report, last_pts)?;
        }
        // The batch's owned destination buffers are released here, before the
        // next conversion request; phases and output timestamps are unchanged.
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

fn encode_all(
    reader: &AVAssetReader,
    reader_output: &AVAssetReaderTrackOutput,
    session: &VTCompressionSession,
    info: &SourceInfo,
    edit: NormalizedEdit,
    cadence: Cadence<'_>,
    progress: &dyn Fn(f64),
) -> Result<EncodeReport> {
    let (start, end) = selection_range(info, edit);
    unsafe { reader.setTimeRange(CMTimeRange::new(start, end.subtract(start))) };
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
    let mut pending: Option<(CFRetained<CVPixelBuffer>, &Segment)> = None;
    let mut first_kept: Option<CFRetained<CVPixelBuffer>> = None;
    let mut last_report = std::time::Instant::now();
    while let Some(sample) = current {
        let read_started = Instant::now();
        let next = unsafe { reader_output.copyNextSampleBuffer() };
        report.reader_wait += read_started.elapsed();
        let pts = unsafe { sample.presentation_time_stamp() };
        let supplied = unsafe { sample.duration() };
        if !unsafe { pts.seconds() }.is_finite() {
            bail!("source frame has invalid presentation time");
        }
        let duration = next
            .as_ref()
            .map(|s| unsafe { s.presentation_time_stamp() })
            .filter(|p| unsafe { p.seconds().is_finite() && p.compare(pts) > 0 })
            .map(|p| unsafe { p.subtract(pts) })
            .or_else(|| unsafe {
                (supplied.seconds().is_finite() && supplied.seconds() > 0.0).then_some(supplied)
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
                    )?;
                }
                if first_kept.is_none() && interpolator.is_some() {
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
                submit_frame(
                    session,
                    &pb,
                    mapped_pts,
                    mapped_duration,
                    &mut report,
                    &mut last_pts,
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
        if unsafe { pts.compare(end) } >= 0 {
            break;
        }
        current = next;
    }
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
        )?;
    }
    if unsafe { reader.status() } == AVAssetReaderStatus::Failed {
        bail!("AVAssetReader failed: {:?}", unsafe { reader.error() });
    }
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

fn validate_frame_timings(expected: &[FrameTiming], actual: &[FrameTiming]) -> Result<()> {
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

fn validate_encoded_samples(
    expected: &[FrameTiming],
    samples: &[CFRetained<CMSampleBuffer>],
) -> Result<()> {
    let mut actual = Vec::with_capacity(samples.len());
    for (index, sample) in samples.iter().enumerate() {
        ensure!(
            unsafe { sample.num_samples() } == 1,
            "encoded buffer {index} does not contain exactly one video frame"
        );
        actual.push(FrameTiming {
            pts: unsafe { sample.presentation_time_stamp() },
            duration: unsafe { sample.duration() },
        });
    }
    validate_frame_timings(expected, &actual)
}

fn write_samples(
    output: &Path,
    samples: &[CFRetained<CMSampleBuffer>],
    transform: CGAffineTransform,
) -> Result<usize> {
    let media_type =
        unsafe { AVMediaTypeVideo }.context("AVMediaTypeVideo constant unavailable")?;
    let first_format_desc = unsafe { samples[0].format_description() }
        .context("first encoded sample has no format description")?;

    let output_ns = NSString::from_str(&output.to_string_lossy());
    let url_out = NSURL::fileURLWithPath(&output_ns);
    let file_type =
        unsafe { AVFileTypeQuickTimeMovie }.context("AVFileTypeQuickTimeMovie unavailable")?;
    let writer = unsafe { AVAssetWriter::assetWriterWithURL_fileType_error(&url_out, file_type) }
        .map_err(|e| anyhow!("AVAssetWriter init failed: {e:?}"))?;

    let writer_input = unsafe {
        AVAssetWriterInput::assetWriterInputWithMediaType_outputSettings_sourceFormatHint(
            media_type,
            None,
            Some(&first_format_desc),
        )
    };
    unsafe { writer_input.setExpectsMediaDataInRealTime(false) };
    unsafe { writer_input.setTransform(transform) };
    // Keep the samples' own time base (or a fine multiple of it) so exact
    // frame intervals such as 1/16 s or 1/120 s survive muxing; the default
    // 600-tick base would round them to alternating tick counts.
    let scale = unsafe { samples[0].presentation_time_stamp() }.timescale;
    if scale > 0 {
        let media_scale = if scale >= 600 {
            scale
        } else {
            scale * ((600 + scale - 1) / scale)
        };
        unsafe { writer_input.setMediaTimeScale(media_scale) };
        unsafe { writer.setMovieTimeScale(media_scale) };
    }
    unsafe { writer.addInput(&writer_input) };

    if !unsafe { writer.startWriting() } {
        let err = unsafe { writer.error() };
        bail!("AVAssetWriter startWriting failed: {err:?}");
    }
    let first_pts = unsafe { samples[0].presentation_time_stamp() };
    unsafe { writer.startSessionAtSourceTime(first_pts) };

    let mut idx = 0usize;
    while idx < samples.len() {
        if unsafe { writer_input.isReadyForMoreMediaData() } {
            if !unsafe { writer_input.appendSampleBuffer(&samples[idx]) } {
                let err = unsafe { writer.error() };
                bail!("AVAssetWriterInput.appendSampleBuffer at {idx} failed: {err:?}");
            }
            idx += 1;
        } else {
            let status = unsafe { writer.status() };
            if status != AVAssetWriterStatus::Writing {
                let error = unsafe { writer.error() };
                bail!("AVAssetWriter stopped accepting samples: {status:?}: {error:?}");
            }
            std::thread::sleep(std::time::Duration::from_millis(5));
        }
    }
    unsafe { writer_input.markAsFinished() };

    finish_writing(writer)?;
    Ok(idx)
}

// finishWriting blocks until the moov atom is flushed. On the main thread
// AVFoundation logs a warning, and the async variant requires `block2`. Run
// the sync call on a worker. AVAssetWriter is not declared `Send` by
// objc2-av-foundation
fn finish_writing(writer: Retained<AVAssetWriter>) -> Result<()> {
    struct SendWriter(Retained<AVAssetWriter>);
    // SAFETY: ownership transfers to the worker; no concurrent access.
    unsafe impl Send for SendWriter {}
    impl SendWriter {
        fn finish(self) -> (bool, AVAssetWriterStatus, Option<String>) {
            #[allow(deprecated)]
            let ok = unsafe { self.0.finishWriting() };
            let err = unsafe { self.0.error() };
            let status = unsafe { self.0.status() };
            (ok, status, err.map(|e| format!("{e:?}")))
        }
    }

    // `sw.finish()` consumes the whole wrapper, so the closure captures
    // `sw: SendWriter` (Send) rather than the inner `Retained` field (not Send).
    let sw = SendWriter(writer);
    let (finished, status, err_str) = std::thread::spawn(move || sw.finish())
        .join()
        .map_err(|e| anyhow!("finishWriting worker panicked: {e:?}"))?;
    if !finished {
        bail!("AVAssetWriter finishWriting failed: {err_str:?}");
    }
    if status == AVAssetWriterStatus::Failed {
        bail!("AVAssetWriter finished with Failed status: {err_str:?}");
    }
    Ok(())
}

// Invalidate before releasing callback storage even when encoding exits early.
struct ActiveSession(CFRetained<VTCompressionSession>);
impl Drop for ActiveSession {
    fn drop(&mut self) {
        unsafe { self.0.invalidate() };
    }
}

#[derive(Debug)]
pub(super) struct TranscodeReport {
    pub frames: usize,
    pub tidy: Option<TidyOutcome>,
}

fn encode_progress_fraction(tidied: bool, real_time: bool, fraction: f64) -> f64 {
    // Reserve a continuous range for a possible retry, then leave completion
    // to transcode_edited after the final attempt has been written successfully.
    let fraction = if real_time {
        0.5 + 0.49 * fraction
    } else {
        0.5 * fraction
    };
    if tidied {
        0.3 + 0.7 * fraction
    } else {
        fraction
    }
}

/// Encodes the edited clip into `output`. With `edit.tidy` the clip is first
/// sampled to find repeated frames and the kept frames get one constant
/// interval. The offline encoder pipeline is tried first for quality; when it
/// leaves every frame in the base temporal layer (seen with some 1080p and
/// small sources), the clip is encoded again in real-time mode, which honours
/// the two-layer request. Frame count and timing checks apply to both passes.
pub(super) fn transcode_edited(
    input: &Path,
    output: &Path,
    edit: NormalizedEdit,
    progress: &dyn Fn(f64),
) -> Result<TranscodeReport> {
    let plan = if edit.tidy {
        let info = source::probe(input)?;
        let (start, end) = selection_range(&info, edit);
        let range = unsafe { CMTimeRange::new(start, end.subtract(start)) };
        let samples =
            frames::sample_range(input, Some(range), &mut |fraction| progress(fraction * 0.3))?;
        let plan = frames::tidy_plan(
            &samples.times,
            &samples.signatures,
            info.nominal_fps,
            edit.speed(),
        );
        diagnostic(serde_json::json!({
            "event": "tidy",
            "source_frames": samples.times.len(),
            "kept_frames": plan.kept,
            "dropped_frames": plan.dropped,
            "output_fps": plan.output_fps,
            "output_seconds": plan.output_seconds
        }));
        Some(plan)
    } else {
        None
    };
    let smooth = match (&plan, edit.interpolate_fps) {
        (Some(plan), Some(rate)) => {
            let smooth = frames::smooth_plan(plan, rate);
            diagnostic(serde_json::json!({
                "event": "interpolate",
                "rate": smooth.rate,
                "output_frames": smooth.frames,
                "synthesized_frames": smooth.synthesized_frames()
            }));
            Some(smooth)
        }
        _ => None,
    };
    let mut written = encode_once(
        input,
        output,
        edit,
        &|fraction| progress(encode_progress_fraction(plan.is_some(), false, fraction)),
        false,
        plan.as_ref(),
        smooth.as_ref(),
    )?;
    let layered = super::media::layer_report(output)?.is_some_and(|layers| {
        layers.vcl_counts[0] > 0 && layers.vcl_counts[1..].iter().any(|&n| n > 0)
    });
    if !layered {
        diagnostic(serde_json::json!({
            "event": "retry",
            "reason": "offline encode left every frame in the base temporal layer",
            "mode": "real_time"
        }));
        written = encode_once(
            input,
            output,
            edit,
            &|fraction| progress(encode_progress_fraction(plan.is_some(), true, fraction)),
            true,
            plan.as_ref(),
            smooth.as_ref(),
        )?;
    }
    progress(1.0);
    Ok(TranscodeReport {
        frames: written,
        tidy: plan.as_ref().map(|plan| {
            let mut outcome = plan.outcome();
            if let Some(smooth) = &smooth {
                outcome.output_fps = f64::from(smooth.rate);
                outcome.output_seconds = smooth.frames as f64 / f64::from(smooth.rate);
                outcome.interpolated_fps = Some(smooth.rate);
                outcome.synthesized_frames = Some(smooth.synthesized_frames());
            }
            outcome
        }),
    })
}

fn encode_once(
    input: &Path,
    output: &Path,
    edit: NormalizedEdit,
    progress: &dyn Fn(f64),
    real_time: bool,
    plan: Option<&TidyPlan>,
    smooth: Option<&SmoothPlan>,
) -> Result<usize> {
    let started = Instant::now();
    // This is a staging file, never the source or installed managed wallpaper.
    let _ = std::fs::remove_file(output);
    if let Some(parent) = output.parent() {
        std::fs::create_dir_all(parent)?;
    }
    let open_started = Instant::now();
    let VideoInput {
        info,
        reader,
        track_output: reader_output,
        width,
        height,
        source_fps,
    } = match smooth {
        // The frame-rate converter works in RGBA half floats only, so the
        // decoder delivers that format directly; the encoder converts back.
        // A plan without synthesized slots is plain re-timing and needs
        // neither the format nor the converter.
        Some(smooth) if smooth.synthesized_frames() > 0 => {
            open_input_as(input, kCVPixelFormatType_64RGBAHalf)?
        }
        _ => open_input(input)?,
    };
    let open_elapsed = open_started.elapsed();
    // The session is configured for the cadence it will actually receive.
    let output_fps = smooth
        .map(|smooth| f64::from(smooth.rate))
        .or_else(|| plan.map(|plan| plan.output_fps))
        .unwrap_or(source_fps * edit.speed());
    let bitrate = target_bitrate(width, height, output_fps)?;
    #[cfg(test)]
    let bitrate = TEST_BITRATE.get().unwrap_or(bitrate);
    let sink = Box::new(SampleSink {
        samples: Mutex::new(Vec::new()),
        first_error: Mutex::new(0),
        dropped: AtomicUsize::new(0),
        empty_success: AtomicUsize::new(0),
    });
    let sink_ptr = (&*sink as *const SampleSink) as *mut c_void;
    let session_started = Instant::now();
    let session = ActiveSession(create_session(
        width, height, output_fps, sink_ptr, real_time, bitrate,
    )?);
    let interpolator = smooth
        .filter(|smooth| smooth.synthesized_frames() > 0)
        .map(|_| Interpolator::new(width, height))
        .transpose()?;
    let encoder = encoder_diagnostic(&session.0);
    let session_elapsed = session_started.elapsed();
    diagnostic(
        serde_json::json!({"event":"encoder","hardware_encoder":encoder["hardware_encoder"],
        "encoder_id":encoder["encoder_id"],"copy_sample_data":copy_sample_data(),"width":width,"height":height,
        "output_nominal_fps":output_fps,"interpolate_fps":smooth.map(|smooth| smooth.rate),
        "target_bitrate":bitrate,"real_time":real_time}),
    );
    let encode_started = Instant::now();
    let report = encode_all(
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
        progress,
    )?;
    let encode_elapsed = encode_started.elapsed();
    drop(session);
    let os_error = *sink.first_error.lock().unwrap();
    if os_error != 0 {
        return Err(encoding(
            format!("encoder callback failed with OSStatus {os_error}"),
            super::protocol::UserDetail::new("backend.detail.encoder_callback_failed", format!("The system video encoder reported an error (OSStatus {os_error}). The source video is unchanged. Try another selection or video.")).argument("status", os_error),
        ));
    }
    let dropped = sink.dropped.load(Ordering::Relaxed);
    let empty = sink.empty_success.load(Ordering::Relaxed);
    if dropped != 0 || empty != 0 {
        return Err(encoding(
            format!(
                "encoder incomplete output: {dropped} drop flags and {empty} empty successful callbacks"
            ),
            super::protocol::UserDetail::new(
                "backend.detail.encoder_incomplete_output",
                "The system video encoder dropped frames or produced incomplete output, so the video was not registered.",
            ),
        ));
    }
    let samples = std::mem::take(&mut *sink.samples.lock().unwrap());
    let integrity_started = Instant::now();
    validate_encoded_samples(&report.frames, &samples)?;
    let integrity_elapsed = integrity_started.elapsed();
    let mux_started = Instant::now();
    let written = write_samples(output, &samples, info.transform)?;
    let mux_elapsed = mux_started.elapsed();
    ensure!(
        written == report.frames.len(),
        "writer frame count mismatch: expected {}, appended {written}",
        report.frames.len()
    );
    let first = report.frames.first().context("no submitted video frames")?;
    let last = report.frames.last().unwrap();
    diagnostic(
        serde_json::json!({"event":"complete","real_time":real_time,"hardware_encoder":encoder["hardware_encoder"],"encoder_id":encoder["encoder_id"],
        "copy_sample_data":copy_sample_data(),"open_ms":open_elapsed.as_secs_f64()*1000.0,
        "session_setup_ms":session_elapsed.as_secs_f64()*1000.0,"integrity_check_ms":integrity_elapsed.as_secs_f64()*1000.0,
        "encode_stage_ms":encode_elapsed.as_secs_f64()*1000.0,"reader_wait_ms":report.reader_wait.as_secs_f64()*1000.0,
        "encode_submit_wait_ms":report.submit_wait.as_secs_f64()*1000.0,"interpolate_wait_ms":report.interpolate_wait.as_secs_f64()*1000.0,
        "encode_flush_wait_ms":report.flush_wait.as_secs_f64()*1000.0,
        "mux_ms":mux_elapsed.as_secs_f64()*1000.0,"total_ms":started.elapsed().as_secs_f64()*1000.0,
        "input_frames":report.frames.len(),"encoded_frames":samples.len(),"written_frames":written,
        "first_pts_seconds":unsafe {first.pts.seconds()},"end_seconds":unsafe {last.pts.add(last.duration).seconds()},
        "output_bytes":std::fs::metadata(output)?.len()}),
    );
    Ok(written)
}

#[cfg(test)]
mod timing_tests {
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
    fn quality_budget_preserves_detail_across_cadences_and_checks_overflow() {
        use super::target_bitrate;
        for fps in [23.976, 24.0, 60.0, 83.28, 120.0, 240.0] {
            assert_eq!(target_bitrate(3840, 2160, fps).unwrap(), 60_000_000);
            assert_eq!(target_bitrate(2160, 3840, fps).unwrap(), 60_000_000);
            assert_eq!(target_bitrate(1920, 1080, fps).unwrap(), 15_000_000);
        }
        assert_eq!(target_bitrate(640, 360, 120.0).unwrap(), 15_000_000);
        assert_eq!(target_bitrate(3840, 2160, 480.0).unwrap(), 120_000_000);
        assert_eq!(target_bitrate(7680, 4320, 240.0).unwrap(), 240_000_000);
        for fps in [0.0, -1.0, f64::NAN, f64::INFINITY, f64::MAX] {
            assert!(target_bitrate(3840, 2160, fps).is_err());
        }
        for (w, h) in [(0, 2160), (3840, -1), (i32::MAX, i32::MAX)] {
            assert!(target_bitrate(w, h, 240.0).is_err());
        }
    }
    #[test]
    fn retiming_preserves_exact_fractional_frame_intervals() {
        use objc2_core_media::CMTime;
        let edit = crate::macos_live_lockscreen::edit::NormalizedEdit {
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
    fn sink() -> SampleSink {
        SampleSink {
            samples: Mutex::new(Vec::new()),
            first_error: Mutex::new(0),
            dropped: AtomicUsize::new(0),
            empty_success: AtomicUsize::new(0),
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
    #[test]
    fn null_success_and_drop_flags_are_not_silently_ignored() {
        let state = sink();
        let context = (&state as *const SampleSink).cast_mut().cast();
        unsafe {
            output_callback(
                context,
                ptr::null_mut(),
                0,
                VTEncodeInfoFlags::empty(),
                ptr::null_mut(),
            )
        };
        assert_eq!(state.empty_success.load(Ordering::Relaxed), 1);
        assert_eq!(state.dropped.load(Ordering::Relaxed), 0);
        unsafe {
            output_callback(
                context,
                ptr::null_mut(),
                0,
                VTEncodeInfoFlags::FrameDropped,
                ptr::null_mut(),
            )
        };
        assert_eq!(state.dropped.load(Ordering::Relaxed), 1);
        assert_eq!(state.empty_success.load(Ordering::Relaxed), 2);
        unsafe {
            output_callback(
                context,
                ptr::null_mut(),
                -12903,
                VTEncodeInfoFlags::empty(),
                ptr::null_mut(),
            )
        };
        assert_eq!(*state.first_error.lock().unwrap(), -12903);
        assert_eq!(state.empty_success.load(Ordering::Relaxed), 2);
    }
}
