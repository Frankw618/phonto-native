//! Read-only inventory classification and provenance checks.
use super::*;
use crate::macos_live_lockscreen::durable;

pub(super) fn inspect_retry(paths: &Paths, id: &str, path: &Path) -> Result<Candidate> {
    ensure!(valid_id(id), "unrecognized cleanup directory");
    let contents = stamps(paths, path)?;
    // The ownership record is removed last. An interruption can leave only the
    // empty directory inside this reserved, non-user-content namespace.
    if contents.iter().all(|s| s.name.is_empty()) {
        return Ok(Candidate {
            id: id.to_owned(),
            kind: "transaction".into(),
            path: path.to_owned(),
            stamps: contents,
            retry: true,
            durable_bytes: 0,
            owner_id: None,
        });
    }
    let record = read_record(path, id)?;
    validate_record_contents(&record, &contents)?;
    Ok(Candidate {
        id: id.to_owned(),
        kind: record.kind,
        path: path.to_owned(),
        stamps: contents,
        retry: true,
        durable_bytes: 0,
        owner_id: record.owner_id,
    })
}

pub(super) fn inspect_transaction(paths: &Paths, id: &str, path: &Path) -> Result<Candidate> {
    ensure!(
        id.starts_with("txn-") && valid_id(id),
        "unrecognized transaction directory"
    );
    let contents = stamps(paths, path)?;
    if !transaction::regular_exists(&path.join("journal.json"))? {
        return inspect_unpublished_staging(paths, id, path, contents);
    }
    validate_contents("transaction", &contents)?;
    ensure!(
        transaction::cleanup_terminal(paths, id)?,
        "unfinished transaction must be retained for recovery"
    );
    transaction::validated_resources(paths, id)?;
    if path.join(RECORD).exists() {
        let record = read_record(path, id)?;
        ensure!(record.kind == "transaction", "cleanup kind changed");
        validate_record_contents(&record, &contents)?;
    }
    Ok(Candidate {
        id: id.into(),
        kind: "transaction".into(),
        path: path.into(),
        stamps: contents,
        retry: false,
        durable_bytes: transaction::durable_cleanup_bytes(paths, id)?,
        owner_id: None,
    })
}

pub(super) fn inspect_durable_staging(paths: &Paths, id: &str, path: &Path) -> Result<Candidate> {
    ensure!(
        id.starts_with("stage-") && valid_id(id),
        "unrecognized durable staging directory"
    );
    let owner_id = durable::validate_staging(paths, path, id)?;
    let contents = stamps(paths, path)?;
    validate_contents("durable_staging", &contents)?;
    if path.join(RECORD).exists() {
        let record = read_record(path, id)?;
        ensure!(
            record.kind == "durable_staging"
                && record.owner_id.as_deref() == Some(owner_id.as_str()),
            "durable staging cleanup kind changed"
        );
        validate_record_contents(&record, &contents)?;
    }
    Ok(Candidate {
        id: id.into(),
        kind: "durable_staging".into(),
        path: path.into(),
        stamps: contents,
        retry: false,
        durable_bytes: 0,
        owner_id: Some(owner_id),
    })
}

pub(super) type Retiring = std::collections::BTreeMap<String, durable::Snapshot>;

pub(super) fn durable_generation_entries(
    paths: &Paths,
    retiring: Option<&Retiring>,
) -> Result<Vec<(String, PathBuf)>> {
    let mut entries = Vec::new();
    for (owner, parent) in children(paths, &paths.state.join(durable::ROOT))? {
        if install::canonical_id(&owner).is_err() || !fs::symlink_metadata(&parent)?.is_dir() {
            entries.push((owner, parent));
            continue;
        }
        for (generation, path) in children(paths, &parent)? {
            // The uninstall journal verifies and retires its own generations
            // record-last, including partially deleted ones. Never treat them
            // as new orphans or charge their bytes a second time.
            if retiring
                .and_then(|owners| owners.get(&owner))
                .is_some_and(|saved| saved.includes(&generation))
            {
                continue;
            }
            if durable::generation_referenced(paths, &owner, &generation)
                .is_ok_and(|referenced| referenced)
            {
                continue;
            }
            entries.push((format!("{owner}/{generation}"), path));
        }
    }
    Ok(entries)
}
pub(super) fn inspect_durable_generation(
    paths: &Paths,
    name: &str,
    path: &Path,
) -> Result<Candidate> {
    let (owner, generation) = name
        .split_once('/')
        .context("unknown durable media directory")?;
    durable::validate_unused_generation(paths, owner, generation)?;
    let id = format!("generation-{generation}");
    let contents = stamps(paths, path)?;
    validate_contents("durable_generation", &contents)?;
    if path.join(RECORD).exists() {
        let record = read_record(path, &id)?;
        ensure!(
            record.kind == "durable_generation" && record.owner_id.as_deref() == Some(owner),
            "durable cleanup ownership changed"
        );
        validate_record_contents(&record, &contents)?;
    }
    Ok(Candidate {
        id,
        kind: "durable_generation".into(),
        path: path.into(),
        stamps: contents,
        retry: false,
        durable_bytes: 0,
        owner_id: Some(owner.into()),
    })
}
pub(super) fn ensure_generation_unreferenced(paths: &Paths, candidate: &Candidate) -> Result<()> {
    let owner = candidate
        .owner_id
        .as_deref()
        .context("durable generation cleanup owner is missing")?;
    let generation = candidate
        .id
        .strip_prefix("generation-")
        .context("invalid durable generation cleanup identity")?;
    ensure!(
        !durable::generation_referenced(paths, owner, generation)?,
        "durable generation became referenced; cleanup refused"
    );
    Ok(())
}

