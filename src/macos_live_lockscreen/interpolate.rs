//! Motion-interpolated in-between frames through VideoToolbox's frame-rate
//! conversion processor. Nothing here touches a file: callers hand in two
//! decoded frames and get back frames at the requested phases between them.
use super::protocol::{ErrorCode, failure_detailed};
use anyhow::{Result, bail, ensure};
use objc2::{AnyThread, rc::Retained, runtime::ProtocolObject};
use objc2_core_foundation::{CFDictionary, CFRetained};
use objc2_core_media::CMTime;
use objc2_core_video::{CVPixelBuffer, CVPixelBufferPool};
use objc2_foundation::{NSArray, NSNumber};
use objc2_video_toolbox::{
    VTFrameProcessor, VTFrameProcessorFrame, VTFrameRateConversionConfiguration,
    VTFrameRateConversionConfigurationQualityPrioritization, VTFrameRateConversionParameters,
    VTFrameRateConversionParametersSubmissionMode,
};
use std::cell::RefCell;
use std::ptr::{self, NonNull};

/// Bounds the destination images held by one conversion submission. Long
/// intervals (low effective source rate or slow playback) are emitted in
/// consecutive batches rather than allocating the entire interval at once.
pub(super) const MAX_BATCH_FRAMES: usize = 8;

fn unsupported(message: impl Into<String>, detail: super::protocol::UserDetail) -> anyhow::Error {
    failure_detailed(ErrorCode::EncodingFailed, message, detail)
}

/// One frame-rate-conversion session for a fixed frame size.
pub(super) struct Interpolator {
    processor: Retained<VTFrameProcessor>,
    pool: CFRetained<CVPixelBufferPool>,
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
    pub fn new(width: i32, height: i32) -> Result<Self> {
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
                // Quality mode costs only ~15% more time than normal mode at 4K.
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
        let attributes = unsafe { configuration.destinationPixelBufferAttributes() };
        // NSDictionary and CFDictionary are toll-free bridged.
        let attributes_cf: &CFDictionary =
            unsafe { &*(Retained::as_ptr(&attributes) as *const CFDictionary) };
        let mut raw: *mut CVPixelBufferPool = ptr::null_mut();
        let status = unsafe {
            CVPixelBufferPool::create(
                None,
                None,
                Some(attributes_cf),
                NonNull::new(&mut raw as *mut _).unwrap(),
            )
        };
        if status != 0 || raw.is_null() {
            unsafe { processor.endSession() };
            bail!("CVPixelBufferPoolCreate for interpolated frames failed: CVReturn {status}");
        }
        let pool = unsafe { CFRetained::from_raw(NonNull::new(raw).unwrap()) };
        Ok(Self {
            processor,
            pool,
            previous: RefCell::new(None),
        })
    }

    fn destination_buffer(&self) -> Result<CFRetained<CVPixelBuffer>> {
        let mut raw: *mut CVPixelBuffer = ptr::null_mut();
        let status = unsafe {
            CVPixelBufferPool::create_pixel_buffer(
                None,
                &self.pool,
                NonNull::new(&mut raw as *mut _).unwrap(),
            )
        };
        if status != 0 || raw.is_null() {
            bail!("CVPixelBufferPoolCreatePixelBuffer failed: CVReturn {status}");
        }
        Ok(unsafe { CFRetained::from_raw(NonNull::new(raw).unwrap()) })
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
            phases.len() <= MAX_BATCH_FRAMES,
            "interpolation batch exceeds {MAX_BATCH_FRAMES} destination frames"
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
        let source = unsafe {
            VTFrameProcessorFrame::initWithBuffer_presentationTimeStamp(
                VTFrameProcessorFrame::alloc(),
                first,
                CMTime::new(0, 1000),
            )
        }
        .ok_or_else(|| anyhow::anyhow!("VTFrameProcessorFrame rejected the source frame"))?;
        let next = unsafe {
            VTFrameProcessorFrame::initWithBuffer_presentationTimeStamp(
                VTFrameProcessorFrame::alloc(),
                last,
                CMTime::new(1000, 1000),
            )
        }
        .ok_or_else(|| anyhow::anyhow!("VTFrameProcessorFrame rejected the next frame"))?;
        let mut buffers = Vec::with_capacity(phases.len());
        let mut destinations = Vec::with_capacity(phases.len());
        let mut phase_numbers = Vec::with_capacity(phases.len());
        for &phase in phases {
            let buffer = self.destination_buffer()?;
            let frame = unsafe {
                VTFrameProcessorFrame::initWithBuffer_presentationTimeStamp(
                    VTFrameProcessorFrame::alloc(),
                    &buffer,
                    CMTime::new((phase * 1000.0).round() as i64, 1000),
                )
            }
            .ok_or_else(|| anyhow::anyhow!("VTFrameProcessorFrame rejected a destination"))?;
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
