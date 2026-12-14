//! Short, private capability check for a measured local HEVC profile.
//! Probe only compression, before any expensive super resolution or motion
//! generation. The trial is never a source of frames for the actual output.
use super::*;
use crate::macos_live_lockscreen::{frame_processor::ImagePool, media::LayerReport};
use objc2_core_video::{
    CVPixelBufferGetBaseAddressOfPlane, CVPixelBufferGetBytesPerRowOfPlane,
    CVPixelBufferGetHeightOfPlane, CVPixelBufferGetPixelFormatType, CVPixelBufferGetPlaneCount,
    CVPixelBufferGetWidthOfPlane, CVPixelBufferLockBaseAddress, CVPixelBufferLockFlags,
    CVPixelBufferUnlockBaseAddress, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
};
use std::os::unix::fs::PermissionsExt;

pub(super) fn layered(layers: &LayerReport) -> bool {
    layers.vcl_counts[0] > 0 && layers.vcl_counts[1..].iter().any(|&n| n > 0)
}

pub(super) fn candidate(info: &SourceInfo, edit: NormalizedEdit) -> Option<(OutputPlan, f64)> {
    let fps = edit
        .interpolate_fps
        .map(f64::from)
        .unwrap_or(info.nominal_fps * edit.speed());
    let plan = OutputPlan::new(info, edit.output, fps).ok()?;
    (eligible(&plan, fps, edit, info.duration_seconds) && info.quality.can_use_fast_scaler())
        .then_some((plan, fps))
}

/// The synthetic encoder and the frame processor do not share surfaces.
/// The processor stays on its owner thread. A scoped worker finishes before
/// the actual compression session is created, including during cancellation.
pub(super) fn prepare(
    info: &SourceInfo,
    edit: NormalizedEdit,
    output: &Path,
    dense_texture: bool,
    synthesize: bool,
) -> (bool, Option<Interpolator>) {
    let Some((plan, fps)) = candidate(info, edit).filter(|_| !dense_texture) else {
        return (false, None);
    };
    let check = || {
        let started = Instant::now();
        let result = trial(info, plan, output, fps);
        diagnostic(serde_json::json!({
            "event":"layer_trial", "compatibility_first":matches!(result, Ok(true)),
            "trial_verified":result.is_ok(), "elapsed_ms":started.elapsed().as_secs_f64()*1000.
        }));
        result.unwrap_or(false)
    };
    if !synthesize
        || !info.quality.can_submit_original_first()
        || super::super::memory_pressure::under_pressure()
    {
        return (check(), None);
    }
    std::thread::scope(|scope| {
        let worker = std::thread::Builder::new()
            .name("layer-trial".into())
            .spawn_scoped(scope, || objc2::rc::autoreleasepool(|_| check()));
        let Ok(worker) = worker else {
            return (check(), None);
        };
        // Optional warm-up failure falls back to the usual serial
        // initialization, with its normal error and recovery handling.
        let processor = Interpolator::new(plan.width, plan.height, &info.quality).ok();
        (worker.join().unwrap_or(false), processor)
    })
}

/// Bound the optimization to measured profiles. Skip small plain jobs when
/// a trial would cost as much as simply finishing the original attempt.
fn eligible(plan: &OutputPlan, fps: f64, edit: NormalizedEdit, duration: f64) -> bool {
    matches!(
        (plan.width, plan.height),
        (1280, 720) | (1920, 1080) | (2560, 1440)
    ) && [24., 30., 60., 120., 240.]
        .into_iter()
        // AVFoundation can report the Float32 immediately next to an integer
        // (for example 60.0000038). Do not fold NTSC timing into the same case.
        .any(|rate: f64| (fps - rate).abs() <= rate * f64::from(f32::EPSILON))
        && (edit.interpolate_fps.is_some()
            || (!edit.tidy
                && (edit.output.super_resolution != SuperResolution::Off
                    || (edit.duration(duration) * fps).round() >= 96.)))
}

