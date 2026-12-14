//! Read-only compatibility inspection and explicitly reviewed catalog upgrades.
//! Version compatibility is not evidence that Apple's renderer adopted a catalog.
pub(super) use super::catalog::parse;
use super::catalog::read as read_regular;
use super::{
    install::{self, Paths},
    protocol::{self, ErrorCode},
    transaction,
};
use anyhow::{Context, Result, ensure};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

const PREFERENCE_KEYS: [&str; 3] = [
    "AerialManifestForceLocal",
    "AerialManifestLocalPathOverride",
    "AerialManifestURLOverride",
];

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum State {
    Compatible,
    UpgradeRequired,
    Unsupported,
    Unknown,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Compatibility {
    pub state: State,
    pub local_version: Option<u64>,
    pub system_version: Option<u64>,
    pub can_upgrade: bool,
    pub detail: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub(super) struct Evidence {
    pub system_catalog: String,
    pub preferences: Value,
}

/// The complete set of reviewed transitions and their persisted recovery formats.
/// Construction is restricted so callers cannot authorize an arbitrary version.
#[derive(Debug, Clone, Copy)]
pub(super) struct UpgradeTransition {
    from: u64,
    to: u64,
    journal_version: u32,
}

impl UpgradeTransition {
    const SUPPORTED: [Self; 2] = [
        Self {
            from: 1,
            to: 2,
            journal_version: 9,
        },
        Self {
            from: 2,
            to: 3,
            journal_version: 10,
        },
    ];

    pub(super) fn for_versions(from: u64, to: u64) -> Option<Self> {
        Self::SUPPORTED
            .into_iter()
            .find(|t| (t.from, t.to) == (from, to))
    }

    pub(super) fn for_journal_version(version: u32) -> Option<Self> {
        Self::SUPPORTED
            .into_iter()
            .find(|t| t.journal_version == version)
    }

    pub(super) fn journal_version(self) -> u32 {
        self.journal_version
    }
}

#[derive(Clone, Copy)]
pub(super) struct UpgradeContext<'a> {
    pub transition: UpgradeTransition,
    pub evidence: &'a Evidence,
}

pub(super) fn compatible_versions(local: u64, system: u64) -> bool {
    matches!((local, system), (1, 1) | (2, 1) | (2, 2) | (3, 3))
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum UpgradeStatus {
    Planned,
    Upgraded,
    Unchanged,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct UpgradeReport {
    pub plan_token: String,
    pub from_version: u64,
    pub to_version: u64,
    pub managed_count: usize,
    pub changes_required: bool,
}

pub(super) struct UpgradePlan {
    pub catalog: install::Plan,
    pub evidence: Evidence,
    pub report: UpgradeReport,
    transition: Option<UpgradeTransition>,
}

impl UpgradePlan {
    pub(super) fn write_context(&self) -> Result<UpgradeContext<'_>> {
        Ok(UpgradeContext {
            transition: self
                .transition
                .context("unchanged catalog cannot start a transaction")?,
            evidence: &self.evidence,
        })
    }
}

fn preferences(paths: &Paths) -> Result<Value> {
    if let Some(path) = &paths.catalog_preferences {
        return parse(&read_regular(path)?);
    }
    // Core Foundation reads effective app preferences, including managed/host
    // values, without launching defaults or changing preferences.
    use objc2_core_foundation::{CFBoolean, CFPreferencesCopyAppValue, CFString};
    let domain = CFString::from_str("com.apple.wallpaper.aerial");
    let mut values = serde_json::Map::new();
    for key in PREFERENCE_KEYS {
        if let Some(value) = CFPreferencesCopyAppValue(&CFString::from_str(key), &domain) {
            let value = if let Some(v) = value.downcast_ref::<CFBoolean>() {
                json!(v.value())
            } else if let Some(v) = value.downcast_ref::<CFString>() {
                json!(v.to_string())
            } else {
                anyhow::bail!("unsupported catalog preference value for {key}")
            };
            values.insert(key.into(), value);
        }
    }
    Ok(Value::Object(values))
}

pub(super) fn environment(paths: &Paths) -> Result<Evidence> {
    let bytes = read_regular(&paths.system_manifest)?;
    let catalog = parse(&bytes)?;
    install::validate_catalog(&catalog)?;
    Ok(Evidence {
        system_catalog: String::from_utf8(bytes)?,
        preferences: preferences(paths)?,
    })
}

fn default_source(value: &Value) -> bool {
    let Some(object) = value.as_object() else {
        return false;
    };
    object
        .keys()
        .all(|key| PREFERENCE_KEYS.contains(&key.as_str()))
        && object.get(PREFERENCE_KEYS[0]).is_none_or(|v| v == false)
        && PREFERENCE_KEYS[1..]
            .iter()
            .all(|key| object.get(*key).is_none_or(|v| v.as_str() == Some("")))
}

fn classify(local: &Value, evidence: &Evidence) -> Compatibility {
    let local_version = local["version"].as_u64().filter(|v| *v > 0);
    let system_version = parse(evidence.system_catalog.as_bytes())
        .ok()
        .and_then(|v| v["version"].as_u64().filter(|v| *v > 0));
    let mut report = Compatibility {
        state: State::Unsupported,
        local_version,
        system_version,
        can_upgrade: false,
        detail: None,
    };
    if !default_source(&evidence.preferences) {
        report.detail = Some("A system wallpaper catalog override is active or unrecognized. Phonto cannot verify the catalog source.".into());
    } else if local_version.is_none() || system_version.is_none() {
        report.detail = Some("A wallpaper catalog is missing a valid integer version.".into());
    } else if let Some((local, system)) = local_version.zip(system_version) {
        if compatible_versions(local, system) {
            report.state = State::Compatible;
        } else if UpgradeTransition::for_versions(local, system).is_some() {
            report.state = State::UpgradeRequired;
            report.can_upgrade = true;
            report.detail = Some("macOS ignores this older wallpaper catalog. Review the catalog upgrade before applying wallpapers.".into());
        } else {
            report.detail = Some(
                "This wallpaper catalog version pair has not been validated by this Phonto build."
                    .into(),
            );
        }
    }
    report
}

pub(super) fn inspect(paths: &Paths) -> Compatibility {
    let local = read_regular(&paths.manifest)
        .map_err(anyhow::Error::from)
        .and_then(|bytes| parse(&bytes));
    inspect_local(paths, local.as_ref().map_err(|e| anyhow::anyhow!("{e:#}")))
}

pub(super) fn inspect_local(paths: &Paths, local: Result<&Value>) -> Compatibility {
    let local_version = local
        .as_ref()
        .ok()
        .and_then(|v| v["version"].as_u64().filter(|v| *v > 0));
    match (local, environment(paths)) {
        (Ok(local), Ok(evidence)) => classify(local, &evidence),
        (_, Err(error)) | (Err(error), _) => Compatibility {
            state: State::Unknown,
            local_version,
            system_version: None,
            can_upgrade: false,
            detail: Some(format!(
                "Catalog compatibility could not be checked: {error:#}"
            )),
        },
    }
}

pub(super) fn require_compatible(paths: &Paths) -> Result<()> {
    let report = inspect(paths);
    if report.state != State::Compatible {
        return Err(protocol::failure(
            ErrorCode::CatalogIncompatible,
            report
                .detail
                .unwrap_or_else(|| "The system wallpaper catalog is incompatible.".into()),
        ));
    }
    Ok(())
}

pub(super) fn prepare(paths: &Paths) -> Result<UpgradePlan> {
    paths.check()?;
    transaction::preview_ready(paths)?;
    let before = read_regular(&paths.manifest)?;
    let catalog = parse(&before)?;
    install::validate_catalog(&catalog)?;
    let evidence =
        environment(paths).map_err(|e| protocol::tag(e, ErrorCode::CatalogIncompatible))?;
    let compatibility = classify(&catalog, &evidence);
    ensure_supported(&compatibility)?;
    let from = compatibility.local_version.unwrap();
    let transition = UpgradeTransition::for_versions(from, compatibility.system_version.unwrap());
    let to = transition.map_or(from, |t| t.to);
    let count = catalog["assets"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|a| install::own(a))
        .count();
    let after = if let Some(transition) = transition {
        upgraded_bytes(&before, transition)?
    } else {
        before.clone()
    };
    let token = uuid::Uuid::new_v5(&uuid::Uuid::NAMESPACE_OID,&serde_json::to_vec(&json!({"operation":"catalog-upgrade-v1","before":before,"after":after,"evidence":evidence}))?).to_string();
    Ok(UpgradePlan {
        catalog: install::Plan {
            id: install::CATEGORY.into(),
            before,
            after,
            remove: false,
            existed: true,
            selected_store: None,
        },
        evidence,
        transition,
        report: UpgradeReport {
            plan_token: token,
            from_version: from,
            to_version: to,
            managed_count: count,
            changes_required: transition.is_some(),
        },
    })
}

/// Change the single root version token. Preserve even whitespace, number
/// spellings and unknown JSON data byte-for-byte instead of reserializing it.
fn upgraded_bytes(before: &[u8], transition: UpgradeTransition) -> Result<Vec<u8>> {
    fn whitespace(bytes: &[u8], cursor: &mut usize) {
        while bytes.get(*cursor).is_some_and(u8::is_ascii_whitespace) {
            *cursor += 1;
        }
    }
    let mut cursor = 0;
    whitespace(before, &mut cursor);
    ensure!(
        before.get(cursor) == Some(&b'{'),
        "catalog is not an object"
    );
    cursor += 1;
    loop {
        whitespace(before, &mut cursor);
        let mut key_reader =
            serde_json::Deserializer::from_slice(&before[cursor..]).into_iter::<String>();
        let key = key_reader.next().context("catalog version is missing")??;
        cursor += key_reader.byte_offset();
        whitespace(before, &mut cursor);
        ensure!(before.get(cursor) == Some(&b':'), "invalid catalog member");
        cursor += 1;
        whitespace(before, &mut cursor);
        let start = cursor;
        let mut value_reader =
            serde_json::Deserializer::from_slice(&before[cursor..]).into_iter::<Value>();
        value_reader.next().context("catalog value is missing")??;
        cursor += value_reader.byte_offset();
        if key == "version" {
            ensure!(
                before[start..cursor] == [b'0' + transition.from as u8],
                "catalog upgrade requires the reviewed source version"
            );
            let mut after = before.to_vec();
            after[start] = b'0' + transition.to as u8;
            return Ok(after);
        }
        whitespace(before, &mut cursor);
        ensure!(
            before.get(cursor) == Some(&b','),
            "catalog version is missing"
        );
        cursor += 1;
    }
}

fn ensure_supported(c: &Compatibility) -> Result<()> {
    if c.state == State::Compatible || c.can_upgrade {
        Ok(())
    } else {
        Err(protocol::failure(
            ErrorCode::CatalogIncompatible,
            c.detail
                .clone()
                .unwrap_or_else(|| "Catalog upgrade is unsupported.".into()),
        ))
    }
}

pub(super) fn validate_snapshots(
    id: &str,
    before: &[u8],
    after: &[u8],
    context: UpgradeContext<'_>,
) -> Result<()> {
    ensure!(
        id == install::CATEGORY,
        "catalog upgrade must target the Phonto category"
    );
    let mut left = parse(before)?;
    let mut right = parse(after)?;
    install::validate_catalog(&left)?;
    install::validate_catalog(&right)?;
    ensure!(
        left["version"].as_u64() == Some(context.transition.from)
            && right["version"].as_u64() == Some(context.transition.to),
        "catalog versions do not match the recorded recovery format"
    );
    let c = classify(&left, context.evidence);
    ensure!(
        c.can_upgrade && c.system_version == Some(context.transition.to),
        "catalog upgrade evidence does not authorize the recorded transition"
    );
    left.as_object_mut().unwrap().remove("version");
    right.as_object_mut().unwrap().remove("version");
    ensure!(
        left == right,
        "catalog upgrade changes fields other than the catalog version"
    );
    ensure!(
        upgraded_bytes(before, context.transition)? == after,
        "catalog upgrade modifies bytes outside the root version token"
    );
    Ok(())
}

pub(super) fn check_environment(paths: &Paths, evidence: &Evidence) -> Result<()> {
    let current = environment(paths).map_err(|e| protocol::tag(e, ErrorCode::CatalogChanged))?;
    if current != *evidence {
        return Err(protocol::failure(
            ErrorCode::CatalogChanged,
            "System catalog or catalog-source preferences changed during upgrade.",
        ));
    }
    Ok(())
}

pub(super) fn apply(
    paths: &Paths,
    token: &str,
) -> Result<(UpgradeStatus, UpgradeReport, Option<String>)> {
    let plan = prepare(paths)?;
    if plan.report.plan_token != token {
        return Err(protocol::failure(
            ErrorCode::CatalogChanged,
            "Catalog upgrade changed since preview. Review a fresh plan.",
        ));
    }
    if !plan.report.changes_required {
        return Ok((UpgradeStatus::Unchanged, plan.report, None));
    }
    let _lock = transaction::Lock::acquire(paths)?;
    let plan = prepare(paths)?;
    if plan.report.plan_token != token {
        return Err(protocol::failure(
            ErrorCode::CatalogChanged,
            "Catalog upgrade changed since preview. Review a fresh plan.",
        ));
    }
    let id = transaction::execute_catalog_upgrade_locked(paths, &plan)?;
    Ok((UpgradeStatus::Upgraded, plan.report, Some(id)))
}

/// Kept separate from live inspection so legacy shared fixtures can validate
/// additive fields without reading user or system state.
#[cfg(test)]
pub(super) fn validate_compatibility(c: &Compatibility) -> Result<()> {
    let versions = c.local_version.zip(c.system_version);
    let valid = match c.state {
        State::Compatible => {
            !c.can_upgrade && versions.is_some_and(|(l, s)| compatible_versions(l, s))
        }
        State::UpgradeRequired => {
            c.can_upgrade
                && versions.is_some_and(|(l, s)| UpgradeTransition::for_versions(l, s).is_some())
        }
        State::Unsupported | State::Unknown => !c.can_upgrade,
    };
    ensure!(
        valid && c.local_version != Some(0) && c.system_version != Some(0),
        "invalid catalog compatibility evidence"
    );
    if let Some(detail) = &c.detail {
        ensure!(!detail.is_empty(), "empty catalog compatibility detail");
    }
    Ok(())
}
