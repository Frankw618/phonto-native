//! Low-resolution luma signatures and cadence statistics shared by diagnosis,
//! duplicate-frame removal and loop analysis. Frames come through the same
//! AVAssetReader path as the encoder; nothing here writes a file.
use super::{media, source};
use anyhow::{Result, bail, ensure};
use objc2_av_foundation::AVAssetReaderStatus;
use objc2_core_media::{CMTime, CMTimeRange};
use objc2_core_video::{
    CVPixelBuffer, CVPixelBufferGetBaseAddress, CVPixelBufferGetBaseAddressOfPlane,
    CVPixelBufferGetBytesPerRow, CVPixelBufferGetBytesPerRowOfPlane, CVPixelBufferGetHeight,
    CVPixelBufferGetHeightOfPlane, CVPixelBufferGetPixelFormatType, CVPixelBufferGetPlaneCount,
    CVPixelBufferGetWidth, CVPixelBufferGetWidthOfPlane, CVPixelBufferLockBaseAddress,
    CVPixelBufferLockFlags, CVPixelBufferUnlockBaseAddress, kCVPixelFormatType_64RGBAHalf,
    kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
    kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
};
use std::{collections::BTreeMap, path::Path};

pub(super) const COLUMNS: usize = 32;
pub(super) const ROWS: usize = 18;
pub(super) const CELLS: usize = COLUMNS * ROWS;

/// Frames whose signature distance to the previous kept frame is below this
/// fraction of the clip's typical step count as repeats. Clips whose typical
/// step is below `MOTION_FLOOR` need evidence of repeated motion before using
/// a fallback scale; otherwise a still scene would lose its frames.
const DUPLICATE_FRACTION: f64 = 0.12;
const MOTION_FLOOR: f64 = 0.15;
const MIN_SIGNIFICANT_STEPS: usize = 3;
/// A duplicate share above this, or uneven frame timing, makes tidying worthwhile.
const TIDY_DUPLICATE_RATIO: f64 = 0.03;

/// Block means of the luma plane in 8-bit units: a distance of 1.0 is one grey
/// level averaged over the whole picture.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) struct Signature(pub [u8; CELLS]);

struct Unlock<'a>(&'a CVPixelBuffer);
impl Drop for Unlock<'_> {
    fn drop(&mut self) {
        unsafe { CVPixelBufferUnlockBaseAddress(self.0, CVPixelBufferLockFlags::ReadOnly) };
    }
}

/// IEEE 754 binary16 to f32; subnormals and non-finite values included.
fn half_to_f32(bits: u16) -> f32 {
    let sign = if bits & 0x8000 != 0 { -1.0 } else { 1.0 };
    let exponent = ((bits >> 10) & 0x1f) as i32;
    let mantissa = f32::from(bits & 0x3ff);
    match exponent {
        0 => sign * mantissa * 2f32.powi(-24),
        0x1f if mantissa == 0.0 => sign * f32::INFINITY,
        0x1f => f32::NAN,
        _ => sign * (1.0 + mantissa / 1024.0) * 2f32.powi(exponent - 15),
    }
}

