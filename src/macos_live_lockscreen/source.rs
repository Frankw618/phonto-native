//! Read-only media metadata and decoded-frame source shared by probe and encoding.
//! Times are relative to the first video track; its original rational time base
//! and display transform are retained for downstream consumers.
use anyhow::{Context, Result, anyhow};
use objc2::{rc::Retained, runtime::AnyObject};
use objc2_av_foundation::{
    AVAssetReader, AVAssetReaderStatus, AVAssetReaderTrackOutput, AVAssetTrack, AVMediaTypeVideo,
    AVURLAsset,
};
use objc2_core_foundation::{CFString, CGAffineTransform};
use objc2_core_media::CMTime;
use objc2_core_video::{
    kCVPixelBufferPixelFormatTypeKey, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
};
use objc2_foundation::{NSDictionary, NSNumber, NSString, NSURL};
use std::path::Path;

// Keep the existing policy until representative interleaved A/B runs show a gain.
const COPY_SAMPLE_DATA: bool = true;

pub(super) fn copy_sample_data() -> bool {
    #[cfg(test)]
    if let Ok(value) = std::env::var("PHONTO_BENCH_COPY_SAMPLES") {
        match value.as_str() {
            "true" => return true,
            "false" => return false,
            _ => {}
        }
    }
    COPY_SAMPLE_DATA
}

#[derive(Clone, Debug)]
pub(super) struct SourceInfo {
    pub duration_seconds: f64,
    pub nominal_fps: f64,
    pub width: i32,
    pub height: i32,
    pub display_width: i32,
    pub display_height: i32,
    pub track_start_seconds: f64,
    pub track_start_time: CMTime,
    pub duration_time: CMTime,
    pub transform: CGAffineTransform,
}

pub(super) struct VideoInput {
    pub info: SourceInfo,
    pub reader: Retained<AVAssetReader>,
    pub track_output: Retained<AVAssetReaderTrackOutput>,
    pub width: i32,
    pub height: i32,
    pub source_fps: f64,
}

struct OpenedSource {
    info: SourceInfo,
    asset: Retained<AVURLAsset>,
    track: Retained<AVAssetTrack>,
}

pub(super) fn probe(input: &Path) -> Result<SourceInfo> {
    Ok(open_source(input)?.info)
}

fn invalid_input(message: impl Into<String>, detail: super::protocol::UserDetail) -> anyhow::Error {
    super::protocol::failure_detailed(
        crate::macos_live_lockscreen::protocol::ErrorCode::InvalidInput,
        message,
        detail,
    )
}

fn open_source(input: &Path) -> Result<OpenedSource> {
    let (asset, track) = open_video_track(input)?;
    inspect_source(asset, track)
}

/// Open the same first video track for metadata, decoded frames and compressed
/// diagnostics. Other tracks must never be mistaken for video sample data.
fn open_video_track(input: &Path) -> Result<(Retained<AVURLAsset>, Retained<AVAssetTrack>)> {
    let input_ns = NSString::from_str(&input.to_string_lossy());
    let url_in = NSURL::fileURLWithPath(&input_ns);
    let asset = unsafe { AVURLAsset::URLAssetWithURL_options(&url_in, None) };

    let media_type =
        unsafe { AVMediaTypeVideo }.context("AVMediaTypeVideo constant unavailable")?;
    #[allow(deprecated)]
    let tracks = unsafe { asset.tracksWithMediaType(media_type) };
    let track = tracks.firstObject().ok_or_else(|| {
        invalid_input(
            format!(
                "AVFoundation found no readable video track in {}. Check that this is an actual video file, not an encrypted wallpaper download or cache renamed to .mov",
                input.display()
            ),
            super::protocol::UserDetail::new("backend.detail.missing_video_track", "No readable video track was found. Make sure this is a video file, rather than a download cache or encrypted file with a renamed extension."),
        )
    })?;
    Ok((asset, track))
}

