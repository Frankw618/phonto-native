//! Versioned NDJSON for the bundled GUI. Output failure is never a transaction
//! failure: a closed GUI pipe must not abort an ongoing commit or rollback.

#[cfg(test)]
mod validation;
#[cfg(test)]
pub(super) use validation::*;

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

#[derive(Debug, Default, Serialize, Deserialize)]
pub struct Capabilities {
    #[serde(default)]
    pub activation_v1: bool,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub resource_maintenance_v1: bool,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub catalog_upgrade_v1: bool,
}
impl Capabilities {
    fn is_empty(&self) -> bool {
        !self.activation_v1 && !self.resource_maintenance_v1 && !self.catalog_upgrade_v1
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ActivationStatus {
    Planned,
    Unchanged,
    Activated,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum HdrFormat {
    Pq,
    Hlg,
    Static,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ErrorCode {
    Cancelled,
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
    CatalogIncompatible,
}
impl ErrorCode {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Cancelled => "cancelled",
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
            Self::CatalogIncompatible => "catalog_incompatible",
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
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub protection_state: Option<String>,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub can_repair: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub durable_bytes: Option<u64>,
}

/// Typed records owned by Phonto. Apple's catalog intentionally remains Value
/// so unknown system fields survive edits unchanged as values.
#[derive(Debug, Serialize, Deserialize)]
#[serde(tag = "command", rename_all = "snake_case")]
pub enum CommandResult {
    CatalogUpgrade {
        status: super::catalog_compatibility::UpgradeStatus,
        report: super::catalog_compatibility::UpgradeReport,
        backup_id: Option<String>,
        reload_warning: Option<String>,
    },
    Resources {
        status: super::durable::MaintenanceStatus,
        report: super::durable::Report,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        reload_warning: Option<String>,
    },
    List {
        items: Vec<WallpaperSummary>,
        backend_state: BackendState,
        backup_id: Option<String>,
        #[serde(default, skip_serializing_if = "Capabilities::is_empty")]
        capabilities: Capabilities,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        catalog_compatibility: Option<super::catalog_compatibility::Compatibility>,
    },
    Activate {
        status: ActivationStatus,
        asset_id: String,
        scope: String,
        slots: Vec<String>,
        changed_nodes: u64,
        backup_id: Option<String>,
        reload_warning: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        cleanup: Option<CleanupOutcome>,
    },
    Probe {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        hdr_format: Option<HdrFormat>,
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
        #[serde(default, skip_serializing_if = "Option::is_none")]
        source_token: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        super_resolution: Option<super::upscale::Capabilities>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        output: Option<super::output::OutputPlan>,
    },
    Install {
        status: InstallStatus,
        asset_id: String,
        backup_id: Option<String>,
        /// Present when the import tidied frames; null otherwise.
        tidy: Option<super::frames::TidyOutcome>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        cleanup: Option<CleanupOutcome>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        reload_warning: Option<String>,
    },
    Remove {
        status: RemoveStatus,
        asset_id: String,
        backup_id: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        cleanup: Option<CleanupOutcome>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        reload_warning: Option<String>,
    },
    Rename {
        status: RenameStatus,
        asset_id: String,
        backup_id: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        cleanup: Option<CleanupOutcome>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        reload_warning: Option<String>,
    },
    Reorder {
        status: ReorderStatus,
        backup_id: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        cleanup: Option<CleanupOutcome>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        reload_warning: Option<String>,
    },
    Restore {
        status: RestoreStatus,
        backup_id: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        restored_id: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        cleanup: Option<CleanupOutcome>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        reload_warning: Option<String>,
    },
    Cleanup {
        status: MaintenanceStatus,
        report: MaintenanceReport,
    },
    Uninstall {
        status: MaintenanceStatus,
        report: MaintenanceReport,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        reload_warning: Option<String>,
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
        #[serde(default, skip_serializing_if = "Option::is_none")]
        preview_id: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        preview_times: Option<Vec<f64>>,
        status: CheckStatus,
        input_path: std::path::PathBuf,
        normalized_edit: NormalizedEdit,
        output_duration_seconds: f64,
        output_fps: f64,
        frames: usize,
        temporal_layers: super::media::LayerReport,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        output: Option<super::output::OutputPlan>,
        tidy: Option<super::frames::TidyOutcome>,
    },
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