fn trial(info: &SourceInfo, plan: OutputPlan, output: &Path, fps: f64) -> Result<bool> {
    let tmp = tempfile::Builder::new()
        .prefix("layer-trial-")
        .permissions(std::fs::Permissions::from_mode(0o700))
        .tempdir_in(output.parent().context("Missing scratch directory")?)?;
    let (sink, writer) = SampleSink::start(&tmp.path().join("trial.mov"), plan.transform(info))?;
    let target = (&*sink as *const SampleSink) as *mut c_void;
    let session = create_session(
        plan.width,
        plan.height,
        fps,
        target,
        false,
        plan.bitrate_bps,
        &info.quality,
    )?;
    let encoder = encoder_diagnostic(&session.0);
    if encoder["hardware_encoder"] != true
        || encoder["encoder_id"] != "com.apple.videotoolbox.videoencoder.ave.hevc"
    {
        return Ok(false);
    }
    // The small synthetic signal tests layer support only. Its surfaces are
    // independent of the source-aware decode and full-precision processing path.
    let pool = ImagePool::raster(
        plan.width,
        plan.height,
        kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
    )?;
    let frames = [picture(&pool, plan, 0)?, picture(&pool, plan, 1)?];
    let mut report = EncodeReport::default();
    let mut last = None;
    let timebase = fps.round() as i32;
    for i in 0..16 {
        let pts = unsafe { CMTime::new(i, timebase) };
        let duration = unsafe { CMTime::new(1, timebase) };
        submit_frame(
            &session.0,
            &frames[i as usize % 2],
            pts,
            duration,
            &mut report,
            &mut last,
            &sink,
        )?;
    }
    let status = unsafe { session.0.complete_frames(kCMTimeInvalid) };
    drop(session);
    let written = writer.finish()?;
    ensure!(status == 0, "Trial flush failed");
    sink.validate_callbacks()?;
    validate_frame_timings(&report.frames, &written.frames)?;
    Ok(written.layers.vcl_counts[0] == 16 && !layered(&written.layers))
}

fn picture(pool: &ImagePool, plan: OutputPlan, offset: usize) -> Result<CFRetained<CVPixelBuffer>> {
    let buffer = pool.buffer()?;
    ensure!(
        CVPixelBufferGetPixelFormatType(&buffer) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            && CVPixelBufferGetPlaneCount(&buffer) == 2,
        "unexpected trial surface layout"
    );
    let flags = CVPixelBufferLockFlags::empty();
    let status = unsafe { CVPixelBufferLockBaseAddress(&buffer, flags) };
    ensure!(status == 0, "Cannot initialize trial frame");
    let result = (|| -> Result<()> {
        let width = plan.width as usize;
        for plane in 0..2 {
            let base = CVPixelBufferGetBaseAddressOfPlane(&buffer, plane).cast::<u8>();
            let stride = CVPixelBufferGetBytesPerRowOfPlane(&buffer, plane);
            let rows = CVPixelBufferGetHeightOfPlane(&buffer, plane);
            ensure!(
                !base.is_null()
                    && rows == (plan.height as usize >> plane)
                    && CVPixelBufferGetWidthOfPlane(&buffer, plane) == width >> plane
                    && stride >= width
                    && stride
                        .checked_mul(rows)
                        .is_some_and(|n| n <= isize::MAX as usize),
                "unexpected trial plane dimensions"
            );
            for y in 0..rows {
                // Both visible NV12 rows are width bytes, including interleaved
                // chroma. No padding or actual source surface is changed.
                let line = unsafe { std::slice::from_raw_parts_mut(base.add(y * stride), width) };
                if plane == 0 {
                    for (x, value) in line.iter_mut().enumerate() {
                        *value = 16 + (((x + offset * 9 + y) / 4) % 220) as u8;
                    }
                } else {
                    line.fill(128);
                }
            }
        }
        Ok(())
    })();
    let unlock = unsafe { CVPixelBufferUnlockBaseAddress(&buffer, flags) };
    result?;
    ensure!(unlock == 0, "trial surface unlock failed");
    Ok(buffer)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn plain_clips_need_enough_work_to_benefit_from_a_trial() {
        let mut plan = OutputPlan {
            width: 1920,
            height: 1080,
            display_width: 1920,
            display_height: 1080,
            bitrate_bps: 40_000_000,
        };
        let mut edit = NormalizedEdit::full();
        assert!(!eligible(&plan, 24., edit, 1.));
        assert!(eligible(&plan, 24., edit, 4.));
        assert!(eligible(&plan, f64::from(60_f32.next_up()), edit, 4.));
        assert!(eligible(&plan, f64::from(60_f32.next_down()), edit, 4.));
        assert!(!eligible(&plan, 60_000. / 1_001., edit, 4.));
        assert!(!eligible(&plan, 24_000. / 1_001., edit, 20.));
        edit.interpolate_fps = Some(240);
        edit.tidy = true;
        assert!(eligible(&plan, 240., edit, 0.5));
        plan.width = 3840;
        plan.height = 2160;
        assert!(!eligible(&plan, 240., edit, 10.));
    }
}
