//! Motion-interpolated in-between frames through VideoToolbox's frame-rate
//! conversion processor. Nothing here touches a file: callers hand in two
//! decoded frames and get back frames at the requested phases between them.
use super::frame_processor::{ImagePool, frame};
use super::protocol::{ErrorCode, failure_detailed};
use anyhow::{Result, ensure};
use objc2::{AnyThread, rc::Retained, runtime::ProtocolObject};
use objc2_core_foundation::CFRetained;
use objc2_core_media::CMTime;
use objc2_core_video::CVPixelBuffer;
use objc2_foundation::{NSArray, NSNumber};
use objc2_video_toolbox::{
    VTFrameProcessor, VTFrameRateConversionConfiguration,
    VTFrameRateConversionConfigurationQualityPrioritization, VTFrameRateConversionParameters,
    VTFrameRateConversionParametersSubmissionMode,
};
use std::cell::RefCell;
use std::ptr;

/// Bounds the destination images held by one conversion submission. Long
/// intervals (low effective source rate or slow playback) are emitted in
/// consecutive batches rather than allocating the entire interval at once.
pub(super) const MAX_BATCH_FRAMES: usize = 9;

fn unsupported(message: impl Into<String>, detail: super::protocol::UserDetail) -> anyhow::Error {
    failure_detailed(ErrorCode::EncodingFailed, message, detail)
}

/// One frame-rate-conversion session for a fixed frame size.
pub(super) struct Interpolator {
    processor: Retained<VTFrameProcessor>,
    pool: ImagePool,
    pub(super) original_first: bool,
    batch_limit: usize,
    constrained_batch_limit: usize,
    previous: RefCell<Option<SubmittedReferences>>,
}

struct SubmittedReferences {
    // Retain these buffers: a raw pointer alone can accidentally match a new
    // unrelated buffer allocated at the same address after its predecessor dies.
    first: CFRetained<CVPixelBuffer>,
    last: CFRetained<CVPixelBuffer>,
    final_phase: f32,
}

impl SubmittedReferences {
    fn mode(
        &self,
        first: &CVPixelBuffer,
        last: &CVPixelBuffer,
        first_phase: f32,
    ) -> VTFrameRateConversionParametersSubmissionMode {
        if ptr::eq(&*self.first, first) && ptr::eq(&*self.last, last) {
            if first_phase > self.final_phase {
                VTFrameRateConversionParametersSubmissionMode::SequentialReferencesUnchanged
            } else {
                VTFrameRateConversionParametersSubmissionMode::Random
            }
        } else if ptr::eq(&*self.last, first) {
            VTFrameRateConversionParametersSubmissionMode::Sequential
        } else {
            VTFrameRateConversionParametersSubmissionMode::Random
        }
    }
}

impl Interpolator {
    fn limits(pixels: usize, original_first: bool) -> (usize, usize) {
        let uhd = 3840 * 2160;
        if !original_first {
            // Preserve the previous grouping as well as the reference order.
            let legacy = (8 * uhd / pixels).clamp(1, 8);
            return (legacy, legacy);
        }
        // 24 -> 240 fps has exactly nine generated positions between originals.
        // Complete that interval in one call through 1080p. Limit larger
        // surfaces separately and never widen a batch during pressure.
        let normal = if pixels > uhd {
            1
        } else if pixels > 1920 * 1080 {
            8
        } else {
            MAX_BATCH_FRAMES
        };
        (normal, (4 * uhd / pixels).clamp(1, normal.min(8)))
    }

    pub fn new(width: i32, height: i32, quality: &super::source::SourceQuality) -> Result<Self> {
        ensure!(width > 0 && height > 0, "frame size must be positive");
        if !unsafe { VTFrameRateConversionConfiguration::isSupported() } {
            return Err(unsupported(
                "VTFrameRateConversion is not supported on this machine",
                super::protocol::UserDetail::new(
                    "backend.detail.interpolation_unsupported",
                    "This Mac does not support video frame interpolation. Turn off frame interpolation before importing.",
                ),
            ));
        }
        let configuration = unsafe {
            VTFrameRateConversionConfiguration::initWithFrameWidth_frameHeight_usePrecomputedFlow_qualityPrioritization_revision(
                VTFrameRateConversionConfiguration::alloc(),
                width as isize,
                height as isize,
                false,
                // Prefer the system quality mode; runtime cost depends on source and hardware.
                VTFrameRateConversionConfigurationQualityPrioritization::Quality,
                VTFrameRateConversionConfiguration::defaultRevision(),
            )
        }
        .ok_or_else(|| {
            unsupported(
                format!("VTFrameRateConversionConfiguration rejected {width}x{height}"),
                super::protocol::UserDetail::new("backend.detail.interpolation_dimensions", format!("The system frame interpolation processor does not support {width}×{height} frames.")).argument("width", width).argument("height", height),
            )
        })?;
        let pool = ImagePool::new(&*unsafe { configuration.destinationPixelBufferAttributes() })?;
        // At very large rasters even one RGBA16F picture uses hundreds of MB.
        // Additional submissions keep the same pair, every phase and quality.
        let pixels = width as usize * height as usize;
        let original_first = quality.can_submit_original_first();
        let (batch_limit, constrained_batch_limit) = Self::limits(pixels, original_first);
        let processor = unsafe { VTFrameProcessor::new() };
        unsafe {
            processor.startSessionWithConfiguration_error(ProtocolObject::from_ref(&*configuration))
        }
        .map_err(|error| {
            unsupported(
                format!("VTFrameProcessor startSession failed: {error:?}"),
                super::protocol::UserDetail::new("backend.detail.interpolation_start_failed", "The system frame interpolation processor could not start. Try again; if it still fails, turn off frame interpolation before importing."),
            )
        })?;
        Ok(Self {
            processor,
            pool,
            original_first,
            batch_limit,
            constrained_batch_limit,
            previous: RefCell::new(None),
        })
    }

