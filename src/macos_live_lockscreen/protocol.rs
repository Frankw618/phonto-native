//! Versioned NDJSON for the bundled GUI. Output failure is never a transaction
//! failure: a closed GUI pipe must not abort an ongoing commit or rollback.
use super::edit::NormalizedEdit;
use anyhow::Error;
#[cfg(test)]
use anyhow::{Context, Result, ensure};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::{
    cell::{Cell, RefCell},
    collections::BTreeMap,
    fmt,
    io::{self, Write},
};

pub const WIRE_VERSION: u32 = 1;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ErrorCode {
    InvalidInput,
    InvalidName,
    EncodingFailed,
    ValidationFailed,
    InUse,
    SelectionUnknown,
    Busy,
    CatalogChanged,
    UnsafeEntry,
    RecoveryRequired,
    MaintenanceRequired,
    NotFound,
    IoError,
    InternalError,
    BackendUnavailable,
}
impl ErrorCode {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::InvalidInput => "invalid_input",
            Self::InvalidName => "invalid_name",
            Self::EncodingFailed => "encoding_failed",
            Self::ValidationFailed => "validation_failed",
            Self::InUse => "in_use",
            Self::SelectionUnknown => "selection_unknown",
            Self::Busy => "busy",
            Self::CatalogChanged => "catalog_changed",
            Self::UnsafeEntry => "unsafe_entry",
            Self::RecoveryRequired => "recovery_required",
            Self::MaintenanceRequired => "maintenance_required",
            Self::NotFound => "not_found",
            Self::IoError => "io_error",
            Self::InternalError => "internal_error",
            Self::BackendUnavailable => "backend_unavailable",
        }
    }
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum BackendState {
    Ready,
    RecoveryRequired,
    MaintenanceRequired,
    Unavailable,
}
#[derive(Debug, Clone, Copy, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ResourceState {
    Ready,
    Missing,
    Unsafe,
}
#[derive(Debug, Clone, Copy, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SelectionState {
    Selected,
    NotSelected,
    Unknown,
}
#[derive(Debug, Clone, Copy, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ProgressStage {
    Preparing,
    Analyzing,
    Transcoding,
    Verifying,
    Thumbnail,
    Committing,
    Refreshing,
}
#[derive(Debug, Clone, Copy, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum InstallStatus {
    Imported,
    Updated,
    Skipped,
    Planned,
}
#[derive(Debug, Clone, Copy, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum RemoveStatus {
    Removed,
    Planned,
}
#[derive(Debug, Clone, Copy, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum RenameStatus {
    Renamed,
    Unchanged,
    Planned,
}
#[derive(Debug, Clone, Copy, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ReorderStatus {
    Reordered,
    Unchanged,
    Planned,
}
#[derive(Debug, Clone, Copy, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum RestoreStatus {
    Restored,
    Planned,
}
#[derive(Debug, Clone, Copy, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum VerifyStatus {
    Verified,
}
#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum AdoptStatus {
    Planned,
    Adopted,
}
/// Logical sizes recorded by or observed for an ownership receipt; null means
/// the file was absent. Inode and timestamp identities never leave the core.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct OwnershipEvidence {
    pub video_bytes: Option<u64>,
    pub thumbnail_bytes: Option<u64>,
}
#[derive(Debug, Clone, Copy, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum CheckStatus {
    Compatible,
}
/// One distinct interval between consecutive frames and how often it occurs.
#[derive(Debug, Clone, Copy, Serialize, Deserialize)]
pub struct FrameDuration {
    pub seconds: f64,
    pub count: usize,
}

/// Logical lengths of owned managed files. Successful deletion cleans its
/// transaction backup; historical backups and physical allocation are separate.
#[derive(Debug, Serialize, Deserialize)]
pub struct ManagedStorage {
    pub video_bytes: u64,
    pub thumbnail_bytes: u64,
    pub reclaimable_bytes: u64,
}

