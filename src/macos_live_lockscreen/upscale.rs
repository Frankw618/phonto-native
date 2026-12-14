//! Native video super resolution. Sessions and temporal references never
//! cross clips, discontinuities or encoder retries. No implicit downloads.
use super::{
    edit::SuperResolution as Mode,
    frame_processor::{ImagePool, frame},
    frames::Signature,
    output::{self, OutputPlan},
    protocol::{self, ErrorCode, UserDetail},
    source::SourceInfo,
    tiles::{Layout, Mosaic},
};
use anyhow::{Context, Result, anyhow, ensure};
use objc2::{AnyThread, rc::Retained, runtime::ProtocolObject};
use objc2_core_foundation::CFRetained;
use objc2_core_media::CMTime;
use objc2_core_video::{
    CVBuffer, CVPixelBuffer, CVPixelBufferFillExtendedPixels, CVPixelBufferGetHeight,
    CVPixelBufferGetWidth,
};
use objc2_video_toolbox::{
    VTFrameProcessor as Processor, VTFrameProcessorFrame as Frame,
    VTLowLatencySuperResolutionScalerConfiguration as Fast,
    VTLowLatencySuperResolutionScalerParameters as FastParameters,
    VTPixelTransferSession as Transfer, VTSuperResolutionScalerConfiguration as Quality,
    VTSuperResolutionScalerConfigurationInputType as InputType,
    VTSuperResolutionScalerConfigurationModelStatus as Status,
    VTSuperResolutionScalerConfigurationQualityPrioritization as Priority,
    VTSuperResolutionScalerParameters as Parameters,
    VTSuperResolutionScalerParametersSubmissionMode as Submission,
};
use serde::{Deserialize, Serialize};
use std::ptr::{self, NonNull};

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Capabilities {
    pub available: Vec<Mode>,
    pub model: ModelState,
    pub model_width: i32,
    pub model_height: i32,
}
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ModelState {
    Unavailable,
    DownloadRequired,
    Downloading,
    Ready,
}

fn quality_config(info: &SourceInfo) -> Option<Retained<Quality>> {
    let (w, h) = Layout::new(info.width, info.height).dimensions();
    if !unsafe { Quality::isSupported() } {
        return None;
    }
    if !unsafe { Quality::supportedScaleFactors() }
        .to_vec()
        .iter()
        .any(|v| v.intValue() == 4)
    {
        return None;
    }
    unsafe {
        Quality::initWithFrameWidth_frameHeight_scaleFactor_inputType_usePrecomputedFlow_qualityPrioritization_revision(
        Quality::alloc(),w as isize,h as isize,4,InputType::Video,false,Priority::Normal,Quality::defaultRevision())
    }
}

impl Capabilities {
    pub(super) fn inspect(info: &SourceInfo) -> Self {
        let mut available = Vec::new();
        let (model_width, model_height) = Layout::new(info.width, info.height).dimensions();
        let editing = [Mode::OneAndHalf, Mode::Double, Mode::Triple, Mode::Quad];
        let model = editing
            .iter()
            .any(|&m| output::valid_geometry(info, m))
            .then(|| quality_config(info))
            .flatten()
            .map_or(ModelState::Unavailable, |config| {
                match unsafe { config.configurationModelStatus() } {
                    Status::Ready => ModelState::Ready,
                    Status::Downloading => ModelState::Downloading,
                    Status::DownloadRequired => ModelState::DownloadRequired,
                    _ => ModelState::Unavailable,
                }
            });
        if model == ModelState::Ready {
            available.extend(
                editing
                    .into_iter()
                    .filter(|&m| output::valid_geometry(info, m)),
            );
        }
        // Low latency requires video-range, eight-bit NV12. Never narrow
        // unknown/HDR/full-range video silently merely to expose another mode.
        if info.quality.can_use_fast_scaler() && unsafe { Fast::isSupported() } {
            let factors = unsafe {
                Fast::supportedScaleFactorsForFrameWidth_frameHeight(
                    info.width as isize,
                    info.height as isize,
                )
            }
            .to_vec();
            available.extend(
                [Mode::FastHalf, Mode::FastDouble, Mode::FastQuad]
                    .into_iter()
                    .filter(|&m| {
                        output::valid_geometry(info, m)
                            && factors.iter().any(|v| v.doubleValue() == m.scale())
                    }),
            );
        }
        Self {
            available,
            model,
            model_width,
            model_height,
        }
    }
    pub(super) fn require(&self, mode: Mode) -> Result<()> {
        if mode == Mode::Off || self.available.contains(&mode) {
            return Ok(());
        }
        if mode.temporal()
            && matches!(
                self.model,
                ModelState::DownloadRequired | ModelState::Downloading
            )
        {
            return Err(protocol::failure_detailed(
                ErrorCode::InvalidInput,
                "Super-resolution model unavailable",
                UserDetail::new(
                    "backend.detail.sr_model",
                    "The Apple video super-resolution model is not ready. Finish downloading it before importing.",
                ),
            ));
        }
        Err(protocol::failure_detailed(
            ErrorCode::InvalidInput,
            "Unsupported super-resolution mode",
            UserDetail::new(
                "backend.detail.sr_unsupported",
                "This video does not support the selected super-resolution mode. Select a supported mode or turn it off.",
            ),
        ))
    }
}