fn inspect_source(
    asset: Retained<AVURLAsset>,
    track: Retained<AVAssetTrack>,
) -> Result<OpenedSource> {
    let size = unsafe { track.naturalSize() };
    let width = size.width as i32;
    let height = size.height as i32;
    let mut source_fps = unsafe { track.nominalFrameRate() } as f64;
    if !source_fps.is_finite() || source_fps <= 0.0 {
        return Err(invalid_input(
            "source video has no usable nominal frame rate; cannot configure temporal layers safely",
            super::protocol::UserDetail::new(
                "backend.detail.invalid_source_frame_rate",
                "The video has no usable frame rate information, so temporal layers cannot be configured safely. Try another video or remux it with another tool first.",
            ),
        ));
    }
    let range = unsafe { track.timeRange() };
    let mut duration_time = range.duration;
    // Fragmented files can declare a longer track than their samples cover
    // (AVFoundation then reports roughly twice the real length). The samples
    // decide, so edits, identity and timing never reach into empty time.
    if let Some(scan) = sample_span(&asset, &track, range.start, source_fps) {
        let claimed = unsafe { duration_time.seconds() };
        let actual = unsafe { scan.span.seconds() };
        if actual.is_finite() && actual > 0.0 && claimed - actual > 1.5 / source_fps {
            log::debug!("track declares {claimed}s but samples end at {actual}s");
            duration_time = scan.span;
        }
        // The header's nominal rate is derived from that duration, so it is
        // just as wrong; the samples' own cadence wins when they disagree.
        if scan.frames >= 2
            && scan.fps.is_finite()
            && scan.fps > 0.0
            && (scan.fps - source_fps).abs() > 0.1 * scan.fps
        {
            log::debug!(
                "header says {source_fps} fps but samples run at {} fps",
                scan.fps
            );
            source_fps = scan.fps;
        }
    }
    let duration_seconds = unsafe { duration_time.seconds() };
    let track_start_seconds = unsafe { range.start.seconds() };
    let transform = unsafe { track.preferredTransform() };
    if !duration_seconds.is_finite() || duration_seconds <= 0.0 || !track_start_seconds.is_finite()
    {
        return Err(invalid_input(
            "video track has no finite duration and start time",
            super::protocol::UserDetail::new(
                "backend.detail.invalid_source_timing",
                "The video track has an invalid duration or start time.",
            ),
        ));
    }
    let display_width =
        (transform.a * f64::from(width)).abs() + (transform.c * f64::from(height)).abs();
    let display_height =
        (transform.b * f64::from(width)).abs() + (transform.d * f64::from(height)).abs();
    if width <= 0
        || height <= 0
        || display_width <= 0.0
        || display_height <= 0.0
        || ![
            transform.a,
            transform.b,
            transform.c,
            transform.d,
            transform.tx,
            transform.ty,
            display_width,
            display_height,
        ]
        .iter()
        .all(|v| v.is_finite())
    {
        return Err(invalid_input(
            "video track has invalid dimensions or display transform",
            super::protocol::UserDetail::new(
                "backend.detail.invalid_source_geometry",
                "The video track has invalid dimensions or display orientation information.",
            ),
        ));
    }
    let info = SourceInfo {
        duration_seconds,
        nominal_fps: source_fps,
        width,
        height,
        display_width: display_width.round() as i32,
        display_height: display_height.round() as i32,
        track_start_seconds,
        track_start_time: range.start,
        duration_time,
        transform,
    };
    log::debug!("source: {width}x{height} at {source_fps} fps");

    Ok(OpenedSource { info, asset, track })
}

pub(super) struct CompressedVideoInput {
    pub reader: Retained<AVAssetReader>,
    pub output: Retained<AVAssetReaderTrackOutput>,
}

impl Drop for CompressedVideoInput {
    fn drop(&mut self) {
        // This reader only reads source samples; early format detection or an
        // error should release its resources without waiting for another read.
        if unsafe { self.reader.status() } == AVAssetReaderStatus::Reading {
            unsafe { self.reader.cancelReading() };
        }
    }
}

/// Read compressed samples from the first video track without decoding or
/// requiring wallpaper-compatible timing/profile metadata.
pub(super) fn open_compressed_input(input: &Path) -> Result<CompressedVideoInput> {
    let (asset, track) = open_video_track(input)?;
    let reader = unsafe { AVAssetReader::assetReaderWithAsset_error(&asset) }
        .map_err(|e| anyhow!("compressed video reader init failed: {e:?}"))?;
    let output = unsafe {
        AVAssetReaderTrackOutput::assetReaderTrackOutputWithTrack_outputSettings(&track, None)
    };
    unsafe { output.setAlwaysCopiesSampleData(false) };
    anyhow::ensure!(
        unsafe { reader.canAddOutput(&output) },
        "compressed video reader cannot attach the selected track"
    );
    unsafe { reader.addOutput(&output) };
    Ok(CompressedVideoInput { reader, output })
}

struct SampleScan {
    /// Time from the track start to the end of the last contiguous sample.
    span: CMTime,
    frames: usize,
    /// Average presentation rate of the contiguous samples.
    fps: f64,
}