/// Cleanup is separate from the committed operation's outcome. A retryable
/// cleanup failure must never turn a successful import or deletion into failure.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct CleanupOutcome {
    pub pending: bool,
    pub detail: Option<String>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct MaintenanceItem {
    pub id: String,
    pub kind: String,
    pub bytes: u64,
    pub disposition: String,
    pub reason: Option<String>,
}

/// A read-only preview and its guarded execution share this report. Tokens
/// bind confirmation to inspected state, not to an arbitrary filesystem path.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct MaintenanceReport {
    pub plan_token: String,
    pub managed_count: usize,
    pub managed_bytes: u64,
    pub backup_bytes: u64,
    pub legacy_bytes: u64,
    /// Managed media that the catalog no longer lists but Phonto can still
    /// prove it produced; absent from older helpers.
    #[serde(default)]
    pub orphan_bytes: u64,
    pub reclaimable_bytes: u64,
    pub retained_bytes: u64,
    pub items: Vec<MaintenanceItem>,
    pub blockers: Vec<String>,
    pub cleanup_pending: bool,
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum MaintenanceStatus {
    Planned,
    Cleaned,
    Uninstalled,
    Finalized,
    Restored,
    Partial,
}

#[derive(Debug, Serialize, Deserialize)]
pub struct WallpaperSummary {
    pub id: String,
    pub name: String,
    #[serde(default)]
    pub preferred_order: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub processing: Option<super::processing::ProcessingMetadata>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub storage: Option<ManagedStorage>,
    pub thumbnail_path: Option<String>,
    pub video_path: Option<String>,
    pub resource_state: ResourceState,
    pub selection: SelectionState,
    /// Every store slot that still references the entry; empty when unselected.
    pub selection_contexts: Vec<super::selection::Context>,
    pub can_delete: bool,
    pub delete_block_reason: Option<ErrorCode>,
    pub can_rename: bool,
    pub rename_block_reason: Option<ErrorCode>,
    /// The managed files no longer match their ownership receipt; deletion and
    /// replacement stay refused until ownership is explicitly confirmed.
    #[serde(default)]
    pub ownership_changed: bool,
}

/// Typed records owned by Phonto. Apple's catalog intentionally remains Value
/// so unknown system fields survive edits unchanged as values.
#[derive(Debug, Serialize, Deserialize)]
#[serde(tag = "command", rename_all = "snake_case")]
pub enum CommandResult {
    List {
        items: Vec<WallpaperSummary>,
        backend_state: BackendState,
        backup_id: Option<String>,
    },
    Probe {
        input_path: std::path::PathBuf,
        duration_seconds: f64,
        nominal_fps: f64,
        width: i32,
        height: i32,
        display_width: i32,
        display_height: i32,
        track_start_seconds: f64,
        normalized_edit: NormalizedEdit,
        output_duration_seconds: f64,
        output_fps: f64,
        source_id: String,
        variant_id: String,
        exists: bool,
    },
    Install {
        status: InstallStatus,
        asset_id: String,
        backup_id: Option<String>,
        /// Present when the import tidied frames; null otherwise.
        tidy: Option<super::frames::TidyOutcome>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        cleanup: Option<CleanupOutcome>,
    },
    Remove {
        status: RemoveStatus,
        asset_id: String,
        backup_id: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        cleanup: Option<CleanupOutcome>,
    },
    Rename {
        status: RenameStatus,
        asset_id: String,
        backup_id: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        cleanup: Option<CleanupOutcome>,
    },
    Reorder {
        status: ReorderStatus,
        backup_id: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        cleanup: Option<CleanupOutcome>,
    },
    Restore {
        status: RestoreStatus,
        backup_id: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        restored_id: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        cleanup: Option<CleanupOutcome>,
    },
    Cleanup {
        status: MaintenanceStatus,
        report: MaintenanceReport,
    },
    Uninstall {
        status: MaintenanceStatus,
        report: MaintenanceReport,
    },
    FinalizeUninstall {
        status: MaintenanceStatus,
        report: MaintenanceReport,
    },
    Verify {
        status: VerifyStatus,
        asset_id: String,
        backup_id: Option<String>,
    },
    /// Explicit re-authorization of the current managed file identities.
    Adopt {
        status: AdoptStatus,
        asset_id: String,
        /// Confirmation token of a preview; null once adoption is applied.
        plan_token: Option<String>,
        /// The receipt on record before adoption; null when none existed.
        recorded: Option<OwnershipEvidence>,
        current: OwnershipEvidence,
        /// Whether the current identities differ from the recorded receipt.
        changed: bool,
    },
    /// Read-only cadence and duplicate-frame report for any readable video.
    Diagnose {
        input_path: std::path::PathBuf,
        duration_seconds: f64,
        nominal_fps: f64,
        width: i32,
        height: i32,
        display_width: i32,
        display_height: i32,
        frames: usize,
        frame_durations: Vec<FrameDuration>,
        irregular_timing: bool,
        duplicate_frames: usize,
        duplicate_ratio: f64,
        effective_fps: f64,
        typical_distance: f64,
        distance_percentiles: [f64; 5],
        recommend_tidy: bool,
        temporal_layers: Option<super::media::LayerReport>,
    },
    LoopAnalysis {
        input_path: std::path::PathBuf,
        duration_seconds: f64,
        nominal_fps: f64,
        frames: usize,
        candidates: Vec<super::analysis::LoopCandidate>,
        reason: Option<super::analysis::LoopEmptyReason>,
        /// Seam quality of the selection looping onto itself; optional on the wire.
        selection_seam: Option<f64>,
    },
    /// A full trial import into scratch space that touched no library files.
    Check {
        status: CheckStatus,
        input_path: std::path::PathBuf,
        normalized_edit: NormalizedEdit,
        output_duration_seconds: f64,
        output_fps: f64,
        frames: usize,
        temporal_layers: super::media::LayerReport,
        tidy: Option<super::frames::TidyOutcome>,
    },
}

