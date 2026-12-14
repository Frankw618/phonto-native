//! HEVC session setup, color tags, temporal layers and scoped teardown.
#[cfg(test)]
use super::transcode::{TEST_CONSTANT_QUALITY, TEST_LOOKAHEAD};
use super::{source, transcode::encoding, writer::output_callback};
use anyhow::{Context, Result, bail};
use objc2_core_foundation::{
    CFBoolean, CFData, CFNumber, CFNumberType, CFRetained, CFString, CFType, kCFBooleanFalse,
    kCFBooleanTrue,
};
use objc2_core_media::kCMVideoCodecType_HEVC;
use objc2_video_toolbox::{
    VTCompressionSession, VTSessionCopyProperty, VTSessionSetProperty,
    kVTCompressionPropertyKey_AllowFrameReordering, kVTCompressionPropertyKey_AverageBitRate,
    kVTCompressionPropertyKey_BaseLayerFrameRate, kVTCompressionPropertyKey_ColorPrimaries,
    kVTCompressionPropertyKey_ContentLightLevelInfo, kVTCompressionPropertyKey_EncoderID,
    kVTCompressionPropertyKey_ExpectedFrameRate, kVTCompressionPropertyKey_GammaLevel,
    kVTCompressionPropertyKey_ICCProfile, kVTCompressionPropertyKey_MasteringDisplayColorVolume,
    kVTCompressionPropertyKey_MaxKeyFrameInterval,
    kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, kVTCompressionPropertyKey_ProfileLevel,
    kVTCompressionPropertyKey_RealTime, kVTCompressionPropertyKey_TransferFunction,
    kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder,
    kVTCompressionPropertyKey_YCbCrMatrix, kVTProfileLevel_HEVC_Main10_AutoLevel,
};
use std::{
    ffi::c_void,
    ptr::{self, NonNull},
};

const MAX_KEYFRAME_INTERVAL_SECS: f64 = 2.0;
const TEMPORAL_LAYER_COUNT: i32 = 2;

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

pub(super) fn create_session(
    width: i32,
    height: i32,
    source_fps: f64,
    sink_ptr: *mut c_void,
    real_time: bool,
    bitrate: i32,
    quality: &source::SourceQuality,
) -> Result<ActiveSession> {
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
    let session = ActiveSession(unsafe { CFRetained::from_raw(NonNull::new(raw).unwrap()) });
    configure_session(&session.0, source_fps, real_time, bitrate)?;
    configure_source_color(&session.0, quality)?;
    Ok(session)
}

/// Pixel-buffer attachments guide conversion, but do not reliably cause the
/// encoder to tag the resulting HEVC samples. Explicitly retain known source
/// color information; absent metadata stays unspecified rather than guessed.
fn configure_source_color(
    session: &VTCompressionSession,
    quality: &source::SourceQuality,
) -> Result<()> {
    unsafe {
        for (key, value, name) in [
            (
                kVTCompressionPropertyKey_ColorPrimaries,
                &quality.color_primaries,
                "ColorPrimaries",
            ),
            (
                kVTCompressionPropertyKey_TransferFunction,
                &quality.transfer_function,
                "TransferFunction",
            ),
            (
                kVTCompressionPropertyKey_YCbCrMatrix,
                &quality.ycbcr_matrix,
                "YCbCrMatrix",
            ),
        ] {
            if let Some(value) = value {
                vt_set(session, key, &CFString::from_str(value), name)?;
            }
        }
        for (key, value, name) in [
            (
                kVTCompressionPropertyKey_MasteringDisplayColorVolume,
                &quality.mastering_display,
                "MasteringDisplayColorVolume",
            ),
            (
                kVTCompressionPropertyKey_ContentLightLevelInfo,
                &quality.content_light_level,
                "ContentLightLevelInfo",
            ),
            (
                kVTCompressionPropertyKey_ICCProfile,
                &quality.icc_profile,
                "ICCProfile",
            ),
        ] {
            if let Some(value) = value {
                vt_set(session, key, &CFData::from_bytes(value), name)?;
            }
        }
        if let Some([h, v]) = quality.pixel_aspect.filter(|[h, v]| h != v) {
            use objc2_core_media::{
                kCMFormatDescriptionKey_PixelAspectRatioHorizontalSpacing as H,
                kCMFormatDescriptionKey_PixelAspectRatioVerticalSpacing as V,
            };
            let ratio = objc2_core_foundation::CFDictionary::<CFString, CFNumber>::from_slices(
                &[H, V],
                &[&cfnum_i32(h), &cfnum_i32(v)],
            );
            vt_set(
                session,
                objc2_video_toolbox::kVTCompressionPropertyKey_PixelAspectRatio,
                &ratio,
                "PixelAspectRatio",
            )?;
        }
        if let Some(gamma) = quality.gamma_level {
            vt_set(
                session,
                kVTCompressionPropertyKey_GammaLevel,
                &cfnum_f64(gamma),
                "GammaLevel",
            )?;
        }
    }
    Ok(())
}

/// Optional system support. Never synthesize proprietary side data in Phonto.
/// If unsupported the normal profile and final static checks remain in force.
pub(super) fn request_dynamic_hdr(session: &VTCompressionSession, preserve: bool) -> bool {
    unsafe {
        let key = objc2_video_toolbox::kVTCompressionPropertyKey_PreserveDynamicHDRMetadata;
        let Some(value) = (if preserve {
            kCFBooleanTrue
        } else {
            kCFBooleanFalse
        }) else {
            return false;
        };
        vt_set(session, key, value, "PreserveDynamicHDRMetadata").is_ok()
    }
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

pub(super) fn encoder_diagnostic(session: &VTCompressionSession) -> serde_json::Value {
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
    let number = |key: &CFString| {
        copied_session_property(session, key)
            .and_then(|value| value.downcast::<CFNumber>().ok())
            .and_then(|value| value.as_f64())
    };
    serde_json::json!({"hardware_encoder":hardware,"encoder_id":encoder_id,
        "session_average_bitrate":number(unsafe { kVTCompressionPropertyKey_AverageBitRate }),
        "session_constant_quality":number(&CFString::from_str("ConstantQualityFactor")),
        "session_lookahead":number(unsafe { objc2_video_toolbox::kVTCompressionPropertyKey_SuggestedLookAheadFrameCount })})
}

pub(super) fn temporal_rates(source_fps: f64) -> Result<(f64, i32)> {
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

        #[cfg(test)]
        let constant_quality = TEST_CONSTANT_QUALITY.get();
        #[cfg(not(test))]
        let constant_quality: Option<f64> = None;
        if constant_quality.is_none() {
            let avg = cfnum_i32(bitrate);
            vt_set(
                s,
                kVTCompressionPropertyKey_AverageBitRate,
                &avg,
                "AverageBitRate",
            )?;
        }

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
        #[cfg(test)]
        if let Some(frames) = TEST_LOOKAHEAD.get() {
            vt_set(
                s,
                objc2_video_toolbox::kVTCompressionPropertyKey_SuggestedLookAheadFrameCount,
                &cfnum_i32(frames),
                "SuggestedLookAheadFrameCount",
            )?;
        }
        if let Some(quality) = constant_quality {
            vt_set(
                s,
                &CFString::from_str("ConstantQualityFactor"),
                &cfnum_f64(quality),
                "ConstantQualityFactor",
            )?;
        }
    }
    Ok(())
}

// Invalidate before releasing callback storage even when encoding exits early.
pub(super) struct ActiveSession(pub(super) CFRetained<VTCompressionSession>);
impl Drop for ActiveSession {
    fn drop(&mut self) {
        unsafe { self.0.invalidate() };
    }
}