/// Sample timing read without decoding. `None` when the track cannot be
/// scanned; callers then trust the header.
///
/// Samples are walked in presentation order and the span stops at the first
/// gap longer than a second: a fragmented file can hand the reader stray
/// samples timed far beyond its real content, and those must not stretch it.
fn sample_span(
    asset: &AVURLAsset,
    track: &AVAssetTrack,
    start: CMTime,
    source_fps: f64,
) -> Option<SampleScan> {
    let reader = unsafe { AVAssetReader::assetReaderWithAsset_error(asset) }.ok()?;
    let output = unsafe {
        AVAssetReaderTrackOutput::assetReaderTrackOutputWithTrack_outputSettings(track, None)
    };
    unsafe { output.setAlwaysCopiesSampleData(false) };
    unsafe { reader.addOutput(&output) };
    if !unsafe { reader.startReading() } {
        return None;
    }
    let nominal = unsafe { CMTime::new(1, source_fps.round().max(1.0) as i32) };
    let mut samples: Vec<(f64, f64, CMTime)> = Vec::new();
    while let Some(sample) = unsafe { output.copyNextSampleBuffer() } {
        // Empty edit/event buffers carry no video frames and must not affect
        // the sample cadence or extend the last real frame's span.
        if unsafe { sample.num_samples() } == 0 {
            continue;
        }
        let pts = unsafe { sample.presentation_time_stamp() };
        let pts_seconds = unsafe { pts.seconds() };
        if !pts_seconds.is_finite() {
            continue;
        }
        let duration = unsafe { sample.duration() };
        let duration =
            if unsafe { duration.seconds() }.is_finite() && unsafe { duration.seconds() } > 0.0 {
                duration
            } else {
                nominal
            };
        let sample_end = unsafe { pts.add(duration) };
        samples.push((pts_seconds, unsafe { sample_end.seconds() }, sample_end));
    }
    if unsafe { reader.status() } == AVAssetReaderStatus::Failed || samples.is_empty() {
        return None;
    }
    // Compressed samples arrive in decode order; order them by presentation.
    samples.sort_by(|a, b| a.0.total_cmp(&b.0));
    let gap_limit = (4.0 / source_fps).max(1.0);
    let mut end = samples[0].2;
    let mut end_seconds = samples[0].1;
    let mut frames = 1usize;
    let mut last_pts = samples[0].0;
    for &(pts_seconds, sample_end_seconds, sample_end) in &samples[1..] {
        if pts_seconds - end_seconds > gap_limit {
            break;
        }
        frames += 1;
        last_pts = pts_seconds;
        if sample_end_seconds > end_seconds {
            end_seconds = sample_end_seconds;
            end = sample_end;
        }
    }
    let fps = if frames >= 2 && last_pts > samples[0].0 {
        (frames - 1) as f64 / (last_pts - samples[0].0)
    } else {
        source_fps
    };
    Some(SampleScan {
        span: unsafe { end.subtract(start) },
        frames,
        fps,
    })
}

pub(super) fn open_input(input: &Path) -> Result<VideoInput> {
    open_input_as(input, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
}

/// Like `open_input`, decoding into `pixel_format` instead of 8-bit NV12.
pub(super) fn open_input_as(input: &Path, pixel_format: u32) -> Result<VideoInput> {
    let OpenedSource { info, asset, track } = open_source(input)?;
    let reader = unsafe { AVAssetReader::assetReaderWithAsset_error(&asset) }
        .map_err(|e| anyhow!("AVAssetReader init failed: {e:?}"))?;
    let settings = pixel_format_settings(pixel_format);
    let reader_output = unsafe {
        AVAssetReaderTrackOutput::assetReaderTrackOutputWithTrack_outputSettings(
            &track,
            Some(&settings),
        )
    };
    // The importer never mutates the returned sample/pixel data in place.
    unsafe { reader_output.setAlwaysCopiesSampleData(copy_sample_data()) };
    unsafe { reader.addOutput(&reader_output) };

    Ok(VideoInput {
        reader,
        track_output: reader_output,
        width: info.width,
        height: info.height,
        source_fps: info.nominal_fps,
        info,
    })
}

// Asks the reader for 8-bit NV12 frames; VT converts internally. The output
// profile is governed by `ProfileLevel`, not the input pixel format.
fn pixel_format_settings(pixel_format: u32) -> Retained<NSDictionary<NSString, AnyObject>> {
    let key_cf: &'static CFString = unsafe { kCVPixelBufferPixelFormatTypeKey };
    let key_ns: &NSString = unsafe { &*(key_cf as *const CFString as *const NSString) };

    let val = NSNumber::new_u32(pixel_format);
    let val_obj: &AnyObject = AsRef::<AnyObject>::as_ref(&*val);
    NSDictionary::<NSString, AnyObject>::from_slices(&[key_ns], &[val_obj])
}