struct Converter(CFRetained<Transfer>);
impl Converter {
    fn new() -> Result<Self> {
        let mut raw = ptr::null_mut();
        let code = unsafe { Transfer::create(None, NonNull::from(&mut raw)) };
        ensure!(code == 0, "Pixel transfer initialization failed: {code}");
        Ok(Self(unsafe {
            CFRetained::from_raw(NonNull::new(raw).context("Missing pixel transfer session")?)
        }))
    }
    fn convert(
        &self,
        input: &CVPixelBuffer,
        pool: &ImagePool,
    ) -> Result<CFRetained<CVPixelBuffer>> {
        let buffer = pool.buffer()?;
        let code = unsafe { self.0.transfer_image(input, &buffer) };
        ensure!(
            code == 0,
            "Super-resolution pixel conversion failed: {code}"
        );
        Ok(buffer)
    }
}
impl Drop for Converter {
    fn drop(&mut self) {
        unsafe { self.0.invalidate() }
    }
}

struct Reference {
    source: Retained<Frame>,
    result: Retained<Frame>,
    signature: Signature,
    time: f64,
}
enum Algorithm {
    Fast {
        input: ImagePool,
    },
    Temporal {
        references: Vec<Option<Box<Reference>>>,
    },
}

pub(super) struct Upscaler {
    session: ScaleSession,
    mosaic: Option<Mosaic>,
}
struct ScaleSession {
    processor: Retained<Processor>,
    algorithm: Algorithm,
    destination: ImagePool,
    conversion: Option<ImagePool>,
    transfer: Converter,
    plan: OutputPlan,
    max_gap: f64,
}

impl Upscaler {
    pub(super) fn new(
        info: &SourceInfo,
        plan: OutputPlan,
        mode: Mode,
        interpolate: bool,
    ) -> Result<Option<Self>> {
        if mode == Mode::Off {
            return Ok(None);
        }
        Capabilities::inspect(info).require(mode)?;
        let layout = Layout::new(info.width, info.height);
        let mosaic = if mode.temporal() && layout.count() > 1 {
            Some(Mosaic::new(layout, mode.scale())?)
        } else {
            None
        };
        let (w, h) = layout.dimensions();
        let plan = if mosaic.is_some() {
            OutputPlan {
                width: (f64::from(w) * mode.scale()) as i32,
                height: (f64::from(h) * mode.scale()) as i32,
                ..plan
            }
        } else {
            plan
        };
        let processor = unsafe { Processor::new() };
        let transfer = Converter::new()?;
        // Apple's video editing model produces a native 4x reference. Smaller
        // targets are resampled once in half float, never via a compressed file.
        let conversion =
            if (mode.temporal() && mode != Mode::Quad) || (!mode.temporal() && interpolate) {
                Some(ImagePool::half(plan.width, plan.height)?)
            } else {
                None
            };
        let (algorithm, destination, started) = if mode.temporal() {
            let configuration =
                quality_config(info).context("Super-resolution configuration changed")?;
            ensure!(
                unsafe { configuration.configurationModelStatus() } == Status::Ready,
                "Super-resolution model unavailable"
            );
            let pool =
                ImagePool::new(&*unsafe { configuration.destinationPixelBufferAttributes() })?;
            let started = unsafe {
                processor
                    .startSessionWithConfiguration_error(ProtocolObject::from_ref(&*configuration))
            };
            (
                Algorithm::Temporal {
                    references: (0..layout.count()).map(|_| None).collect(),
                },
                pool,
                started,
            )
        } else {
            let configuration = unsafe {
                Fast::initWithFrameWidth_frameHeight_scaleFactor(
                    Fast::alloc(),
                    info.width as isize,
                    info.height as isize,
                    mode.scale() as f32,
                )
            };
            let input = ImagePool::new(&*unsafe { configuration.sourcePixelBufferAttributes() })?;
            let pool =
                ImagePool::new(&*unsafe { configuration.destinationPixelBufferAttributes() })?;
            let started = unsafe {
                processor
                    .startSessionWithConfiguration_error(ProtocolObject::from_ref(&*configuration))
            };
            (Algorithm::Fast { input }, pool, started)
        };
        started.map_err(|e| processing_error(format!("Super-resolution session failed: {e:?}")))?;
        Ok(Some(Self {
            mosaic,
            session: ScaleSession {
                processor,
                algorithm,
                destination,
                conversion,
                transfer,
                plan,
                max_gap: (3.0 / info.nominal_fps).max(0.12),
            },
        }))
    }

