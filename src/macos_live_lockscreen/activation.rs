//! Scoped native selection planning. This module never writes the system store.
//! Only recognized Desktop/Idle containers are edited; unknown selection shapes
//! are rejected as a whole instead of silently applying a partial selection.
use super::{
    install::{self, Paths},
    ownership,
    protocol::{self, ErrorCode},
};
use anyhow::{Context, Result, bail, ensure};
use plist::{Dictionary, Value};
use serde::{Deserialize, Serialize};
use std::{
    io::Cursor,
    time::{Duration, SystemTime, UNIX_EPOCH},
};

const AERIAL: &str = "com.apple.wallpaper.choice.aerials";
const MAX_STORE_BYTES: usize = super::catalog::MAX_SELECTION_BYTES;

#[derive(Clone, Debug, Serialize, Deserialize)]
pub(super) struct Evidence {
    pub timestamp: u64,
    /// Exact catalog bytes, not a rewritten catalog. Activation never writes it.
    pub catalog: String,
    pub resources: ownership::Receipt,
}

pub(super) struct Plan {
    pub id: String,
    pub before: Vec<u8>,
    pub after: Vec<u8>,
    pub changed_nodes: u64,
    pub evidence: Evidence,
}

pub(super) fn plan(paths: &Paths, id: &str) -> Result<Plan> {
    super::catalog_compatibility::require_compatible(paths)?;
    paths
        .check()
        .map_err(|e| protocol::tag(e, ErrorCode::UnsafeEntry))?;
    install::canonical_id(id).map_err(|e| protocol::tag(e, ErrorCode::InvalidInput))?;
    let catalog = String::from_utf8(super::catalog::read(&paths.manifest)?)?;
    validate_catalog_target(paths, id, &catalog)?;
    ownership::verify_existing(paths, id).map_err(|e| protocol::tag(e, ErrorCode::UnsafeEntry))?;
    let resources = ownership::current(paths, id)?;
    require_available_resources(&resources)?;
    let before = super::catalog::selection_bytes(&paths.selection)?;
    let timestamp = SystemTime::now().duration_since(UNIX_EPOCH)?.as_secs();
    let (after, changed_nodes) = transform(&before, id, timestamp)
        .map_err(|e| protocol::tag(e, ErrorCode::SelectionUnknown))?;
    Ok(Plan {
        id: id.into(),
        before,
        after,
        changed_nodes,
        evidence: Evidence {
            timestamp,
            catalog,
            resources,
        },
    })
}

pub(super) fn validate_catalog_target(paths: &Paths, id: &str, bytes: &str) -> Result<()> {
    let catalog: serde_json::Value = super::catalog::parse(bytes.as_bytes())?;
    install::validate_catalog(&catalog)?;
    let asset = catalog["assets"]
        .as_array()
        .unwrap()
        .iter()
        .find(|a| a["id"].as_str() == Some(id))
        .ok_or_else(|| {
            protocol::failure(
                ErrorCode::NotFound,
                "The requested Phonto wallpaper is no longer installed.",
            )
        })?;
    install::ensure_exclusive_owned(asset, id, paths)
        .map_err(|e| protocol::tag(e, ErrorCode::UnsafeEntry))?;
    install::ensure_resources_unshared(&catalog, &[id.to_owned()], paths)
        .map_err(|e| protocol::tag(e, ErrorCode::UnsafeEntry))
}

pub(super) fn validate_evidence(
    paths: &Paths,
    id: &str,
    before: &[u8],
    after: &[u8],
    evidence: &Evidence,
) -> Result<()> {
    install::canonical_id(id)?;
    validate_catalog_target(paths, id, &evidence.catalog)?;
    ensure!(
        evidence.resources.files.iter().all(Option::is_some),
        "activation journal lacks managed resource identities"
    );
    let (expected, count) = transform(before, id, evidence.timestamp)?;
    ensure!(
        count > 0 && expected == after,
        "activation snapshots change unsupported selection fields"
    );
    Ok(())
}

pub(super) fn check_live_target(paths: &Paths, id: &str, evidence: &Evidence) -> Result<()> {
    super::catalog_compatibility::require_compatible(paths)?;
    check_recovery_target(paths, id, evidence)?;
    require_available_resources(&ownership::current(paths, id)?)
}

/// Restoring the previous selection must remain possible if Apple's cache
/// disappeared. Present replacements still fail the pinned identity check.
pub(super) fn check_recovery_target(paths: &Paths, id: &str, evidence: &Evidence) -> Result<()> {
    paths.check()?;
    ensure!(
        super::catalog::read(&paths.manifest)? == evidence.catalog.as_bytes(),
        "catalog changed during activation"
    );
    validate_catalog_target(paths, id, &evidence.catalog)?;
    ownership::verify_existing(paths, id)?;
    ownership::verify(&evidence.resources, &ownership::current(paths, id)?)
}

