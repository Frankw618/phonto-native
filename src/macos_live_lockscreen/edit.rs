use anyhow::{Result, ensure};
use serde::{Deserialize, Serialize};
use uuid::Uuid;

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize, clap::ValueEnum)]
#[serde(rename_all = "kebab-case")]
pub enum EncodingQuality {
    #[default]
    Standard,
    High,
    Ultra,
}

impl EncodingQuality {
    pub fn multiplier(self) -> f64 {
        match self {
            Self::Standard => 1.0,
            Self::High => 1.5,
            Self::Ultra => 2.0,
        }
    }
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize, clap::ValueEnum)]
pub enum SuperResolution {
    #[default]
    #[serde(rename = "off")]
    Off,
    #[value(name = "fast-1.5x")]
    #[serde(rename = "fast-1.5x")]
    FastHalf,
    #[value(name = "fast-2x")]
    #[serde(rename = "fast-2x")]
    FastDouble,
    #[value(name = "fast-4x")]
    #[serde(rename = "fast-4x")]
    FastQuad,
    #[value(name = "quality-1.5x")]
    #[serde(rename = "quality-1.5x")]
    OneAndHalf,
    #[value(name = "quality-2x")]
    #[serde(rename = "quality-2x")]
    Double,
    #[value(name = "quality-3x")]
    #[serde(rename = "quality-3x")]
    Triple,
    #[value(name = "quality-4x")]
    #[serde(rename = "quality-4x")]
    Quad,
}

impl SuperResolution {
    pub fn scale(self) -> f64 {
        match self {
            Self::Off => 1.0,
            Self::FastHalf | Self::OneAndHalf => 1.5,
            Self::Double | Self::FastDouble => 2.0,
            Self::Triple => 3.0,
            Self::Quad | Self::FastQuad => 4.0,
        }
    }
    pub fn temporal(self) -> bool {
        matches!(
            self,
            Self::OneAndHalf | Self::Double | Self::Triple | Self::Quad
        )
    }
}

#[derive(clap::Args, Clone, Copy, Debug, Default, Serialize, Deserialize, PartialEq, Eq)]
pub struct OutputOptions {
    /// Apply supported system video super resolution before frame interpolation.
    #[arg(long, value_enum,default_value_t=SuperResolution::Off)]
    pub super_resolution: SuperResolution,
    /// HEVC average bitrate budget: standard, 1.5 times or twice standard.
    #[arg(long,value_enum,default_value_t=EncodingQuality::Standard)]
    pub quality: EncodingQuality,
}

impl OutputOptions {
    pub fn is_default(&self) -> bool {
        *self == Self::default()
    }
}

#[derive(clap::Args, Clone, Copy, Debug, Default)]
pub struct EditInput {
    /// Clip start in seconds relative to the video track.
    #[arg(long, allow_hyphen_values = true)]
    pub start: Option<f64>,
    /// Clip end in seconds; omitted means the video track's end.
    #[arg(long, allow_hyphen_values = true)]
    pub end: Option<f64>,
    /// Playback speed, from 0.25 to 2.0; default 1.0.
    #[arg(long, allow_hyphen_values = true)]
    pub speed: Option<f64>,
    /// Conservatively merge identical repeated pictures while preserving
    /// source timing, intentional holds and the selected clip boundaries.
    #[arg(long)]
    pub tidy_frames: bool,
    /// Generate motion-interpolated frames so the output plays at 120 or
    /// 240 fps; implies `--tidy-frames`.
    #[arg(long, allow_hyphen_values = true)]
    pub interpolate_fps: Option<i32>,
    #[command(flatten)]
    pub output: OutputOptions,
}
impl EditInput {
    pub fn specified(self) -> bool {
        self.start.is_some()
            || self.end.is_some()
            || self.speed.is_some()
            || self.tidy_frames
            || self.interpolate_fps.is_some()
            || !self.output.is_default()
    }
}