impl Signature {
    /// Accepts 8-bit NV12 (the decoder's output) and 64-bit RGBA half floats
    /// (the frame-rate converter's output); the latter is folded to
    /// video-range luma so both kinds of frame land on the same scale.
    pub fn from_pixel_buffer(buffer: &CVPixelBuffer) -> Result<Self> {
        let format = CVPixelBufferGetPixelFormatType(buffer);
        let status =
            unsafe { CVPixelBufferLockBaseAddress(buffer, CVPixelBufferLockFlags::ReadOnly) };
        ensure!(status == 0, "cannot lock decoded frame: CVReturn {status}");
        let _guard = Unlock(buffer);
        if format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            || format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        {
            ensure!(
                CVPixelBufferGetPlaneCount(buffer) >= 1,
                "decoded frame has no luma plane"
            );
            let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) as *const u8;
            ensure!(!base.is_null(), "decoded frame has no readable luma plane");
            let width = CVPixelBufferGetWidthOfPlane(buffer, 0);
            let height = CVPixelBufferGetHeightOfPlane(buffer, 0);
            let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0);
            ensure!(
                stride >= width,
                "decoded frame rows are shorter than its width"
            );
            // SAFETY: the buffer is locked for reading, `y < height` and
            // `x < width <= stride`.
            Self::block_means(width, height, |x, y| unsafe {
                f64::from(*base.add(y * stride + x))
            })
        } else if format == kCVPixelFormatType_64RGBAHalf {
            let base = CVPixelBufferGetBaseAddress(buffer) as *const u8;
            ensure!(!base.is_null(), "interpolated frame has no readable pixels");
            let width = CVPixelBufferGetWidth(buffer);
            let height = CVPixelBufferGetHeight(buffer);
            let stride = CVPixelBufferGetBytesPerRow(buffer);
            ensure!(
                stride >= width * 8,
                "interpolated frame rows are shorter than its width"
            );
            // SAFETY: as above; each pixel is four little-endian half floats.
            Self::block_means(width, height, |x, y| unsafe {
                let pixel = base.add(y * stride + x * 8) as *const u16;
                let channel = |i| f64::from(half_to_f32(pixel.add(i).read_unaligned()));
                let luma = 0.2126 * channel(0) + 0.7152 * channel(1) + 0.0722 * channel(2);
                16.0 + 219.0 * luma.clamp(0.0, 1.0)
            })
        } else {
            bail!("frame is neither 8-bit NV12 nor RGBA half floats (pixel format {format:#x})");
        }
    }

    fn block_means(
        width: usize,
        height: usize,
        sample: impl Fn(usize, usize) -> f64,
    ) -> Result<Self> {
        ensure!(
            width >= COLUMNS && height >= ROWS,
            "frame is too small for a signature ({width}x{height})"
        );
        // Sampling every few pixels inside each block keeps 4K frames cheap
        // while still averaging hundreds of pixels per cell.
        let step_x = (width / (COLUMNS * 16)).max(1);
        let step_y = (height / (ROWS * 16)).max(1);
        let mut out = [0u8; CELLS];
        for row in 0..ROWS {
            let y0 = row * height / ROWS;
            let y1 = ((row + 1) * height / ROWS).max(y0 + 1);
            for column in 0..COLUMNS {
                let x0 = column * width / COLUMNS;
                let x1 = ((column + 1) * width / COLUMNS).max(x0 + 1);
                let mut sum = 0.0;
                let mut count = 0u64;
                let mut y = y0;
                while y < y1 {
                    let mut x = x0;
                    while x < x1 {
                        sum += sample(x, y);
                        count += 1;
                        x += step_x;
                    }
                    y += step_y;
                }
                out[row * COLUMNS + column] =
                    (sum / count.max(1) as f64).round().clamp(0.0, 255.0) as u8;
            }
        }
        Ok(Self(out))
    }

    /// Mean absolute difference between two signatures.
    pub fn distance(&self, other: &Self) -> f64 {
        let total: u64 = self
            .0
            .iter()
            .zip(other.0.iter())
            .map(|(a, b)| u64::from(a.abs_diff(*b)))
            .sum();
        total as f64 / CELLS as f64
    }
}

/// Decoded frame timing and signatures for one video track.
pub(super) struct FrameSamples {
    pub info: source::SourceInfo,
    /// Presentation times in seconds, relative to the track start.
    pub times: Vec<f64>,
    pub signatures: Vec<Signature>,
}

pub(super) fn sample(input: &Path, progress: &mut dyn FnMut(f64)) -> Result<FrameSamples> {
    sample_range(input, None, progress)
}

/// Like `sample`, limited to `range` (track time) when one is given. The
/// encoder reads the same range, so both passes see the same frames.
pub(super) fn sample_range(
    input: &Path,
    range: Option<CMTimeRange>,
    progress: &mut dyn FnMut(f64),
) -> Result<FrameSamples> {
    let source::VideoInput {
        info,
        reader,
        track_output,
        ..
    } = source::open_input(input)?;
    let (progress_base, progress_length) = match range {
        Some(range) => {
            unsafe { reader.setTimeRange(range) };
            unsafe { (range.start.seconds(), range.duration.seconds()) }
        }
        None => (info.track_start_seconds, info.duration_seconds),
    };
    if !unsafe { reader.startReading() } {
        bail!("AVAssetReader startReading failed: {:?}", unsafe {
            reader.error()
        });
    }
    let start = info.track_start_seconds;
    let mut times = Vec::new();
    let mut signatures = Vec::new();
    while let Some(sample) = unsafe { track_output.copyNextSampleBuffer() } {
        let pts = unsafe { sample.presentation_time_stamp().seconds() };
        ensure!(
            pts.is_finite(),
            "source frame has invalid presentation time"
        );
        let Some(buffer) = (unsafe { sample.image_buffer() }) else {
            bail!("decoded frame has no pixel buffer");
        };
        signatures.push(Signature::from_pixel_buffer(&buffer)?);
        times.push(pts - start);
        if progress_length > 0.0 {
            progress(((pts - progress_base) / progress_length).clamp(0.0, 1.0));
        }
    }
    if unsafe { reader.status() } == AVAssetReaderStatus::Failed {
        bail!("AVAssetReader failed: {:?}", unsafe { reader.error() });
    }
    ensure!(!times.is_empty(), "video track produced no frames");
    Ok(FrameSamples {
        info,
        times,
        signatures,
    })
}