fn require_available_resources(resources: &ownership::Receipt) -> Result<()> {
    let sizes = resources.evidence();
    if sizes.video_bytes.is_none() || sizes.thumbnail_bytes.is_none() {
        return Err(protocol::failure(
            ErrorCode::NotFound,
            "The requested wallpaper is missing a managed video or thumbnail. Restore its resources before activation.",
        ));
    }
    if sizes.video_bytes == Some(0) || sizes.thumbnail_bytes == Some(0) {
        return Err(protocol::failure(
            ErrorCode::ValidationFailed,
            "The requested wallpaper has an empty managed video or thumbnail. Inspect its resources before activation.",
        ));
    }
    Ok(())
}

fn decode(bytes: &[u8]) -> Result<Value> {
    ensure!(
        !bytes.is_empty() && bytes.len() <= MAX_STORE_BYTES,
        "unsupported selection store size"
    );
    Value::from_reader(Cursor::new(bytes)).context("cannot decode selection store")
}

pub(super) fn transform(bytes: &[u8], id: &str, timestamp: u64) -> Result<(Vec<u8>, u64)> {
    let mut root = decode(bytes)?;
    let map = root
        .as_dictionary_mut()
        .context("selection root is not a dictionary")?;
    ensure!(
        map.contains_key("SystemDefault") || map.contains_key("AllSpacesAndDisplays"),
        "unknown selection root"
    );
    let date = plist::Date::from(
        UNIX_EPOCH
            .checked_add(Duration::from_secs(timestamp))
            .context("invalid activation timestamp")?,
    );
    let mut changed = 0;
    let mut complete_default = false;
    for (key, value) in map.iter_mut() {
        match key.as_str() {
            "SystemDefault" | "AllSpacesAndDisplays" => {
                let d = value
                    .as_dictionary()
                    .context("invalid default selection container")?;
                complete_default |= (d.contains_key("Desktop") && d.contains_key("Idle"))
                    || (d.get("Type").and_then(Value::as_string) == Some("linked")
                        && d.contains_key("Linked"));
                changed += edit_scope(value, id, date, 0)?;
            }
            "Displays" | "Spaces" => changed += edit_scopes(value, id, date, 0)?,
            _ => {
                ensure!(
                    !matches!(
                        key.as_str(),
                        "Desktop"
                            | "Idle"
                            | "Linked"
                            | "Type"
                            | "Choices"
                            | "Provider"
                            | "Configuration"
                    ),
                    "selection record occurs at an unsupported root location"
                );
                reject_hidden_selection_field(key, value, 0)?;
            }
        }
    }
    ensure!(
        complete_default,
        "both Desktop and Idle defaults must be configured before activation"
    );
    if changed == 0 {
        return Ok((bytes.to_vec(), 0));
    }
    let mut after = Vec::new();
    root.to_writer_binary(&mut after)?;
    Ok((after, changed))
}

fn edit_scopes(value: &mut Value, id: &str, date: plist::Date, depth: usize) -> Result<u64> {
    ensure!(depth < 32, "selection scope nesting is unsupported");
    let scopes = value
        .as_dictionary_mut()
        .context("selection scopes are not a dictionary")?;
    let mut changed = 0;
    for (_, scope) in scopes.iter_mut() {
        changed += edit_scope(scope, id, date, depth + 1)?;
    }
    Ok(changed)
}

fn edit_scope(value: &mut Value, id: &str, date: plist::Date, depth: usize) -> Result<u64> {
    ensure!(depth < 32, "selection scope nesting is unsupported");
    let scope = value
        .as_dictionary_mut()
        .context("selection scope is not a dictionary")?;
    if scope.contains_key("Linked") {
        ensure!(
            scope.get("Type").and_then(Value::as_string) == Some("linked")
                && !scope.contains_key("Desktop")
                && !scope.contains_key("Idle"),
            "unknown or mixed linked Desktop/Idle selection"
        );
    } else if let Some(kind) = scope.get("Type") {
        ensure!(
            kind.as_string() == Some("individual"),
            "unknown selection scope Type"
        );
    }
    let mut changed = 0;
    for (key, child) in scope.iter_mut() {
        match key.as_str() {
            "Desktop" | "Idle" => changed += edit_slot(child, id, date)?,
            "Displays" | "Spaces" => changed += edit_scopes(child, id, date, depth + 1)?,
            "Linked" => changed += edit_slot(child, id, date)?,
            _ => reject_hidden_selection_field(key, child, depth + 1)?,
        }
    }
    Ok(changed)
}

fn reject_hidden_selection(value: &Value, depth: usize) -> Result<()> {
    ensure!(depth < 32, "selection metadata nesting is unsupported");
    match value {
        Value::Dictionary(map) => {
            for (key, child) in map {
                reject_hidden_selection_field(key, child, depth + 1)?;
            }
        }
        Value::Array(values) => {
            for child in values {
                reject_hidden_selection(child, depth + 1)?;
            }
        }
        _ => {}
    }
    Ok(())
}