#[cfg(test)]
#[derive(Debug, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
enum WireEvent {
    Progress {
        version: u32,
        stage: ProgressStage,
        fraction: Option<f64>,
    },
    Result {
        version: u32,
        #[serde(flatten)]
        result: CommandResult,
    },
    Error {
        version: u32,
        code: ErrorCode,
        message: String,
        #[serde(default)]
        detail: Option<String>,
        #[serde(default)]
        detail_key: Option<String>,
        #[serde(default)]
        detail_arguments: Option<BTreeMap<String, String>>,
        backup_id: Option<String>,
    },
}

/// Cross-language fixtures and callers validate required v1 fields, including
/// nullable fields. Unknown extra fields remain forward-compatible.
#[cfg(test)]
pub(super) fn validate_wire_value(value: &Value) -> Result<()> {
    ensure!(
        value["version"].as_u64() == Some(u64::from(WIRE_VERSION)),
        "unsupported wire version"
    );
    let object = value
        .as_object()
        .ok_or_else(|| anyhow::anyhow!("wire record is not an object"))?;
    let required: &[&str] = match value["type"].as_str() {
        Some("progress") => &["stage", "fraction"],
        Some("error") => &["code", "message", "backup_id"],
        Some("result") => match value["command"].as_str() {
            Some("list") => &["items", "backend_state", "backup_id"],
            Some("probe") => &[
                "input_path",
                "duration_seconds",
                "nominal_fps",
                "width",
                "height",
                "display_width",
                "display_height",
                "track_start_seconds",
                "normalized_edit",
                "output_duration_seconds",
                "output_fps",
                "source_id",
                "variant_id",
                "exists",
            ],
            Some("install" | "remove" | "rename" | "verify") => {
                &["status", "asset_id", "backup_id"]
            }
            Some("restore" | "reorder") => &["status", "backup_id"],
            Some("adopt") => &[
                "status",
                "asset_id",
                "plan_token",
                "recorded",
                "current",
                "changed",
            ],
            Some("cleanup" | "uninstall" | "finalize_uninstall") => &["status", "report"],
            Some("diagnose") => &[
                "input_path",
                "duration_seconds",
                "nominal_fps",
                "width",
                "height",
                "display_width",
                "display_height",
                "frames",
                "frame_durations",
                "irregular_timing",
                "duplicate_frames",
                "duplicate_ratio",
                "effective_fps",
                "typical_distance",
                "distance_percentiles",
                "recommend_tidy",
                "temporal_layers",
            ],
            Some("loop_analysis") => &[
                "input_path",
                "duration_seconds",
                "nominal_fps",
                "frames",
                "candidates",
                "reason",
            ],
            Some("check") => &[
                "status",
                "input_path",
                "normalized_edit",
                "output_duration_seconds",
                "output_fps",
                "frames",
                "temporal_layers",
            ],
            _ => anyhow::bail!("unknown result command"),
        },
        _ => anyhow::bail!("unknown wire record type"),
    };
    ensure!(
        required.iter().all(|key| object.contains_key(*key)),
        "missing required wire field"
    );
    // `detail` remains an English fallback for legacy readers. New readers can
    // render the optional stable key with named string substitutions.
    if let Some(detail) = object.get("detail") {
        ensure!(
            value["type"] == "error" && detail.as_str().is_some_and(|s| !s.trim().is_empty()),
            "error detail must be a nonempty string"
        );
    }
    if let Some(key) = object.get("detail_key") {
        ensure!(
            value["type"] == "error"
                && value["detail"]
                    .as_str()
                    .is_some_and(|s| !s.trim().is_empty())
                && key.as_str().is_some_and(|s| !s.trim().is_empty()),
            "error detail key requires a nonempty key and fallback"
        );
    }
    if let Some(arguments) = object.get("detail_arguments") {
        ensure!(
            object.contains_key("detail_key")
                && arguments.as_object().is_some_and(|arguments| arguments
                    .iter()
                    .all(|(name, value)| !name.trim().is_empty() && value.is_string())),
            "error detail arguments require a key and named string values"
        );
    }
    if let Some(cleanup) = object.get("cleanup") {
        ensure!(
            matches!(
                value["command"].as_str(),
                Some("install" | "remove" | "rename" | "reorder" | "restore")
            ),
            "cleanup outcome is only valid on transaction results"
        );
        ensure!(
            cleanup["pending"].is_boolean()
                && (cleanup["detail"].is_null()
                    || cleanup["detail"].as_str().is_some_and(|s| !s.is_empty())),
            "invalid cleanup outcome"
        );
    }
    if matches!(
        value["command"].as_str(),
        Some("cleanup" | "uninstall" | "finalize_uninstall")
    ) {
        let report = value["report"]
            .as_object()
            .context("missing maintenance report")?;
        ensure!(
            [
                "plan_token",
                "managed_count",
                "managed_bytes",
                "backup_bytes",
                "legacy_bytes",
                "reclaimable_bytes",
                "retained_bytes",
                "items",
                "blockers",
                "cleanup_pending"
            ]
            .iter()
            .all(|key| report.contains_key(*key)),
            "incomplete maintenance report"
        );
        ensure!(
            report["plan_token"].as_str().is_some_and(|s| !s.is_empty()),
            "missing maintenance confirmation token"
        );
        ensure!(
            [
                "managed_count",
                "managed_bytes",
                "backup_bytes",
                "legacy_bytes",
                "reclaimable_bytes",
                "retained_bytes"
            ]
            .iter()
            .all(|key| report[*key].as_u64().is_some()),
            "invalid maintenance sizes"
        );
        ensure!(
            report["cleanup_pending"].is_boolean(),
            "invalid maintenance cleanup state"
        );
        ensure!(
            report["blockers"].as_array().is_some_and(|items| items
                .iter()
                .all(|v| v.as_str().is_some_and(|s| !s.is_empty()))),
            "invalid maintenance blockers"
        );
        let items = report["items"]
            .as_array()
            .context("invalid maintenance items")?;
        for item in items {
            ensure!(
                ["id", "kind", "disposition"]
                    .iter()
                    .all(|key| item[*key].as_str().is_some_and(|s| !s.is_empty()))
                    && item["bytes"].as_u64().is_some()
                    && (item["reason"].is_null()
                        || item["reason"].as_str().is_some_and(|s| !s.is_empty())),
                "invalid maintenance item"
            );
        }
        let valid_status = match value["command"].as_str() {
            Some("cleanup") => matches!(
                value["status"].as_str(),
                Some("planned" | "cleaned" | "partial")
            ),
            Some("uninstall") => matches!(
                value["status"].as_str(),
                Some("planned" | "uninstalled" | "restored" | "partial")
            ),
            _ => matches!(
                value["status"].as_str(),
                Some("planned" | "finalized" | "partial")
            ),
        };
        ensure!(valid_status, "invalid maintenance status for command");
    }
    if value["command"] == "adopt" {
        let planned = value["status"] == "planned";
        ensure!(
            planned || value["status"] == "adopted",
            "invalid adoption status"
        );
        ensure!(
            value["plan_token"].as_str().is_some_and(|s| !s.is_empty()) == planned,
            "adoption preview must carry its token and adoption must not"
        );
        let evidence = |value: &Value| {
            value.is_null()
                || value.as_object().is_some_and(|object| {
                    ["video_bytes", "thumbnail_bytes"].iter().all(|key| {
                        object
                            .get(*key)
                            .is_some_and(|v| v.is_null() || v.as_u64().is_some())
                    })
                })
        };
        ensure!(
            evidence(&value["recorded"])
                && !value["current"].is_null()
                && evidence(&value["current"]),
            "invalid ownership evidence"
        );
        ensure!(
            value["changed"].is_boolean(),
            "invalid adoption change flag"
        );
    }
    if value["command"] == "list" {
        for item in value["items"]
            .as_array()
            .ok_or_else(|| anyhow::anyhow!("items must be an array"))?
        {
            ensure!(
                item.get("ownership_changed")
                    .is_none_or(|value| value.is_boolean()),
                "invalid ownership state"
            );
            let item = item
                .as_object()
                .ok_or_else(|| anyhow::anyhow!("item must be an object"))?;
            ensure!(
                [
                    "id",
                    "name",
                    "thumbnail_path",
                    "video_path",
                    "resource_state",
                    "selection",
                    "selection_contexts",
                    "can_delete",
                    "delete_block_reason",
                    "can_rename",
                    "rename_block_reason"
                ]
                .iter()
                .all(|key| item.contains_key(*key)),
                "missing required wallpaper field"
            );
        }
    }
    if value["command"] == "probe" {
        let edit = value["normalized_edit"]
            .as_object()
            .ok_or_else(|| anyhow::anyhow!("normalized edit must be an object"))?;
        ensure!(
            [
                "start_us",
                "end_us",
                "speed_num",
                "speed_den",
                "tidy",
                "interpolate_fps",
            ]
            .iter()
            .all(|key| edit.contains_key(*key)),
            "missing required normalized edit field"
        );
    }
    if value["command"] == "loop_analysis" {
        let duration = value["duration_seconds"]
            .as_f64()
            .context("invalid loop duration")?;
        let fps = value["nominal_fps"]
            .as_f64()
            .context("invalid loop frame rate")?;
        let count = value["frames"]
            .as_u64()
            .context("invalid loop frame count")?;
        let candidates = value["candidates"]
            .as_array()
            .context("missing loop candidates")?;
        ensure!(
            duration.is_finite()
                && duration > 0.0
                && fps.is_finite()
                && fps > 0.0
                && candidates.len() <= 3,
            "invalid loop analysis metrics"
        );
        ensure!(
            if candidates.is_empty() {
                matches!(value["reason"].as_str(), Some("static" | "no_match"))
            } else {
                value["reason"].is_null()
            },
            "invalid loop empty reason"
        );
        let seam = &value["selection_seam"];
        ensure!(
            seam.is_null()
                || seam
                    .as_f64()
                    .is_some_and(|score| score.is_finite() && (0.0..=1.0).contains(&score)),
            "invalid selection seam score"
        );
        for candidate in candidates {
            let start = candidate["start_seconds"]
                .as_f64()
                .context("invalid loop start")?;
            let end = candidate["end_seconds"]
                .as_f64()
                .context("invalid loop end")?;
            let score = candidate["score"].as_f64().context("invalid loop score")?;
            let frames = candidate["frames"]
                .as_u64()
                .context("invalid candidate frames")?;
            ensure!(
                start.is_finite()
                    && end.is_finite()
                    && 0.0 <= start
                    && start < end
                    && end <= duration
                    && score.is_finite()
                    && (0.0..=1.0).contains(&score)
                    && frames >= 2
                    && frames <= count,
                "invalid loop candidate"
            );
        }
    }
    let event: WireEvent = serde_json::from_value(value.clone())?;
    match event {
        WireEvent::Result {
            result: CommandResult::List { items, .. },
            ..
        } => {
            ensure!(
                items.iter().all(|item| item
                    .processing
                    .as_ref()
                    .is_none_or(|value| value.is_valid())),
                "invalid processing metadata"
            );
            ensure!(
                items
                    .iter()
                    .all(|item| item.storage.as_ref().is_none_or(|value| {
                        !matches!(item.resource_state, ResourceState::Unsafe)
                            && item
                                .video_path
                                .as_ref()
                                .is_some_and(|path| !path.is_empty())
                            && item
                                .thumbnail_path
                                .as_ref()
                                .is_some_and(|path| !path.is_empty())
                            && value
                                .video_bytes
                                .checked_add(value.thumbnail_bytes)
                                .is_some_and(|total| value.reclaimable_bytes <= total)
                    })),
                "invalid managed storage metadata"
            );
        }
        WireEvent::Progress {
            fraction: Some(fraction),
            ..
        } => ensure!(
            fraction.is_finite() && (0.0..=1.0).contains(&fraction),
            "invalid progress fraction"
        ),
        WireEvent::Result {
            result:
                CommandResult::Probe {
                    duration_seconds,
                    nominal_fps,
                    width,
                    height,
                    display_width,
                    display_height,
                    track_start_seconds,
                    normalized_edit,
                    output_duration_seconds,
                    output_fps,
                    ..
                },
            ..
        } => {
            ensure!(
                [
                    duration_seconds,
                    nominal_fps,
                    output_duration_seconds,
                    output_fps
                ]
                .iter()
                .all(|v| v.is_finite() && *v > 0.0),
                "invalid probe metrics"
            );
            ensure!(
                track_start_seconds.is_finite()
                    && width > 0
                    && height > 0
                    && display_width > 0
                    && display_height > 0,
                "invalid probe geometry"
            );
            ensure!(
                normalized_edit.start_us >= 0
                    && normalized_edit
                        .end_us
                        .is_none_or(|v| v > normalized_edit.start_us)
                    && normalized_edit.speed_den > 0
                    && (0.25..=2.0).contains(&normalized_edit.speed()),
                "invalid normalized edit"
            );
        }
        _ => {}
    }
    Ok(())
}