/// Which frames repeat their predecessor closely enough to be dropped, given the
/// clip's own motion scale. Index 0 is never a repeat.
pub(super) fn consecutive_distances(signatures: &[Signature]) -> Vec<f64> {
    signatures
        .windows(2)
        .map(|pair| pair[0].distance(&pair[1]))
        .collect()
}

pub(super) fn repeated_frames(signatures: &[Signature]) -> (Vec<bool>, f64) {
    let steps = consecutive_distances(signatures);
    let mut typical = median(&steps);
    let mut repeats = vec![false; signatures.len()];
    if typical < MOTION_FLOOR {
        // Frame-rate-converted clips can contain more repeated frames than
        // real motion steps. Their median describes the duplicates, not the
        // motion. Require several measurable changes so a still shot or a
        // single scene cut does not become a duplicate-removal candidate.
        let moving: Vec<f64> = steps
            .iter()
            .copied()
            .filter(|step| *step > MOTION_FLOOR)
            .collect();
        if moving.len() < MIN_SIGNIFICANT_STEPS {
            return (repeats, typical);
        }
        typical = median(&moving);
    }
    let threshold = typical * DUPLICATE_FRACTION;
    let mut kept = 0;
    for index in 1..signatures.len() {
        if signatures[kept].distance(&signatures[index]) < threshold {
            repeats[index] = true;
        } else {
            kept = index;
        }
    }
    (repeats, typical)
}

fn median(values: &[f64]) -> f64 {
    percentiles(values)[2]
}

/// What tidying did to a clip, reported alongside the import result.
#[derive(Clone, Copy, Debug, PartialEq, serde::Serialize, serde::Deserialize)]
pub struct TidyOutcome {
    pub dropped_frames: usize,
    pub output_fps: f64,
    pub output_seconds: f64,
    /// Set when the kept frames were also motion-interpolated to this rate;
    /// `output_fps` and `output_seconds` then describe the interpolated output.
    #[serde(default)]
    pub interpolated_fps: Option<i32>,
    /// How many output frames the frame-rate converter generated; zero when
    /// every output frame is an original (near-target or exact decimation).
    #[serde(default)]
    pub synthesized_frames: Option<usize>,
}

/// Output timing for the frames that survive tidying, keyed by each source
/// frame's presentation time in microseconds relative to the track start.
pub(super) struct TidyPlan {
    timing: BTreeMap<i64, (CMTime, CMTime)>,
    pub kept: usize,
    pub dropped: usize,
    pub output_fps: f64,
    pub output_seconds: f64,
}
impl TidyPlan {
    /// Timing for the source frame at `pts_us`, or `None` when it is dropped.
    /// One microsecond of slack covers rounding between the two passes.
    pub fn timing(&self, pts_us: i64) -> Option<(CMTime, CMTime)> {
        self.timing
            .range(pts_us - 1..=pts_us + 1)
            .next()
            .map(|(_, timing)| *timing)
    }
    pub fn outcome(&self) -> TidyOutcome {
        TidyOutcome {
            dropped_frames: self.dropped,
            output_fps: self.output_fps,
            output_seconds: self.output_seconds,
            interpolated_fps: None,
            synthesized_frames: None,
        }
    }
}

/// Output slots derived from one kept source frame: `(output index, phase)`
/// pairs in playback order, phase 0 being the source frame itself and any
/// other phase a frame interpolated towards the next kept frame.
#[derive(Clone, Debug, PartialEq)]
pub(super) struct Segment {
    pub slots: Vec<(i64, f32)>,
}

/// A constant output grid at `rate` laid over a tidy plan's uniform source
/// cadence. The grid covers the whole span, so the slots after the last kept
/// frame interpolate towards the *first* kept frame: a wallpaper loops, and a
/// seam that is clean in the source stays clean in the output.
pub(super) struct SmoothPlan {
    pub rate: i32,
    pub frames: usize,
    segments: BTreeMap<i64, Segment>,
}
impl SmoothPlan {
    pub fn segment(&self, pts_us: i64) -> Option<&Segment> {
        self.segments
            .range(pts_us - 1..=pts_us + 1)
            .next()
            .map(|(_, segment)| segment)
    }
    pub fn timing(&self, index: i64) -> (CMTime, CMTime) {
        unsafe { (CMTime::new(index, self.rate), CMTime::new(1, self.rate)) }
    }
    /// Output slots that need the frame-rate converter (phase not zero).
    pub fn synthesized_frames(&self) -> usize {
        self.segments
            .values()
            .flat_map(|segment| segment.slots.iter())
            .filter(|(_, phase)| *phase > 0.0)
            .count()
    }
}

