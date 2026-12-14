//! Low-resolution luma signatures and cadence statistics shared by diagnosis,
//! duplicate-frame removal and loop analysis. Frames come through the same
//! AVAssetReader path as the encoder; nothing here writes a file.

mod schedule;
pub use schedule::*;

use super::{media, source};
use anyhow::{Result, bail, ensure};
use objc2_av_foundation::AVAssetReaderStatus;
use objc2_core_foundation::CFRetained;
use objc2_core_media::{CMTime, CMTimeRange};
use objc2_core_video::{
    CVPixelBuffer, CVPixelBufferGetBaseAddress, CVPixelBufferGetBaseAddressOfPlane,
    CVPixelBufferGetBytesPerRow, CVPixelBufferGetBytesPerRowOfPlane, CVPixelBufferGetHeight,
    CVPixelBufferGetHeightOfPlane, CVPixelBufferGetPixelFormatType, CVPixelBufferGetPlaneCount,
    CVPixelBufferGetWidth, CVPixelBufferGetWidthOfPlane, CVPixelBufferLockBaseAddress,
    CVPixelBufferLockFlags, CVPixelBufferUnlockBaseAddress, kCVPixelFormatType_64RGBAHalf,
    kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
    kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
    kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
    kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
};
use std::{
    collections::{BTreeMap, BTreeSet},
    ops::Range,
    path::Path,
};

pub(super) const COLUMNS: usize = 32;
pub(super) const ROWS: usize = 18;
pub(super) const CELLS: usize = COLUMNS * ROWS;

