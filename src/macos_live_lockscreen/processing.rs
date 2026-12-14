//! Optional, source-independent recipe used for library-card annotations.
use super::edit::NormalizedEdit;
use serde::{Deserialize, Serialize};
use serde_json::Value;

pub(super) const ASSET_KEY: &str = "phontoProcessing";

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq)]
pub struct ProcessingMetadata {
    pub version: u32,
    pub source_duration_seconds: f64,
    pub edit: NormalizedEdit,
}

impl ProcessingMetadata {
    pub(super) fn new(source_duration_seconds: f64, edit: NormalizedEdit) -> Self {
        Self {
            version: if edit.output.is_default() { 1 } else { 2 },
            source_duration_seconds,
            edit,
        }
    }

    pub(super) fn is_valid(&self) -> bool {
        let duration = self.source_duration_seconds;
        let edit = self.edit;
        self.version == if edit.output.is_default() { 1 } else { 2 }
            && duration.is_finite()
            && duration > 0.0
            && duration < 9_000_000_000.0
            && edit.start_us >= 0
            && edit.speed_num > 0
            && edit.speed_den > 0
            && (0.25..=2.0).contains(&edit.speed())
            && edit.start() < edit.end(duration)
            && edit.end(duration) <= duration + 0.000001
            && edit
                .interpolate_fps
                .is_none_or(|rate| edit.tidy && super::edit::INTERPOLATION_RATES.contains(&rate))
    }

    /// Unknown versions and malformed optional data do not hide a legacy asset.
    /// No title parsing, source-path lookup or metadata repair happens on reads.
    pub(super) fn from_asset(asset: &Value) -> Option<Self> {
        let value: Self = serde_json::from_value(asset.get(ASSET_KEY)?.clone()).ok()?;
        value.is_valid().then_some(value)
    }
}