/// A user-facing explanation with an English fallback. Keys and arguments are
/// presentation metadata only; error handling always branches on ErrorCode.
#[derive(Debug)]
pub(crate) struct UserDetail {
    fallback: String,
    key: Option<String>,
    arguments: BTreeMap<String, String>,
}
impl UserDetail {
    pub(crate) fn new(key: impl Into<String>, fallback: impl Into<String>) -> Self {
        Self {
            fallback: fallback.into(),
            key: Some(key.into()),
            arguments: BTreeMap::new(),
        }
    }
    pub(crate) fn argument(mut self, name: impl Into<String>, value: impl ToString) -> Self {
        self.arguments.insert(name.into(), value.to_string());
        self
    }
}
impl From<&str> for UserDetail {
    fn from(fallback: &str) -> Self {
        Self {
            fallback: fallback.to_owned(),
            key: None,
            arguments: BTreeMap::new(),
        }
    }
}

/// `message` is the English technical chain for diagnosis; `detail` carries
/// optional presentation metadata for the GUI.
#[derive(Debug)]
struct Failure {
    code: ErrorCode,
    message: String,
    detail: Option<UserDetail>,
}
impl fmt::Display for Failure {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        self.message.fmt(f)
    }
}
impl std::error::Error for Failure {}
pub(crate) fn failure(code: ErrorCode, message: impl Into<String>) -> Error {
    Failure {
        code,
        message: message.into(),
        detail: None,
    }
    .into()
}
pub(crate) fn failure_detailed(
    code: ErrorCode,
    message: impl Into<String>,
    detail: impl Into<UserDetail>,
) -> Error {
    Failure {
        code,
        message: message.into(),
        detail: Some(detail.into()),
    }
    .into()
}
pub(super) fn tag(error: Error, code: ErrorCode) -> Error {
    if error.downcast_ref::<Failure>().is_some() {
        error
    } else {
        error.context(Failure {
            code,
            message: code.as_str().to_owned(),
            detail: None,
        })
    }
}
pub(super) fn code(error: &Error) -> &'static str {
    if let Some(f) = error.downcast_ref::<Failure>() {
        f.code.as_str()
    } else if error.chain().any(|e| e.is::<io::Error>()) {
        "io_error"
    } else {
        "internal_error"
    }
}
pub(super) fn detail(error: &Error) -> Option<String> {
    Some(
        error
            .downcast_ref::<Failure>()?
            .detail
            .as_ref()?
            .fallback
            .clone(),
    )
}

