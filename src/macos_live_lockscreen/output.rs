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
                valid_geometry(info, options.super_resolution),
                "Unsupported scaled frame dimensions"
            );
        }
        let budget = f64::from(transcode::target_bitrate(width, height, fps)?)
            * options.quality.multiplier();
        ensure!(
            budget <= f64::from(i32::MAX),
            "Requested encoding quality exceeds the supported bitrate"
        );
        Ok(Self {
            width,
            height,
            display_width: (f64::from(info.display_width) * scale).round() as i32,
            display_height: (f64::from(info.display_height) * scale).round() as i32,
            bitrate_bps: budget.round() as i32,
        })
    }

    pub(super) fn preview(info: &SourceInfo, edit: NormalizedEdit) -> Result<Self> {
        if edit.output.super_resolution != SuperResolution::Off {
            upscale::Capabilities::inspect(info).require(edit.output.super_resolution)?;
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

pub(super) fn valid_geometry(info: &SourceInfo, mode: SuperResolution) -> bool {
    // Keep the output within the local 8K HEVC/FRC pipeline. In particular
    // the processing order must also be usable when interpolation is enabled.
    [(info.width, 8192.), (info.height, 4320.)]
        .iter()
        .all(|&(dim, limit)| {
            let value = f64::from(dim) * mode.scale();
            value > 0.0 && value <= limit && value % 2.0 == 0.0
        })
}