/// Diagnosis is a heuristic. Actual removal additionally requires independent
/// equality of both decoded YUV planes; a coarse signature is never proof.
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
pub(super) fn half_to_f32(bits: u16) -> f32 {
    // Normal binary16 values map exactly into binary32. Adjust the exponent
    // bias and shift the original significand without per-pixel powi calls.
    let sign = u32::from(bits & 0x8000) << 16;
    let exponent = u32::from(bits >> 10 & 31);
    let fraction = u32::from(bits & 1023);
    let magnitude = match exponent {
        0 => ((fraction as f32) * (1.0 / 16_777_216.0)).to_bits(),
        31 => 0x7f80_0000 | (fraction << 13),
        _ => ((exponent + 112) << 23) | (fraction << 13),
    };
    f32::from_bits(sign | magnitude)
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Discontinuity {
    None,
    Localized,
    Wide,
}

impl Signature {
    /// Accepts 8/10-bit bi-planar YUV and 64-bit RGBA half floats
    /// (the frame-rate converter's output); the latter is folded to
    /// video-range luma so both kinds of frame land on the same scale.
    pub fn from_pixel_buffer(buffer: &CVPixelBuffer) -> Result<Self> {
        Self::measure(buffer, None)
    }

    fn measure(buffer: &CVPixelBuffer, texture: Option<&mut bool>) -> Result<Self> {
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
            let read = |x: usize, y: usize| unsafe { *base.add(y * stride + x) };
            if let Some(dense) = texture
                && !*dense
            {
                *dense = dense_texture(width, height, read);
            }
            Self::block_means(width, height, |x, y| f64::from(read(x, y)))
        } else if format == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            || format == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        {
            ensure!(
                CVPixelBufferGetPlaneCount(buffer) >= 1,
                "decoded frame has no luma plane"
            );
            let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0).cast::<u8>();
            ensure!(!base.is_null(), "decoded frame has no readable luma plane");
            let width = CVPixelBufferGetWidthOfPlane(buffer, 0);
            let height = CVPixelBufferGetHeightOfPlane(buffer, 0);
            let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0);
            ensure!(
                stride >= width * 2,
                "decoded frame rows are shorter than its width"
            );
            // P010 stores its ten significant bits in the high bits of each
            // native-endian word. Signatures use 8-bit units only for motion
            // screening; exact equality below still compares all ten bits.
            Self::block_means(width, height, |x, y| unsafe {
                f64::from(base.add(y * stride + x * 2).cast::<u16>().read_unaligned() >> 6) / 4.0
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
            bail!(
                "frame is neither 8/10-bit bi-planar YUV nor RGBA half floats (pixel format {format:#x})"
            );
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

    /// Detect a small high-contrast region appearing or disappearing at once.
    /// A complete 3x2 or 2x3 block must cross in the same direction. A single
    /// edge, sparse highlights and alternating texture do not meet this test.
    fn local_discontinuity(&self, other: &Self) -> bool {
        const _: () = assert!(COLUMNS <= u32::BITS as usize);
        let mut prior = [0u32; 2];
        let mut older = prior;
        let mut clusters = [false; 2];
        let mut counts = [0u32; 2];
        for row in 0..ROWS {
            let mut mask = [0u32; 2];
            for col in 0..COLUMNS {
                let i = row * COLUMNS + col;
                let a = self.0[i];
                let b = other.0[i];
                if a.abs_diff(b) >= 96 {
                    mask[usize::from(a < b)] |= 1 << col;
                }
            }
            for direction in 0..2 {
                let two = mask[direction] & prior[direction];
                let three = two & older[direction];
                clusters[direction] |=
                    (two & (two >> 1) & (two >> 2)) != 0 || (three & (three >> 1)) != 0;
                counts[direction] += mask[direction].count_ones();
            }
            older = prior;
            prior = mask;
        }
        // Translation has both an entering and a leaving edge. Keep normal
        // motion synthesis when the opposite change has comparable support.
        (clusters[0] && counts[0] > counts[1] * 3) || (clusters[1] && counts[1] > counts[0] * 3)
    }

    /// Optical flow is unreliable across hard cuts and large local changes.
    /// Whole-frame means alone hide a fast object or occlusion in one band.
    pub(super) fn interpolation_risky(&self, other: &Self) -> bool {
        self.discontinuity(other) != Discontinuity::None
    }

    fn discontinuity(&self, other: &Self) -> Discontinuity {
        let mut total = 0usize;
        let mut strong = 0usize;
        let mut rows = [0usize; ROWS];
        let mut columns = [0usize; COLUMNS];
        for (index, (&a, &b)) in self.0.iter().zip(&other.0).enumerate() {
            let difference = usize::from(a.abs_diff(b));
            total += difference;
            strong += usize::from(difference >= 16);
            rows[index / COLUMNS] += difference;
            columns[index % COLUMNS] += difference;
        }
        let wide = total >= 18 * CELLS
            || (strong * 100 >= 3 * CELLS
                && (rows
                    .into_iter()
                    .any(|sum| sum >= 12 * COLUMNS && sum * ROWS >= 4 * total)
                    || columns
                        .into_iter()
                        .any(|sum| sum >= 12 * ROWS && sum * COLUMNS >= 4 * total)));
        if wide {
            Discontinuity::Wide
        } else if strong >= 6 && self.local_discontinuity(other) {
            Discontinuity::Localized
        } else {
            Discontinuity::None
        }
    }
}

/// Only controls admission to the optional layer trial. Fine texture can
/// disappear in the 32 × 18 motion signature, so sample actual adjacent luma
/// values while the same plane is locked. Err toward the baseline on sharp
/// sources. Never change which pictures or interpolation slots are retained.
fn dense_texture(width: usize, height: usize, read: impl Fn(usize, usize) -> u8) -> bool {
    if width < 2 || height < 2 {
        return true;
    }
    let mut edges = 0usize;
    let mut count = 0usize;
    for y in (0..height - 1).step_by((height / 65).max(1)) {
        for x in (0..width - 1).step_by((width / 97).max(1)) {
            let luma = read(x, y);
            edges += usize::from(
                luma.abs_diff(read(x + 1, y))
                    .max(luma.abs_diff(read(x, y + 1)))
                    >= 8,
            );
            count += 1;
        }
    }
    // A conservative short-circuit: at least 3% of sampled positions have
    // an 8-code-value edge. This is a heuristic, not a visual quality score.
    edges * 100 >= count * 3
}

/// Decoded frame timing and signatures for one video track.
pub(super) struct FrameSamples {
    pub info: source::SourceInfo,
    /// Presentation times in seconds, relative to the track start.
    pub times: Vec<f64>,
    pub signatures: Vec<Signature>,
    /// Exact visible Y and UV equality to the previous nonidentical decoded
    /// frame. The first frame is false; padding is outside the image.
    pub exact_repeats: Vec<bool>,
}

fn visible_rows_equal(
    left: &[u8],
    left_stride: usize,
    right: &[u8],
    right_stride: usize,
    width: usize,
    height: usize,
) -> bool {
    width > 0
        && height > 0
        && left_stride >= width
        && right_stride >= width
        && (0..height).all(|row| {
            let Some(left_start) = row.checked_mul(left_stride) else {
                return false;
            };
            let Some(right_start) = row.checked_mul(right_stride) else {
                return false;
            };
            let Some(left_end) = left_start.checked_add(width) else {
                return false;
            };
            let Some(right_end) = right_start.checked_add(width) else {
                return false;
            };
            match (
                left.get(left_start..left_end),
                right.get(right_start..right_end),
            ) {
                (Some(left), Some(right)) => left == right,
                _ => false,
            }
        })
}

/// Called only for a coarse-signature match. Keep one prior decoded buffer,
/// compare visible bytes using the standard slice comparison, and retain no
/// full-frame history or hashes. Unsupported representations stay distinct.
fn identical_biplanar(left: &CVPixelBuffer, right: &CVPixelBuffer) -> bool {
    let format = CVPixelBufferGetPixelFormatType(left);
    if ![
        kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
        kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
        kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
    ]
    .contains(&format)
        || CVPixelBufferGetPixelFormatType(right) != format
        || CVPixelBufferGetPlaneCount(left) != 2
        || CVPixelBufferGetPlaneCount(right) != 2
    {
        return false;
    }
    if unsafe { CVPixelBufferLockBaseAddress(left, CVPixelBufferLockFlags::ReadOnly) } != 0 {
        return false;
    }
    let _left = Unlock(left);
    if unsafe { CVPixelBufferLockBaseAddress(right, CVPixelBufferLockFlags::ReadOnly) } != 0 {
        return false;
    }
    let _right = Unlock(right);
    let component_bytes = if format == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        || format == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
    {
        2
    } else {
        1
    };
    for plane in 0..2 {
        let width = CVPixelBufferGetWidthOfPlane(left, plane);
        let height = CVPixelBufferGetHeightOfPlane(left, plane);
        if width != CVPixelBufferGetWidthOfPlane(right, plane)
            || height != CVPixelBufferGetHeightOfPlane(right, plane)
        {
            return false;
        }
        let Some(visible) = width.checked_mul(component_bytes * if plane == 0 { 1 } else { 2 })
        else {
            return false;
        };
        let left_stride = CVPixelBufferGetBytesPerRowOfPlane(left, plane);
        let right_stride = CVPixelBufferGetBytesPerRowOfPlane(right, plane);
        let left_base = CVPixelBufferGetBaseAddressOfPlane(left, plane).cast::<u8>();
        let right_base = CVPixelBufferGetBaseAddressOfPlane(right, plane).cast::<u8>();
        let Some(left_len) = left_stride.checked_mul(height) else {
            return false;
        };
        let Some(right_len) = right_stride.checked_mul(height) else {
            return false;
        };
        if left_base.is_null() || right_base.is_null() {
            return false;
        }
        // SAFETY: each plane is locked; its reported stride and height bound
        // the readable allocation. Only visible row bytes are compared.
        let equal = unsafe {
            visible_rows_equal(
                std::slice::from_raw_parts(left_base, left_len),
                left_stride,
                std::slice::from_raw_parts(right_base, right_len),
                right_stride,
                visible,
                height,
            )
        };
        if !equal {
            return false;
        }
    }
    true
}

#[derive(Default)]
struct ExactRepeatTracker {
    previous: Option<(Signature, CFRetained<CVPixelBuffer>)>,
}
impl ExactRepeatTracker {
    fn observe(&mut self, signature: &Signature, buffer: CFRetained<CVPixelBuffer>) -> bool {
        let repeat = self.previous.as_ref().is_some_and(|(prior, pixels)| {
            prior == signature && identical_biplanar(pixels, &buffer)
        });
        if !repeat {
            self.previous = Some((signature.clone(), buffer));
        }
        repeat
    }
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
    sample_input(source::open_input(input)?, range, progress)
}

/// Reuse one inspected input within a single analysis/import operation.
pub(super) fn sample_input(
    input: source::VideoInput,
    range: Option<CMTimeRange>,
    progress: &mut dyn FnMut(f64),
) -> Result<FrameSamples> {
    sample_input_with_evidence(input, range, true, progress)
}

/// Plain loop scoring uses signatures/timestamps only. Other consumers retain
/// full-component repeat evidence, including chroma and low ten-bit changes.
pub(super) fn sample_input_with_evidence(
    input: source::VideoInput,
    range: Option<CMTimeRange>,
    exact_evidence: bool,
    progress: &mut dyn FnMut(f64),
) -> Result<FrameSamples> {
    scan(input, range, exact_evidence, None, progress)
}

pub(super) fn scan(
    input: source::VideoInput,
    range: Option<CMTimeRange>,
    exact_evidence: bool,
    mut texture: Option<&mut bool>,
    progress: &mut dyn FnMut(f64),
) -> Result<FrameSamples> {
    let source::VideoInput {
        info,
        reader,
        track_output,
    } = input;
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
    let mut exact_repeats = Vec::new();
    let mut exact = ExactRepeatTracker::default();
    while let Some(sample) = unsafe { track_output.copyNextSampleBuffer() } {
        super::analysis_control::checkpoint()?;
        let pts = unsafe { sample.presentation_time_stamp().seconds() };
        ensure!(
            pts.is_finite(),
            "source frame has invalid presentation time"
        );
        let Some(buffer) = (unsafe { sample.image_buffer() }) else {
            bail!("decoded frame has no pixel buffer");
        };
        let signature = Signature::measure(&buffer, texture.as_deref_mut())?;
        let repeat = exact_evidence && exact.observe(&signature, buffer);
        signatures.push(signature);
        exact_repeats.push(repeat);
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
        exact_repeats,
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
    let report = diagnose_samples(&samples, media::layer_report(input)?);
    progress(1.0);
    Ok(report)
}

fn diagnose_samples(
    samples: &FrameSamples,
    temporal_layers: Option<media::LayerReport>,
) -> Diagnosis {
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
    let duplicate_frames = repeats
        .iter()
        .zip(&samples.exact_repeats)
        .filter(|(candidate, exact)| **candidate && **exact)
        .count();
    let frames = samples.times.len();
    let duplicate_ratio = duplicate_frames as f64 / frames as f64;
    let duration_seconds = samples.info.duration_seconds;
    let effective_fps = (frames - duplicate_frames) as f64 / duration_seconds;
    Diagnosis {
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
        recommend_tidy: duplicate_ratio > TIDY_DUPLICATE_RATIO,
        temporal_layers,
    }
}

#[cfg(test)]
mod exact_repeat_tests {
    use super::*;

    #[test]
    fn fine_detail_protection_is_independent_of_the_block_means() {
        assert!(!dense_texture(1920, 1080, |x, y| 32 + ((x + y) / 32) as u8));
        for (width, height) in [(1280, 720), (1920, 1080), (2560, 1440)] {
            assert!(dense_texture(width, height, |x, _| if x % 2 == 0 {
                24
            } else {
                224
            }));
            assert!(dense_texture(width, height, |_, y| if y % 2 == 0 {
                224
            } else {
                24
            }));
        }
    }

    use objc2_core_video::CVPixelBufferCreate;
    use std::ptr::{self, NonNull};

    fn pixels(format: u32, fine_y: bool, chroma: bool) -> CFRetained<CVPixelBuffer> {
        let mut raw = ptr::null_mut();
        assert_eq!(
            unsafe {
                CVPixelBufferCreate(
                    None,
                    320,
                    180,
                    format,
                    None,
                    NonNull::new(&mut raw).unwrap(),
                )
            },
            0
        );
        let buffer = unsafe { CFRetained::from_raw(NonNull::new(raw).unwrap()) };
        assert_eq!(
            unsafe { CVPixelBufferLockBaseAddress(&buffer, CVPixelBufferLockFlags(0)) },
            0
        );
        for plane in 0..CVPixelBufferGetPlaneCount(&buffer) {
            let length = CVPixelBufferGetBytesPerRowOfPlane(&buffer, plane)
                * CVPixelBufferGetHeightOfPlane(&buffer, plane);
            let base = CVPixelBufferGetBaseAddressOfPlane(&buffer, plane).cast::<u8>();
            let ten_bit = format == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
                || format == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange;
            if ten_bit {
                let words =
                    unsafe { std::slice::from_raw_parts_mut(base.cast::<u16>(), length / 2) };
                words.fill((if plane == 0 { 200 } else { 512 }) << 6);
                if plane == 0 && fine_y {
                    words[1] += 1 << 6;
                }
                if plane == 1 && chroma {
                    words[CVPixelBufferGetWidthOfPlane(&buffer, plane) * 2 - 1] += 1 << 6;
                }
                continue;
            }
            unsafe {
                ptr::write_bytes(base, if plane == 0 { 50 } else { 128 }, length);
            }
            if plane == 0 && fine_y {
                unsafe {
                    *base.add(1) += 1;
                }
            }
            if plane == 1 && chroma {
                let last_v = CVPixelBufferGetWidthOfPlane(&buffer, plane) * 2 - 1;
                unsafe {
                    *base.add(last_v) += 1;
                }
            }
        }
        unsafe {
            CVPixelBufferUnlockBaseAddress(&buffer, CVPixelBufferLockFlags(0));
        }
        buffer
    }

    #[test]
    fn decoded_equality_preserves_fine_luma_and_both_chroma_channels() {
        let original = pixels(
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            false,
            false,
        );
        let fine = pixels(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, true, false);
        let chroma = pixels(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, false, true);
        let signature = Signature::from_pixel_buffer(&original).unwrap();
        assert_eq!(signature, Signature::from_pixel_buffer(&fine).unwrap());
        assert_eq!(signature, Signature::from_pixel_buffer(&chroma).unwrap());
        let mut tracker = ExactRepeatTracker::default();
        assert!(!tracker.observe(&signature, original.clone()));
        assert!(tracker.observe(&signature, original.clone()));
        assert!(tracker.observe(&signature, original));
        assert!(
            !tracker.observe(&signature, fine.clone()),
            "fine luma motion was removed"
        );
        assert!(tracker.observe(&signature, fine));
        assert!(
            !tracker.observe(&signature, chroma.clone()),
            "chroma-only change was removed"
        );
        assert!(tracker.observe(&signature, chroma));
        let chroma_u = pixels(
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            false,
            false,
        );
        assert_eq!(
            unsafe { CVPixelBufferLockBaseAddress(&chroma_u, CVPixelBufferLockFlags(0)) },
            0
        );
        unsafe {
            *CVPixelBufferGetBaseAddressOfPlane(&chroma_u, 1).cast::<u8>() += 1;
            CVPixelBufferUnlockBaseAddress(&chroma_u, CVPixelBufferLockFlags(0));
        }
        assert!(
            !tracker.observe(&signature, chroma_u),
            "U-channel change was removed"
        );
        let unknown = pixels(kCVPixelFormatType_64RGBAHalf, false, false);
        assert!(!tracker.observe(&signature, unknown.clone()));
        assert!(
            !tracker.observe(&signature, unknown),
            "unknown pixel formats are not proof"
        );
    }

    #[test]
    fn ten_bit_repeat_detection_preserves_low_bits_in_luma_and_chroma() {
        for format in [
            kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
            kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
        ] {
            let original = pixels(format, false, false);
            let duplicate = pixels(format, false, false);
            let luma_change = pixels(format, true, false);
            let chroma_change = pixels(format, false, true);
            let signature = Signature::from_pixel_buffer(&original).unwrap();
            assert_eq!(signature, Signature([50; CELLS]));
            assert_eq!(
                signature,
                Signature::from_pixel_buffer(&luma_change).unwrap()
            );
            assert_eq!(
                signature,
                Signature::from_pixel_buffer(&chroma_change).unwrap()
            );
            let mut tracker = ExactRepeatTracker::default();
            assert!(!tracker.observe(&signature, original));
            assert!(tracker.observe(&signature, duplicate));
            assert!(
                !tracker.observe(&signature, luma_change.clone()),
                "ten-bit luma change collapsed to an 8-bit repeat"
            );
            assert!(tracker.observe(&signature, luma_change));
            assert!(
                !tracker.observe(&signature, chroma_change.clone()),
                "ten-bit chroma change collapsed to an 8-bit repeat"
            );
            assert!(tracker.observe(&signature, chroma_change));
        }
    }

    #[test]
    fn decoded_equality_ignores_padding_but_checks_each_visible_byte() {
        let left = [10, 20, 91, 92, 30, 40, 93, 94];
        let mut right = [10, 20, 51, 52, 53, 30, 40, 54, 55, 56];
        assert!(visible_rows_equal(&left, 4, &right, 5, 2, 2));
        right[6] += 1;
        assert!(!visible_rows_equal(&left, 4, &right, 5, 2, 2));
        assert!(!visible_rows_equal(&left, 1, &right, 5, 2, 2));
    }

    #[test]
    fn diagnosis_recommends_only_verified_removable_frames_not_vfr() {
        let times = vec![0.0, 0.04, 0.1, 0.14, 0.2, 0.24];
        let signatures = [20, 40, 40, 60, 80, 80]
            .map(|level| Signature([level; CELLS]))
            .to_vec();
        let mut samples = FrameSamples {
            info: source::SourceInfo {
                quality: Default::default(),
                duration_seconds: 0.3,
                nominal_fps: 24.0,
                width: 320,
                height: 180,
                display_width: 320,
                display_height: 180,
                track_start_seconds: 0.0,
                track_start_time: unsafe { CMTime::new(0, 24) },
                duration_time: unsafe { CMTime::new(3, 10) },
                transform: objc2_core_foundation::CGAffineTransform {
                    a: 1.0,
                    b: 0.0,
                    c: 0.0,
                    d: 1.0,
                    tx: 0.0,
                    ty: 0.0,
                },
            },
            times,
            signatures,
            exact_repeats: vec![false; 6],
        };
        let unique = diagnose_samples(&samples, None);
        assert!(unique.irregular_timing);
        assert_eq!(unique.duplicate_frames, 0);
        assert!(
            !unique.recommend_tidy,
            "coarse similarity or VFR is not removal evidence"
        );
        samples.exact_repeats = vec![false, false, true, false, false, true];
        let repeated = diagnose_samples(&samples, None);
        assert_eq!(repeated.duplicate_frames, 2);
        assert!(repeated.irregular_timing && repeated.recommend_tidy);
    }
}
