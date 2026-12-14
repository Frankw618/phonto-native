//! Read the entire wallpaper store, including configurations embedded as binary
//! plists. Unknown/unreadable configurations fail closed for destructive actions.
//!
//! The store keeps one record per slot: `Desktop` (the wallpaper, which the lock
//! screen animates too) and `Idle` (the idle screen saver). macOS writes both
//! slots when a choice is made with "use as both", and afterwards may update
//! only one of them, so an entry can stay registered in a slot that no longer
//! shows on screen. Callers get the slot and scope of every reference so they
//! can say exactly which setting still points at an entry.
use anyhow::{Context as _, Result, bail};
use plist::Value;
use serde::{Deserialize, Serialize};
use std::{io::Cursor, path::Path};

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Slot {
    Desktop,
    ScreenSaver,
    Unknown,
}
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Scope {
    SystemDefault,
    AllSpaces,
    Space,
    Display,
    Unknown,
}
/// Where the store references an asset. Ordering groups by slot, then scope.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
pub struct Context {
    pub slot: Slot,
    pub scope: Scope,
}
impl Context {
    fn from_path(path: &[String]) -> Self {
        let scope = match path.first().map(String::as_str) {
            Some("SystemDefault") => Scope::SystemDefault,
            Some("AllSpacesAndDisplays") => Scope::AllSpaces,
            Some("Spaces") => Scope::Space,
            Some("Displays") => Scope::Display,
            _ => Scope::Unknown,
        };
        let slot = path
            .iter()
            .rev()
            .find_map(|key| match key.as_str() {
                "Desktop" => Some(Slot::Desktop),
                "Idle" => Some(Slot::ScreenSaver),
                _ => None,
            })
            .unwrap_or(Slot::Unknown);
        Self { slot, scope }
    }
}

pub(super) struct Snapshot {
    pub bytes: Vec<u8>,
    strings: Vec<String>,
    references: Vec<(String, Context)>,
}
impl Snapshot {
    pub fn selected(&self, id: &str) -> bool {
        let id = id.to_ascii_uppercase();
        self.strings
            .iter()
            .any(|s| s.to_ascii_uppercase().contains(&id))
    }
    /// Every slot that references `id`, deduplicated. A bare mention outside a
    /// recognized choice still counts as in use, with an unknown placement.
    pub fn contexts(&self, id: &str) -> Vec<Context> {
        let id = id.to_ascii_uppercase();
        let mut found: Vec<Context> = self
            .references
            .iter()
            .filter(|(reference, _)| *reference == id)
            .map(|(_, context)| *context)
            .collect();
        found.sort();
        found.dedup();
        if found.is_empty() && self.selected(&id) {
            found.push(Context {
                slot: Slot::Unknown,
                scope: Scope::Unknown,
            });
        }
        found
    }
}
pub(super) fn load(path: &Path) -> Result<Snapshot> {
    let bytes = super::catalog::selection_bytes(path)
        .context("cannot read current wallpaper selection")
        .map_err(|e| {
            super::protocol::tag(
                e,
                crate::macos_live_lockscreen::protocol::ErrorCode::SelectionUnknown,
            )
        })?;
    decode(bytes).map_err(|e| {
        super::protocol::tag(
            e,
            crate::macos_live_lockscreen::protocol::ErrorCode::SelectionUnknown,
        )
    })
}
fn decode(bytes: Vec<u8>) -> Result<Snapshot> {
    let root =
        Value::from_reader(Cursor::new(&bytes)).context("cannot decode wallpaper selection")?;
    let dict = root
        .as_dictionary()
        .context("unknown wallpaper store layout")?;
    if !dict.contains_key("SystemDefault") && !dict.contains_key("AllSpacesAndDisplays") {
        bail!("unknown wallpaper store layout");
    }
    let mut choices = 0;
    let mut strings = Vec::new();
    let mut references = Vec::new();
    let mut path = Vec::new();
    walk(
        &root,
        &mut path,
        &mut choices,
        &mut strings,
        &mut references,
    )?;
    if choices == 0 {
        bail!("no recognizable wallpaper choices in the store");
    }
    Ok(Snapshot {
        bytes,
        strings,
        references,
    })
}
pub(super) fn ensure_not_selected(path: &Path, asset_id: &str) -> Result<Vec<u8>> {
    let snapshot = load(path)?;
    if snapshot.selected(asset_id) {
        let contexts = snapshot.contexts(asset_id);
        let slots: Vec<Slot> = contexts.iter().map(|c| c.slot).collect();
        let (message, detail) = if slots.contains(&Slot::Desktop) {
            (
                "this wallpaper is the desktop selection (the lock screen shows it too); select another wallpaper in System Settings first",
                super::protocol::UserDetail::new(
                    "backend.detail.selected_desktop",
                    "This wallpaper is selected for the desktop and lock screen. Choose another wallpaper in System Settings → Wallpaper, then refresh before deleting.",
                ),
            )
        } else if slots.contains(&Slot::ScreenSaver) {
            (
                "this wallpaper is still registered as the idle screen saver; select another screen saver in System Settings first",
                super::protocol::UserDetail::new(
                    "backend.detail.selected_screen_saver",
                    "This wallpaper is still registered as the idle screen saver. Choose another item in System Settings → Screen Saver, turn off Show as Wallpaper, then refresh before deleting.",
                ),
            )
        } else {
            (
                "this wallpaper is referenced by the wallpaper selection store; select another wallpaper and screen saver in System Settings first",
                super::protocol::UserDetail::new(
                    "backend.detail.selected_unknown",
                    "The system wallpaper selection still references this wallpaper. Choose other wallpaper and screen saver items in System Settings, then refresh before deleting.",
                ),
            )
        };
        return Err(super::protocol::failure_detailed(
            crate::macos_live_lockscreen::protocol::ErrorCode::InUse,
            message,
            detail,
        ));
    }
    Ok(snapshot.bytes)
}
#[cfg(test)]
pub(super) fn check_bytes(bytes: &[u8], asset_id: &str) -> Result<()> {
    let snapshot = decode(bytes.to_vec())?;
    if snapshot.selected(asset_id) {
        bail!("wallpaper is selected");
    }
    Ok(())
}
#[cfg(test)]
pub(super) fn snapshot_from_bytes(bytes: &[u8]) -> Result<Snapshot> {
    decode(bytes.to_vec())
}