    pub(super) fn render(
        &mut self,
        source: &CVPixelBuffer,
        pts: CMTime,
    ) -> Result<CFRetained<CVPixelBuffer>> {
        let session = &mut self.session;
        let run = |index, buffer: &CVPixelBuffer| -> Result<_> {
            objc2::rc::autoreleasepool(|_| session.render_inner(index, buffer, pts))
        };
        let result = match &self.mosaic {
            Some(mosaic) => mosaic.render(source, run),
            None => {
                let mut run = run;
                run(0, source)
            }
        }
        .map_err(|e| {
            if super::protocol::code(&e) == "cancelled" {
                e
            } else {
                processing_error(format!("{e:#}"))
            }
        })?;
        // Clean apertures and display dimensions describe the source raster.
        // Retain color metadata and let the destination describe its own size.
        if self.mosaic.is_some() {
            propagate_color(source, &result);
        }
        Ok(result)
    }
}

pub(super) fn propagate_color(source: &CVPixelBuffer, output: &CVPixelBuffer) {
    use objc2_core_video::{
        kCVImageBufferCleanApertureKey, kCVImageBufferDisplayDimensionsKey,
        kCVImageBufferPreferredCleanApertureKey,
    };
    CVBuffer::propagate_attachments(source, output);
    for key in unsafe {
        [
            kCVImageBufferCleanApertureKey,
            kCVImageBufferPreferredCleanApertureKey,
            kCVImageBufferDisplayDimensionsKey,
        ]
    } {
        output.remove_attachment(key);
    }
}

impl ScaleSession {
    fn render_inner(
        &mut self,
        index: usize,
        source: &CVPixelBuffer,
        pts: CMTime,
    ) -> Result<CFRetained<CVPixelBuffer>> {
        let out = self.destination.buffer()?;
        let destination = frame(&out, pts)?;
        match &mut self.algorithm {
            Algorithm::Temporal { references } => {
                let contiguous = references.len() == 1;
                let previous = &mut references[index];
                let current = frame(source, pts)?;
                let signature = Signature::from_pixel_buffer(source)?;
                let time = unsafe { pts.seconds() };
                if previous.as_ref().is_some_and(|last| {
                    time <= last.time
                        || time - last.time > self.max_gap
                        || last.signature.interpolation_risky(&signature)
                }) {
                    *previous = None;
                }
                let mode = if contiguous && previous.is_some() {
                    Submission::Sequential
                } else {
                    Submission::Random
                };
                let args=unsafe{Parameters::initWithSourceFrame_previousFrame_previousOutputFrame_opticalFlow_submissionMode_destinationFrame(
                    Parameters::alloc(),&current,previous.as_ref().map(|p|&*p.source),previous.as_ref().map(|p|&*p.result),None,mode,&destination)}
                    .context("Invalid super-resolution references")?;
                unsafe {
                    self.processor
                        .processWithParameters_error(ProtocolObject::from_ref(&*args))
                }
                .map_err(|e| anyhow!("Super-resolution processing failed: {e:?}"))?;
                // Each VTFrameProcessorFrame retains its buffer.
                *previous = Some(Box::new(Reference {
                    source: current,
                    result: destination,
                    signature,
                    time,
                }));
            }
            Algorithm::Fast { input } => {
                let nv12 = self.transfer.convert(source, input)?;
                let _ = CVPixelBufferFillExtendedPixels(&nv12);
                let current = frame(&nv12, pts)?;
                let args = unsafe {
                    FastParameters::initWithSourceFrame_destinationFrame(
                        FastParameters::alloc(),
                        &current,
                        &destination,
                    )
                };
                unsafe {
                    self.processor
                        .processWithParameters_error(ProtocolObject::from_ref(&*args))
                }
                .map_err(|e| anyhow!("Low latency scaling failed: {e:?}"))?;
            }
        }
        propagate_color(source, &out);
        let result = if let Some(pool) = &self.conversion {
            self.transfer.convert(&out, pool)?
        } else {
            out
        };
        ensure!(
            CVPixelBufferGetWidth(&result) == self.plan.width as usize
                && CVPixelBufferGetHeight(&result) == self.plan.height as usize,
            "Unexpected scaled dimensions"
        );
        Ok(result)
    }
}
fn processing_error(detail: String) -> anyhow::Error {
    protocol::failure_detailed(
        ErrorCode::EncodingFailed,
        detail,
        UserDetail::new(
            "backend.detail.sr_failed",
            "Apple video super resolution could not process this clip. Try a smaller output size or turn it off.",
        ),
    )
}
impl Drop for ScaleSession {
    fn drop(&mut self) {
        unsafe { self.processor.endSession() }
    }
}
