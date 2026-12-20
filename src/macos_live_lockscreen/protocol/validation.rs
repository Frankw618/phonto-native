//! Test-only wire contract checks, including v1 forward compatibility.
use super::*;
use crate::macos_live_lockscreen::catalog_compatibility;
use crate::macos_live_lockscreen::durable;
use crate::macos_live_lockscreen::install;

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
pub(in crate::macos_live_lockscreen) fn validate_wire_value(value: &Value) -> Result<()> {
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
            Some("resources") => &["status", "report"],
            Some("catalog_upgrade") => &["status", "report", "backup_id", "reload_warning"],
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
            Some("activate") => &[
                "status",
                "asset_id",
                "scope",
                "slots",
                "changed_nodes",
                "backup_id",
                "reload_warning",
            ],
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
    if let Some(warning) = object.get("reload_warning").filter(|v| !v.is_null()) {
        ensure!(
            warning.as_str().is_some_and(|s| !s.trim().is_empty())
                && !matches!(
                    value["status"].as_str(),
                    Some("unchanged" | "planned" | "skipped")
                ),
            "invalid postcommit reload warning"
        );
    }
    if let Some(compatibility) = object.get("catalog_compatibility").filter(|v| !v.is_null()) {
        let compatibility = compatibility
            .as_object()
            .context("invalid catalog compatibility")?;
        ensure!(
            [
                "state",
                "local_version",
                "system_version",
                "can_upgrade",
                "detail"
            ]
            .iter()
            .all(|key| compatibility.contains_key(*key)),
            "missing catalog compatibility field"
        );
    }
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
                Some("install" | "remove" | "rename" | "reorder" | "restore" | "activate")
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
            result:
                CommandResult::CatalogUpgrade {
                    status,
                    report,
                    backup_id,
                    reload_warning,
                },
            ..
        } => {
            use catalog_compatibility::UpgradeStatus as Status;
            let supported_upgrade = catalog_compatibility::UpgradeTransition::for_versions(
                report.from_version,
                report.to_version,
            )
            .is_some();
            ensure!(!report.plan_token.is_empty(), "empty catalog upgrade token");
            ensure!(
                match status {
                    Status::Planned =>
                        report.changes_required
                            && supported_upgrade
                            && backup_id.is_none()
                            && reload_warning.is_none(),
                    Status::Upgraded =>
                        report.changes_required
                            && supported_upgrade
                            && backup_id.as_ref().is_some_and(|s| !s.is_empty()),
                    Status::Unchanged =>
                        !report.changes_required
                            && report.from_version == report.to_version
                            && catalog_compatibility::compatible_versions(
                                report.from_version,
                                report.to_version,
                            )
                            && backup_id.is_none()
                            && reload_warning.is_none(),
                },
                "invalid catalog upgrade outcome"
            );
            ensure!(
                reload_warning.as_ref().is_none_or(|s| !s.is_empty()),
                "empty catalog reload warning"
            );
        }
        WireEvent::Result {
            result:
                CommandResult::Resources {
                    status,
                    report,
                    reload_warning,
                },
            ..
        } => {
            use durable::MaintenanceStatus as Status;
            ensure!(
                !report.plan_token.is_empty(),
                "resource plan token is missing"
            );
            ensure!(
                report.protect_count
                    == report
                        .items
                        .iter()
                        .filter(|i| i.action == "protect")
                        .count()
                    && report.repair_count
                        == report.items.iter().filter(|i| i.action == "repair").count()
                    && report.unavailable_count
                        == report
                            .items
                            .iter()
                            .filter(|i| i.action == "unavailable")
                            .count()
                    && report.blocked_count
                        == report
                            .items
                            .iter()
                            .filter(|i| i.action == "blocked")
                            .count(),
                "resource counts do not match reviewed items"
            );
            let mut ids = std::collections::BTreeSet::new();
            for item in &report.items {
                install::canonical_id(&item.id)?;
                ensure!(
                    ids.insert(&item.id)
                        && !item.name.is_empty()
                        && matches!(
                            item.action.as_str(),
                            "protect" | "repair" | "none" | "unavailable" | "blocked"
                        ),
                    "invalid resource item"
                );
            }
            let count = report
                .protect_count
                .checked_add(report.repair_count)
                .context("resource count overflow")?;
            let valid = match status {
                Status::Planned => {
                    report.completed_count == 0
                        && report.failure.is_none()
                        && reload_warning.is_none()
                }
                Status::Unchanged => {
                    count == 0
                        && report.completed_count == 0
                        && report.failure.is_none()
                        && reload_warning.is_none()
                }
                Status::Completed => {
                    count > 0
                        && report.completed_count == count
                        && report.failure.is_none()
                        && report.blocked_count == 0
                }
                Status::Partial => {
                    report.completed_count > 0
                        && report.completed_count <= count
                        && report.failure.as_ref().is_some_and(|s| !s.is_empty())
                }
            };
            ensure!(
                valid && reload_warning.as_ref().is_none_or(|s| !s.is_empty()),
                "invalid resource maintenance outcome"
            );
        }
        WireEvent::Result {
            result:
                CommandResult::Activate {
                    status,
                    asset_id,
                    scope,
                    slots,
                    changed_nodes,
                    backup_id,
                    reload_warning,
                    cleanup,
                },
            ..
        } => {
            install::canonical_id(&asset_id)?;
            ensure!(
                scope == "all_displays_and_spaces" && slots == ["desktop", "screen_saver"],
                "unsupported activation scope"
            );
            ensure!(
                (status == ActivationStatus::Unchanged) == (changed_nodes == 0),
                "invalid activation change count"
            );
            ensure!(
                status == ActivationStatus::Activated
                    || (backup_id.is_none() && reload_warning.is_none() && cleanup.is_none()),
                "read-only activation contains mutation outcome"
            );
            ensure!(
                reload_warning.as_ref().is_none_or(|v| !v.is_empty()),
                "empty reload warning"
            );
        }
        WireEvent::Result {
            result:
                CommandResult::List {
                    items,
                    catalog_compatibility,
                    ..
                },
            ..
        } => {
            if let Some(compatibility) = catalog_compatibility {
                catalog_compatibility::validate_compatibility(&compatibility)?;
            }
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
            for item in &items {
                ensure!(
                    item.protection_state.as_ref().is_none_or(|s| matches!(
                        s.as_str(),
                        "protected" | "unprotected" | "unavailable" | "unsafe"
                    )),
                    "invalid protection state"
                );
                ensure!(
                    !item.can_repair
                        || (item.protection_state.as_deref() == Some("protected")
                            && matches!(item.resource_state, ResourceState::Missing)
                            && !item.ownership_changed),
                    "invalid repair availability"
                );
                if let Some(storage) = &item.storage {
                    ensure!(
                        storage
                            .reclaimable_bytes
                            .checked_add(item.durable_bytes.unwrap_or(0))
                            .is_some(),
                        "combined storage size overflow"
                    );
                }
            }
        }
        WireEvent::Result {
            result:
                CommandResult::Check {
                    preview_id,
                    preview_times,
                    output_duration_seconds,
                    frames,
                    output,
                    ..
                },
            ..
        } => match (preview_id, preview_times) {
            (None, None) => (),
            (Some(id), Some(times)) => {
                let ticket = uuid::Uuid::parse_str(&id)?;
                ensure!(
                    !ticket.is_nil()
                        && ticket.to_string() == id
                        && output.is_some()
                        && frames > 0
                        && frames <= 4096
                        && frames == times.len()
                        && output_duration_seconds > 0.
                        && output_duration_seconds <= 5.1
                        && times
                            .iter()
                            .all(|v| v.is_finite() && *v >= 0. && *v < output_duration_seconds)
                        && times.windows(2).all(|pair| pair[0] < pair[1]),
                    "invalid comparison sample"
                );
            }
            _ => anyhow::bail!("incomplete preview result"),
        },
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
                    super_resolution,
                    source_token,
                    output,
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
            if let Some(caps) = super_resolution {
                ensure!(
                    source_token.is_some_and(|t| uuid::Uuid::parse_str(&t).is_ok()),
                    "missing source identity"
                );
                ensure!(
                    caps.model_width > 0
                        && caps.model_width <= 1920
                        && caps.model_height > 0
                        && caps.model_height <= 1080,
                    "invalid model dimensions"
                );
                caps.require(width, height, normalized_edit.output.super_resolution)?;
                let plan = output.context("missing output geometry")?;
                let scale = normalized_edit.output.super_resolution.scale();
                ensure!(
                    f64::from(plan.width) == f64::from(width) * scale
                        && f64::from(plan.height) == f64::from(height) * scale
                        && plan.bitrate_bps > 0,
                    "invalid probe output"
                );
            }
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