/// A phase strictly inside the open unit interval as the processor demands.
/// `fraction` is already in `(0, 1)` as f64; conversion to f32 could still
/// round it onto either end, so both ends are pulled in by one ulp.
pub(super) fn unit_phase(fraction: f64) -> f32 {
    (fraction as f32).clamp(f32::EPSILON, 1.0 - f32::EPSILON)
}

/// Kept frames whose rate is this close to the target play as themselves at
/// the target rate: re-synthesising every frame at a tiny phase offset would
/// only soften the picture, and a speed change this small is imperceptible.
pub(super) const NEAR_TARGET_FRACTION: f64 = 0.02;

pub(super) fn smooth_plan(tidy: &TidyPlan, rate: i32) -> SmoothPlan {
    if (tidy.output_fps - f64::from(rate)).abs() <= NEAR_TARGET_FRACTION * f64::from(rate) {
        let segments = tidy
            .timing
            .keys()
            .enumerate()
            .map(|(k, &pts_us)| {
                (
                    pts_us,
                    Segment {
                        slots: vec![(k as i64, 0.0)],
                    },
                )
            })
            .collect();
        return SmoothPlan {
            rate,
            frames: tidy.timing.len(),
            segments,
        };
    }
    // Both operands are non-negative here.
    let ceil_div = |numerator: i64, denominator: i64| (numerator + denominator - 1) / denominator;
    let rate_i64 = i64::from(rate);
    let mut segments = BTreeMap::new();
    let mut frames = 0i64;
    let kept: Vec<(i64, CMTime, CMTime)> = tidy
        .timing
        .iter()
        .map(|(&pts_us, &(pts, duration))| (pts_us, pts, duration))
        .collect();
    for (k, &(pts_us, pts, duration)) in kept.iter().enumerate() {
        // The plan's own time base keeps every comparison in integers.
        let scale = i64::from(pts.timescale);
        let value = pts.value;
        let first = ceil_div(value * rate_i64, scale);
        // Every kept frame owns the slots up to its successor's start; for the
        // last one the successor is the first kept frame again (wrap-around).
        let next_value = value + duration.value;
        let end = ceil_div(next_value * rate_i64, scale);
        let slots: Vec<(i64, f32)> = (first..end)
            .map(|index| {
                let offset = index * scale - value * rate_i64;
                let phase = if offset == 0 {
                    0.0
                } else {
                    unit_phase(offset as f64 / (rate_i64 * duration.value) as f64)
                };
                (index, phase)
            })
            .collect();
        frames = frames.max(end);
        let _ = k;
        segments.insert(pts_us, Segment { slots });
    }
    SmoothPlan {
        rate,
        frames: frames as usize,
        segments,
    }
}

fn micros(seconds: f64) -> i64 {
    (seconds * 1_000_000.0).round() as i64
}

/// Drops repeats and spreads the kept frames evenly over the clip's real span
/// (divided by `speed`). A whole-number rate gets exact `1/N` slots; any other
/// rate gets microsecond slots computed per frame so rounding never drifts.
pub(super) fn tidy_plan(
    times: &[f64],
    signatures: &[Signature],
    nominal_fps: f64,
    speed: f64,
) -> TidyPlan {
    let (repeats, _) = repeated_frames(signatures);
    let kept_indices: Vec<usize> = (0..times.len()).filter(|&i| !repeats[i]).collect();
    let kept = kept_indices.len();
    let dropped = times.len() - kept;
    let nominal_interval = 1.0 / nominal_fps.max(1.0);
    let last_interval = match times.len() {
        n if n >= 2 => times[n - 1] - times[n - 2],
        _ => nominal_interval,
    };
    let last_interval = if last_interval.is_finite() && last_interval > 0.0 {
        last_interval
    } else {
        nominal_interval
    };
    let first = kept_indices.first().map_or(0.0, |&i| times[i]);
    let span_source = (times.last().copied().unwrap_or(first) + last_interval - first).max(0.0);
    let span_out = span_source / speed;
    let fps = if kept > 0 && span_out > 0.0 {
        kept as f64 / span_out
    } else {
        nominal_fps
    };
    let mut timing = BTreeMap::new();
    let rounded = fps.round();
    let (output_fps, output_seconds) = if kept > 0
        && (fps - rounded).abs() <= 0.002 * fps
        && rounded >= 1.0
        && rounded <= f64::from(i32::MAX)
    {
        let rate = rounded as i32;
        for (k, &i) in kept_indices.iter().enumerate() {
            timing.insert(micros(times[i]), unsafe {
                (CMTime::new(k as i64, rate), CMTime::new(1, rate))
            });
        }
        (rounded, kept as f64 / rounded)
    } else {
        let span_us = span_out * 1_000_000.0;
        let slot = |k: usize| (k as f64 * span_us / kept.max(1) as f64).round() as i64;
        for (k, &i) in kept_indices.iter().enumerate() {
            let pts = slot(k);
            let next = slot(k + 1);
            timing.insert(micros(times[i]), unsafe {
                (
                    CMTime::new(pts, 1_000_000),
                    CMTime::new((next - pts).max(1), 1_000_000),
                )
            });
        }
        (fps, span_out)
    };
    TidyPlan {
        timing,
        kept,
        dropped,
        output_fps,
        output_seconds,
    }
}