    pub fn batch_limit(&self) -> usize {
        // Snapshot the limit for one source interval. A pressure callback
        // during a submission cannot invalidate its already allocated phases.
        if super::memory_pressure::under_pressure() {
            self.constrained_batch_limit
        } else {
            self.batch_limit
        }
    }

    /// Frames between `first` and `last` at the given phases, each strictly
    /// inside `0.0..1.0` and increasing, in the same order. Callers submit and
    /// release each batch before requesting the next one for the same pair.
    pub fn between(
        &self,
        first: &CVPixelBuffer,
        last: &CVPixelBuffer,
        phases: &[f32],
    ) -> Result<Vec<CFRetained<CVPixelBuffer>>> {
        ensure!(
            phases.len() <= self.batch_limit,
            "interpolation batch exceeds {} destination frames",
            self.batch_limit
        );
        // Also drain Foundation's temporary objects at each batch boundary.
        objc2::rc::autoreleasepool(|_| self.process_batch(first, last, phases))
    }

    /// Baseline for parity tests only: preserve the former single-submission
    /// path to compare the same phases against bounded conversion batches.
    #[cfg(test)]
    pub(super) fn between_reference_for_test(
        &self,
        first: &CVPixelBuffer,
        last: &CVPixelBuffer,
        phases: &[f32],
    ) -> Result<Vec<CFRetained<CVPixelBuffer>>> {
        objc2::rc::autoreleasepool(|_| self.process_batch(first, last, phases))
    }

    fn process_batch(
        &self,
        first: &CVPixelBuffer,
        last: &CVPixelBuffer,
        phases: &[f32],
    ) -> Result<Vec<CFRetained<CVPixelBuffer>>> {
        ensure!(!phases.is_empty(), "no interpolation phases requested");
        ensure!(
            phases.windows(2).all(|pair| pair[0] < pair[1])
                && phases.iter().all(|phase| *phase > 0.0 && *phase < 1.0),
            "interpolation phases must be increasing and strictly between 0 and 1: {phases:?}"
        );
        let source = frame(first, unsafe { CMTime::new(0, 1000) })?;
        let next = frame(last, unsafe { CMTime::new(1000, 1000) })?;
        let mut buffers = Vec::with_capacity(phases.len());
        let mut destinations = Vec::with_capacity(phases.len());
        let mut phase_numbers = Vec::with_capacity(phases.len());
        for &phase in phases {
            let buffer = self.pool.buffer()?;
            let frame = frame(&buffer, unsafe {
                CMTime::new((phase * 1000.0).round() as i64, 1000)
            })?;
            buffers.push(buffer);
            destinations.push(frame);
            phase_numbers.push(NSNumber::new_f32(phase));
        }
        // Taking the state clears the sequential hint if setup or processing
        // fails. Retained buffers remain alive while their identities are used.
        let previous = self.previous.take();
        let mode = previous.as_ref().map_or(
            VTFrameRateConversionParametersSubmissionMode::Random,
            |previous| previous.mode(first, last, phases[0]),
        );
        let parameters = unsafe {
            VTFrameRateConversionParameters::initWithSourceFrame_nextFrame_opticalFlow_interpolationPhase_submissionMode_destinationFrames(
                VTFrameRateConversionParameters::alloc(),
                &source,
                &next,
                None,
                &NSArray::from_retained_slice(&phase_numbers),
                mode,
                &NSArray::from_retained_slice(&destinations),
            )
        }
        .ok_or_else(|| anyhow::anyhow!("VTFrameRateConversionParameters rejected the request"))?;
        unsafe {
            self.processor
                .processWithParameters_error(ProtocolObject::from_ref(&*parameters))
        }
        .map_err(|error| {
            unsupported(
                format!("VTFrameProcessor process failed: {error:?}"),
                super::protocol::UserDetail::new("backend.detail.interpolation_failed", "The system frame interpolation processor failed while generating frames. The source video is unchanged. Try another selection or turn off frame interpolation."),
            )
        })?;
        *self.previous.borrow_mut() = Some(SubmittedReferences {
            first: CFRetained::from(first),
            last: CFRetained::from(last),
            final_phase: *phases.last().expect("validated nonempty phases"),
        });
        Ok(buffers)
    }
}

impl Drop for Interpolator {
    fn drop(&mut self) {
        unsafe { self.processor.endSession() };
    }
}

#[cfg(test)]
mod pressure_tests {
    use super::Interpolator;
    #[test]
    fn high_raster_limits_only_change_parallel_destination_ownership() {
        assert_eq!(Interpolator::limits(1920 * 1080, false), (8, 8));
        assert_eq!(Interpolator::limits(3840 * 2160, false), (8, 8));
        assert_eq!(Interpolator::limits(7680 * 4320, false), (2, 2));
        assert_eq!(Interpolator::limits(1920 * 1080, true), (9, 8));
        assert_eq!(Interpolator::limits(1920 * 1080 + 1, true), (8, 8));
        assert_eq!(Interpolator::limits(3840 * 2160, true), (8, 4));
        assert_eq!(Interpolator::limits(7680 * 4320, true), (1, 1));
        assert_eq!(Interpolator::limits(8192 * 4320, true), (1, 1));
    }
}