fn walk(
    value: &Value,
    path: &mut Vec<String>,
    choices: &mut usize,
    strings: &mut Vec<String>,
    references: &mut Vec<(String, Context)>,
) -> Result<()> {
    if path.len() > 64 {
        bail!("wallpaper selection nesting is unsupported; deletion refused");
    }
    match value {
        Value::Dictionary(map) => {
            for (key, val) in map {
                if key == "Choices" {
                    let list = val
                        .as_array()
                        .context("unknown Choices record; deletion refused")?;
                    let placement = Context::from_path(path);
                    for choice in list {
                        let choice = choice
                            .as_dictionary()
                            .context("unknown wallpaper choice; deletion refused")?;
                        let provider = choice
                            .get("Provider")
                            .and_then(Value::as_string)
                            .context("wallpaper choice has no provider; deletion refused")?;
                        if provider.is_empty() {
                            bail!("empty wallpaper provider; deletion refused");
                        }
                        *choices += 1;
                        if provider == "com.apple.wallpaper.choice.aerials" {
                            let config = choice
                                .get("Configuration")
                                .context("aerial choice has no configuration; deletion refused")?;
                            let decoded = decode_configuration(config)?;
                            let mut ids = Vec::new();
                            aerial_ids(&decoded, &mut ids);
                            if ids.is_empty() {
                                bail!("unknown aerial selection configuration; deletion refused");
                            }
                            for id in ids {
                                let id = id.to_ascii_uppercase();
                                if path.iter().any(|key| key == "Linked") {
                                    references.push((
                                        id.clone(),
                                        Context {
                                            slot: Slot::Desktop,
                                            scope: placement.scope,
                                        },
                                    ));
                                    references.push((
                                        id,
                                        Context {
                                            slot: Slot::ScreenSaver,
                                            scope: placement.scope,
                                        },
                                    ));
                                } else {
                                    references.push((id, placement));
                                }
                            }
                        }
                    }
                }
                path.push(key.clone());
                let result = if key == "Configuration" {
                    decode_configuration(val)
                        .and_then(|decoded| walk(&decoded, path, choices, strings, references))
                } else {
                    walk(val, path, choices, strings, references)
                };
                path.pop();
                result?;
            }
        }
        Value::Array(values) => {
            for val in values {
                walk(val, path, choices, strings, references)?;
            }
        }
        Value::String(text) => strings.push(text.clone()),
        // Options/bookmarks outside a Configuration do not select an aerial.
        Value::Data(_)
        | Value::Boolean(_)
        | Value::Date(_)
        | Value::Real(_)
        | Value::Integer(_)
        | Value::Uid(_) => {}
        _ => bail!("unsupported wallpaper selection value; deletion refused"),
    }
    Ok(())
}

fn decode_configuration(value: &Value) -> Result<Value> {
    match value {
        Value::Data(bytes) if !bytes.is_empty() && bytes.len() <= 8 * 1024 * 1024 => {
            Value::from_reader(Cursor::new(bytes))
                .context("unknown encoded wallpaper configuration; deletion refused")
        }
        Value::Dictionary(_) => Ok(value.clone()),
        // Some non-aerial image providers have no configuration at all.
        Value::Data(bytes) if bytes.is_empty() => Ok(Value::Dictionary(Default::default())),
        _ => bail!("unsupported wallpaper configuration; deletion refused"),
    }
}

fn aerial_ids(value: &Value, out: &mut Vec<String>) {
    match value {
        Value::Dictionary(map) => {
            for (k, v) in map {
                if (k == "assetID" || k == "selectedID")
                    && let Some(text) = v.as_string()
                    && !text.is_empty()
                {
                    out.push(text.to_owned());
                } else {
                    aerial_ids(v, out);
                }
            }
        }
        Value::Array(vals) => vals.iter().for_each(|v| aerial_ids(v, out)),
        _ => {}
    }
}