/// Only the exact staging layout of a never-published transaction qualifies:
/// no journal, no old-media copies, no unknown files, and no `latest` pointer.
/// Anything else is retained for inspection exactly as before.
fn inspect_unpublished_staging(
    paths: &Paths,
    id: &str,
    path: &Path,
    contents: Vec<Stamp>,
) -> Result<Candidate> {
    // A live encoder owns an exclusive directory lease. Cleanup planning and
    // execution must both distinguish it from a dead staging remnant.
    let lease = fs::File::open(path)?;
    lease
        .try_lock()
        .context("this import is still processing its video")?;
    validate_contents(UNPUBLISHED_STAGING, &contents)
        .context("transaction has no journal and is not a recognized staging remnant")?;
    ensure!(
        !transaction::is_latest(paths, id)?,
        "latest transaction pointer still references this directory; retained for inspection"
    );
    if path.join(RECORD).exists() {
        let record = read_record(path, id)?;
        ensure!(record.kind == UNPUBLISHED_STAGING, "cleanup kind changed");
        validate_record_contents(&record, &contents)?;
    }
    Ok(Candidate {
        id: id.into(),
        kind: UNPUBLISHED_STAGING.into(),
        path: path.into(),
        stamps: contents,
        retry: false,
        durable_bytes: 0,
        owner_id: None,
    })
}

pub(super) fn inspect_legacy(paths: &Paths, name: &str, path: &Path) -> Result<Candidate> {
    ensure!(
        name.len() == 16
            && name.as_bytes()[8] == b'T'
            && name.as_bytes()[15] == b'Z'
            && name
                .bytes()
                .enumerate()
                .all(|(i, b)| i == 8 || i == 15 || b.is_ascii_digit()),
        "unknown legacy setup directory"
    );
    let contents = stamps(paths, path)?;
    validate_contents("legacy_setup", &contents)?;
    let setup: serde_json::Value = serde_json::from_slice(&fs::read(path.join("setup.json"))?)?;
    let validation: serde_json::Value =
        serde_json::from_slice(&fs::read(path.join("validation.json"))?)?;
    let media: serde_json::Value =
        serde_json::from_slice(&fs::read(path.join("source-media.json"))?)?;
    ensure!(
        setup["created_utc"].is_string()
            && setup["stage"].is_string()
            && setup["records"].is_array()
            && setup["decrypted_sources"].is_array()
            && setup["user_supplied_test_sources"].is_array()
            && setup["app_settings"].is_object()
            && validation["original_catalog_preserved"].is_boolean()
            && validation["fixture_tests"].is_object()
            && validation["recorded_utc"].is_string()
            && media.is_array(),
        "legacy setup records do not match the recognized format"
    );
    // This stage describes when the historical snapshot was captured. The
    // separate validation record establishes that its setup checks completed.
    ensure!(
        setup["stage"].as_str() == Some("before_app_setting_changes")
            && validation["original_catalog_preserved"].as_bool() == Some(true),
        "legacy setup has no supported completed validation; retained for manual inspection"
    );
    let id = format!("setup-{name}");
    if path.join(RECORD).exists() {
        let record = read_record(path, &id)?;
        ensure!(record.kind == "legacy_setup", "cleanup kind changed");
        validate_record_contents(&record, &contents)?;
    }
    Ok(Candidate {
        id,
        kind: "legacy_setup".into(),
        path: path.into(),
        stamps: contents,
        retry: false,
        durable_bytes: 0,
        owner_id: None,
    })
}