fn reject_hidden_selection_field(key: &str, value: &Value, depth: usize) -> Result<()> {
    ensure!(
        !matches!(
            key,
            "Provider"
                | "Configuration"
                | "Desktop"
                | "Idle"
                | "Linked"
                | "Choices"
                | "assetID"
                | "selectedID"
        ),
        "selection record occurs in an unsupported scope"
    );
    reject_hidden_selection(value, depth)
}

fn edit_slot(value: &mut Value, id: &str, date: plist::Date) -> Result<u64> {
    let slot = value
        .as_dictionary_mut()
        .context("selection slot is not a dictionary")?;
    // One effective choice is the only proven shape. Never collapse playlists,
    // slideshow choices, or linked state into one video as a side effect.
    ensure!(
        !slot.contains_key("Linked") && !slot.contains_key("Choice") && !slot.contains_key("Nodes"),
        "unsupported selection slot shape"
    );
    for (key, value) in slot.iter() {
        if key != "Content" {
            reject_hidden_selection_field(key, value, 0)?;
        }
    }
    let content = slot
        .get_mut("Content")
        .and_then(Value::as_dictionary_mut)
        .context("selection slot has no Content dictionary")?;
    ensure!(
        content
            .get("Shuffle")
            .is_none_or(|value| value.as_string() == Some("$null")),
        "enabled or unknown shuffle configuration cannot be activated as one wallpaper"
    );
    for (key, value) in content.iter() {
        if key != "Choices" {
            reject_hidden_selection_field(key, value, 0)?;
        }
    }
    let choices = content
        .get_mut("Choices")
        .and_then(Value::as_array_mut)
        .context("selection Content has no Choices array")?;
    ensure!(
        choices.len() == 1,
        "activation requires exactly one choice per selection slot"
    );
    let choice = choices[0]
        .as_dictionary_mut()
        .context("selection choice is not a dictionary")?;
    let provider = choice
        .get("Provider")
        .and_then(Value::as_string)
        .context("selection choice has no provider")?
        .to_owned();
    ensure!(
        matches!(
            provider.as_str(),
            AERIAL | "com.apple.wallpaper.choice.image"
        ),
        "unsupported wallpaper provider: {provider}"
    );
    let mut config = match choice.get("Configuration") {
        Some(Value::Data(data)) if data.is_empty() && provider != AERIAL => Dictionary::new(),
        Some(Value::Data(data)) => decode(data)?
            .into_dictionary()
            .context("configuration is not a dictionary")?,
        Some(Value::Dictionary(map)) => map.clone(),
        _ => bail!("unsupported wallpaper Configuration"),
    };
    if let Some(files) = choice.get("Files") {
        ensure!(files.as_array().is_some(), "unsupported choice Files value");
    }
    // Validate preserved metadata before the unchanged fast path as well.
    // Only these top-level configuration identities belong to the supported
    // choice; selection-bearing fields elsewhere would survive activation.
    for (key, value) in choice.iter() {
        if !matches!(key.as_str(), "Provider" | "Configuration") {
            reject_hidden_selection_field(key, value, 0)?;
        }
    }
    for (key, value) in &config {
        if matches!(key.as_str(), "assetID" | "selectedID") {
            ensure!(value.as_string().is_some(), "unsupported {key}");
        } else {
            reject_hidden_selection_field(key, value, 0)?;
        }
    }
    if provider == AERIAL && config.get("assetID").and_then(Value::as_string) == Some(id) {
        // Conflicting second identity is not an unchanged single selection.
        ensure!(
            config
                .get("selectedID")
                .is_none_or(|v| v.as_string() == Some(id)),
            "conflicting aerial selectedID"
        );
        return Ok(0);
    }
    if config.contains_key("selectedID") {
        config.insert("selectedID".into(), Value::String(id.into()));
    }
    config.insert("assetID".into(), Value::String(id.into()));
    let mut data = Vec::new();
    Value::Dictionary(config).to_writer_binary(&mut data)?;
    choice.insert("Provider".into(), Value::String(AERIAL.into()));
    choice.insert("Configuration".into(), Value::Data(data));
    // File bookmarks belong to the previous provider. Preserve unknown choice
    // keys, but remove its source references when switching to managed aerials.
    if let Some(files) = choice.get_mut("Files") {
        ensure!(files.as_array().is_some(), "unsupported choice Files value");
        *files = Value::Array(Vec::new());
    }
    for key in ["LastSet", "LastUse"] {
        if let Some(value) = slot.get_mut(key) {
            ensure!(value.as_date().is_some(), "unsupported selection timestamp");
            *value = Value::Date(date);
        }
    }
    Ok(1)
}