/// Output rates the lock-screen player is known to handle; Apple's own
/// aerials on macOS 26/27 ship at 240 fps.
pub const INTERPOLATION_RATES: [i32; 2] = [120, 240];

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
pub struct NormalizedEdit {
    pub start_us: i64,
    pub end_us: Option<i64>,
    pub speed_num: i32,
    pub speed_den: i32,
    /// Identical repeated pictures merged while preserving source timing and
    /// holds. Absent in older records means `false`.
    #[serde(default)]
    pub tidy: bool,
    /// Target rate of motion-interpolated output, always together with
    /// `tidy`. Absent in records written before the option existed.
    #[serde(default)]
    pub interpolate_fps: Option<i32>,
    #[serde(default, skip_serializing_if = "OutputOptions::is_default")]
    pub output: OutputOptions,
}
impl NormalizedEdit {
    pub fn full() -> Self {
        Self {
            start_us: 0,
            end_us: None,
            speed_num: 1,
            speed_den: 1,
            tidy: false,
            interpolate_fps: None,
            output: OutputOptions::default(),
        }
    }
    pub fn normalize(input: EditInput, duration: f64) -> Result<Self> {
        ensure!(
            duration.is_finite() && duration > 0.0 && duration < 9_000_000_000.0,
            "video duration is not usable"
        );
        let start = input.start.unwrap_or(0.0);
        let end = input.end.unwrap_or(duration);
        let speed = input.speed.unwrap_or(1.0);
        ensure!(
            start.is_finite() && end.is_finite() && speed.is_finite(),
            "clip times and speed must be finite"
        );
        ensure!(
            (0.25..=2.0).contains(&speed),
            "speed must be between 0.25 and 2.0"
        );
        ensure!(
            start >= 0.0 && start < end && end <= duration,
            "clip range must satisfy 0 <= start < end <= duration"
        );
        if let Some(rate) = input.interpolate_fps {
            ensure!(
                INTERPOLATION_RATES.contains(&rate),
                "interpolation rate must be one of {INTERPOLATION_RATES:?}"
            );
        }
        let start_us = (start * 1_000_000.0).round() as i64;
        let end_us = (end * 1_000_000.0).round() as i64;
        let duration_us = (duration * 1_000_000.0).round() as i64;
        ensure!(
            start_us < end_us,
            "clip is too short after microsecond normalization"
        );
        let numerator = (speed * 1_000_000.0).round() as i32;
        let denominator = 1_000_000;
        let divisor = gcd(numerator, denominator);
        Ok(Self {
            start_us,
            end_us: if end_us == duration_us {
                None
            } else {
                Some(end_us)
            },
            speed_num: numerator / divisor,
            speed_den: denominator / divisor,
            tidy: input.tidy_frames || input.interpolate_fps.is_some(),
            interpolate_fps: input.interpolate_fps,
            output: input.output,
        })
    }
    pub fn speed(self) -> f64 {
        f64::from(self.speed_num) / f64::from(self.speed_den)
    }
    pub fn start(self) -> f64 {
        self.start_us as f64 / 1_000_000.0
    }
    pub fn end(self, duration: f64) -> f64 {
        self.end_us.map_or(duration, |n| n as f64 / 1_000_000.0)
    }
    pub fn duration(self, source_duration: f64) -> f64 {
        (self.end(source_duration) - self.start()) / self.speed()
    }
    pub fn variant_id(self, source_id: &str) -> String {
        if self == Self::full() {
            return source_id.to_owned();
        }
        let namespace = Uuid::parse_str(source_id).expect("source IDs are generated UUIDs");
        let end = self
            .end_us
            .map_or_else(|| "full".to_owned(), |n| n.to_string());
        let mut key = format!(
            "phonto-variant-v1\0{}\0{end}\0{}/{}",
            self.start_us, self.speed_num, self.speed_den
        );
        // Untidied edits keep the identity they had before the option existed.
        if self.tidy {
            key.push_str("\0tidy");
        }
        if let Some(rate) = self.interpolate_fps {
            key.push_str(&format!("\0fps{rate}"));
        }
        use clap::ValueEnum;
        if self.output.super_resolution != SuperResolution::Off {
            key.push_str("\0sr:");
            key.push_str(
                self.output
                    .super_resolution
                    .to_possible_value()
                    .unwrap()
                    .get_name(),
            );
        }
        if self.output.quality != EncodingQuality::Standard {
            key.push_str("\0quality:");
            key.push_str(self.output.quality.to_possible_value().unwrap().get_name());
        }
        Uuid::new_v5(&namespace, key.as_bytes())
            .hyphenated()
            .to_string()
            .to_uppercase()
    }
}
fn gcd(mut a: i32, mut b: i32) -> i32 {
    while b != 0 {
        (a, b) = (b, a % b);
    }
    a
}