/// 5th, 25th, 50th, 75th and 95th percentiles (nearest rank); zeros when empty.
pub(super) fn percentiles(values: &[f64]) -> [f64; 5] {
    if values.is_empty() {
        return [0.0; 5];
    }
    let mut sorted = values.to_vec();
    sorted.sort_by(|a, b| a.total_cmp(b));
    let at =
        |fraction: f64| sorted[((sorted.len() as f64 * fraction) as usize).min(sorted.len() - 1)];
    [at(0.05), at(0.25), at(0.5), at(0.75), at(0.95)]
}

#[derive(Clone, Debug)]
pub(super) struct Diagnosis {
    pub duration_seconds: f64,
    pub nominal_fps: f64,
    pub width: i32,
    pub height: i32,
    pub display_width: i32,
    pub display_height: i32,
    pub frames: usize,
    /// Distinct consecutive frame intervals in seconds (microsecond precision)
    /// and how often each occurs, shortest first.
    pub frame_durations: Vec<(f64, usize)>,
    pub irregular_timing: bool,
    pub duplicate_frames: usize,
    pub duplicate_ratio: f64,
    pub effective_fps: f64,
    /// Median signature distance between consecutive frames.
    pub typical_distance: f64,
    /// 5th, 25th, 50th, 75th and 95th percentiles of that distance.
    pub distance_percentiles: [f64; 5],
    pub recommend_tidy: bool,
    pub temporal_layers: Option<media::LayerReport>,
}

pub(super) fn diagnose(input: &Path, progress: &mut dyn FnMut(f64)) -> Result<Diagnosis> {
    let samples = sample(input, progress)?;
    let mut histogram: BTreeMap<i64, usize> = BTreeMap::new();
    for pair in samples.times.windows(2) {
        let micros = ((pair[1] - pair[0]) * 1_000_000.0).round() as i64;
        *histogram.entry(micros).or_default() += 1;
    }
    let frame_durations: Vec<(f64, usize)> = histogram
        .iter()
        .map(|(micros, count)| (*micros as f64 / 1_000_000.0, *count))
        .collect();
    // Two microsecond-rounded values of the same rational interval can differ
    // by one; anything wider than that is a real cadence change.
    let irregular_timing = match (histogram.keys().next(), histogram.keys().next_back()) {
        (Some(shortest), Some(longest)) => longest - shortest > 1,
        _ => false,
    };
    let (repeats, typical_distance) = repeated_frames(&samples.signatures);
    let distance_percentiles = percentiles(&consecutive_distances(&samples.signatures));
    let duplicate_frames = repeats.iter().filter(|&&repeat| repeat).count();
    let frames = samples.times.len();
    let duplicate_ratio = duplicate_frames as f64 / frames as f64;
    let duration_seconds = samples.info.duration_seconds;
    let effective_fps = (frames - duplicate_frames) as f64 / duration_seconds;
    progress(1.0);
    Ok(Diagnosis {
        duration_seconds,
        nominal_fps: samples.info.nominal_fps,
        width: samples.info.width,
        height: samples.info.height,
        display_width: samples.info.display_width,
        display_height: samples.info.display_height,
        frames,
        frame_durations,
        irregular_timing,
        duplicate_frames,
        duplicate_ratio,
        effective_fps,
        typical_distance,
        distance_percentiles,
        recommend_tidy: duplicate_ratio > TIDY_DUPLICATE_RATIO || irregular_timing,
        temporal_layers: media::layer_report(input)?,
    })
}
