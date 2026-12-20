//! A single geometry and rate budget shared by preflight, encoding and checks.
use super::{
    edit::{NormalizedEdit, OutputOptions, SuperResolution},
    source::SourceInfo,
    transcode, upscale,
};
use anyhow::{Result, ensure};
use objc2_core_foundation::CGAffineTransform;
use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq)]
pub struct OutputPlan {
    pub width: i32,
    pub height: i32,
    pub display_width: i32,
    pub display_height: i32,
    pub bitrate_bps: i32,
}

impl OutputPlan {
    pub(super) fn new(info: &SourceInfo, options: OutputOptions, fps: f64) -> Result<Self> {
        let scale = options.super_resolution.scale();
        let width = (f64::from(info.width) * scale) as i32;
        let height = (f64::from(info.height) * scale) as i32;
        if options.super_resolution != SuperResolution::Off {
            ensure!(
                upscale_modes(info.width, info.height).contains(&options.super_resolution),
                "Unsupported scaled frame dimensions"
            );
        }
        Ok(Self {
            width,
            height,
            display_width: (f64::from(info.display_width) * scale).round() as i32,
            display_height: (f64::from(info.display_height) * scale).round() as i32,
            bitrate_bps: transcode::target_bitrate(width, height, fps, options.quality)?,
        })
    }

    pub(super) fn preview(info: &SourceInfo, edit: NormalizedEdit) -> Result<Self> {
        if edit.output.super_resolution != SuperResolution::Off {
            upscale::Capabilities::inspect(info).require(
                info.width,
                info.height,
                edit.output.super_resolution,
            )?;
        }
        Self::new(
            info,
            edit.output,
            edit.interpolate_fps
                .map(f64::from)
                .unwrap_or(info.nominal_fps * edit.speed()),
        )
    }

    pub(super) fn transform(&self, info: &SourceInfo) -> CGAffineTransform {
        let mut transform = info.transform;
        // Preserve rotation/reflection. Translation is expressed in pixels.
        let factor = f64::from(self.width) / f64::from(info.width);
        transform.tx *= factor;
        transform.ty *= factor;
        transform
    }
}

pub(super) fn upscale_modes(width: i32, height: i32) -> &'static [SuperResolution] {
    use SuperResolution::*;
    // Match encoded pixels, independently of the track's display transform.
    // Older 4x recipe identifiers remain readable, even for a 960x540 source.
    match (width.max(height), width.min(height)) {
        (1280, 720) => &[Triple],
        (1920, 1080) => &[Double, FastDouble],
        (2560, 1440) => &[OneAndHalf, FastHalf],
        _ => &[],
    }
}