pub struct Reporter {
    output: RefCell<Box<dyn Write>>,
    json: bool,
    closed: Cell<bool>,
    terminal: Cell<bool>,
}
impl Reporter {
    pub fn new(json: bool) -> Self {
        Self {
            output: RefCell::new(Box::new(io::stdout())),
            json,
            closed: Cell::new(false),
            terminal: Cell::new(false),
        }
    }
    fn write(&self, bytes: &[u8]) {
        if self.closed.get() {
            return;
        }
        let mut output = self.output.borrow_mut();
        if output
            .write_all(bytes)
            .and_then(|()| output.flush())
            .is_err()
        {
            self.closed.set(true);
        }
    }
    #[cfg(test)]
    pub(super) fn with_writer(json: bool, output: Box<dyn Write>) -> Self {
        Self {
            output: RefCell::new(output),
            json,
            closed: Cell::new(false),
            terminal: Cell::new(false),
        }
    }
    pub fn text(&self, text: &str) {
        if !self.json {
            let mut line = text.as_bytes().to_vec();
            line.push(b'\n');
            self.write(&line);
        }
    }
    fn emit(&self, mut value: Value, terminal: bool) {
        if self.terminal.get() {
            return;
        }
        if terminal {
            self.terminal.set(true);
        }
        if !self.json {
            return;
        }
        value["version"] = json!(WIRE_VERSION);
        if let Ok(mut bytes) = serde_json::to_vec(&value) {
            bytes.push(b'\n');
            self.write(&bytes);
        }
    }
    pub fn progress(&self, stage: ProgressStage, fraction: Option<f64>) {
        let fraction = fraction
            .filter(|n| n.is_finite())
            .map(|n| n.clamp(0.0, 1.0));
        self.emit(
            json!({"type":"progress","stage":stage,"fraction":fraction}),
            false,
        );
    }
    pub fn result(&self, value: CommandResult) {
        let Ok(mut value) = serde_json::to_value(value) else {
            return;
        };
        value["type"] = json!("result");
        self.emit(value, true);
    }
    pub fn error(&self, error: &Error, backup_id: Option<String>) {
        let mut value = json!({
            "type": "error",
            "code": code(error),
            "message": format!("{error:#}"),
            "backup_id": backup_id,
        });
        if let Some(detail) = detail(error) {
            value["detail"] = json!(detail);
        }
        if let Some(detail) = error
            .downcast_ref::<Failure>()
            .and_then(|failure| failure.detail.as_ref())
            && let Some(key) = &detail.key
        {
            value["detail_key"] = json!(key);
            value["detail_arguments"] = json!(detail.arguments);
        }
        self.emit(value, true);
    }
}
