//! Terminal ownership, cleanup proofs and protected-generation retention.
use super::*;
use crate::macos_live_lockscreen::activation;
use crate::macos_live_lockscreen::cleanup;
use crate::macos_live_lockscreen::durable;
use crate::macos_live_lockscreen::ownership;

pub(in crate::macos_live_lockscreen) struct ResourceProof {
    pub id: String,
    pub snapshots: [Option<PathBuf>; 2],
    pub ownership: Option<ownership::Receipt>,
}

pub(in crate::macos_live_lockscreen) fn validated_resources(
    paths: &Paths,
    id: &str,
) -> Result<Vec<ResourceProof>> {
    let (dir, journal) = read_journal(paths, id)?;
    validate_retired(&dir, &journal)?;
    for (index, name) in PUBLICATION.iter().enumerate() {
        let witness = dir.join(name);
        if regular_exists(&witness)? {
            let claim = journal
                .repair_identity
                .as_ref()
                .and_then(|identity| identity.publication[index].as_ref())
                .context("unrecorded publication witness must be retained")?;
            ensure!(
                claim.matches(
                    &witness,
                    matches!(journal.version, 11 | 12)
                        && matches!(journal.phase, Phase::Restored | Phase::RolledBack)
                )? && files_equal(&witness, &dir.join(NEW[index]))?,
                "publication witness changed; recovery evidence must be retained"
            );
        }
    }
    let before = fs::read(dir.join("before.json"))?;
    let after = fs::read(dir.join("after.json"))?;
    if journal.operation == Some(Operation::Activate) {
        activation::validate_evidence(
            paths,
            &journal.asset_id,
            &before,
            &after,
            journal
                .activation
                .as_ref()
                .context("activation evidence missing")?,
        )?;
        for name in OLD.into_iter().chain(NEW) {
            ensure!(
                !regular_exists(&dir.join(name))?,
                "activation journal unexpectedly contains media"
            );
        }
        return Ok(Vec::new());
    }
    validate_transaction_snapshots(
        paths,
        journal.operation,
        &journal.asset_id,
        journal.remove,
        journal.existed,
        &before,
        &after,
        journal.catalog_upgrade_context()?,
    )?;
    if journal.is_metadata_only() {
        for name in OLD.into_iter().chain(NEW) {
            ensure!(
                !regular_exists(&dir.join(name))?,
                "metadata journal unexpectedly contains media"
            );
        }
        return Ok(Vec::new());
    }
    for i in 0..2 {
        journal.validate_saved_media(&dir, i)?;
    }
    // An aborted preflight never published a file. Matching bytes alone
    // cannot turn its staged resources into ownership of a later replacement.
    if journal.phase == Phase::Aborted && journal.version >= 11 {
        return Ok(Vec::new());
    }
    let mut result = Vec::new();
    for names in [OLD, NEW] {
        let mut files = [None, None];
        for i in 0..2 {
            let path = dir.join(names[i]);
            if regular_exists(&path)? {
                files[i] = Some(path);
            }
        }
        result.push(ResourceProof {
            id: journal.asset_id.clone(),
            snapshots: files,
            ownership: journal.ownership.clone(),
        });
    }
    Ok(result)
}

/// Before GC removes the last media proof, retain only identities of live
/// resources that still match that proof. Failure leaves the journal intact.
pub(in crate::macos_live_lockscreen) fn preserve_ownership(paths: &Paths, id: &str) -> Result<()> {
    use crate::macos_live_lockscreen::{install, ownership};
    let (dir, journal) = read_journal(paths, id)?;
    ensure!(
        !journal.phase.pending(),
        "unfinished ownership evidence must be retained"
    );
    let candidates = validated_resources(paths, id)?;
    let receipt_result = (|| -> Result<()> {
        if journal.is_metadata_only() || (journal.phase == Phase::Aborted && journal.version >= 11)
        {
            return Ok(());
        }
        let actual = ownership::current(paths, &journal.asset_id)?;
        if actual.files.iter().all(Option::is_none) {
            return ownership::forget_absent(paths, &journal.asset_id);
        }
        let receipts = ownership::read(paths)?;
        if receipts
            .get(&journal.asset_id)
            .is_some_and(|saved| ownership::verify(saved, &actual).is_ok())
        {
            return Ok(());
        }
        if let Some(expected) = &journal.ownership {
            ownership::verify(expected, &actual)?;
        }
        if journal.ownership.is_none() && !receipts.contains_key(&journal.asset_id) {
            ensure!(
                !cleanup::historical_resources(paths)?
                    .iter()
                    .any(|proof| { proof.id == journal.asset_id && proof.ownership.is_some() }),
                "a legacy snapshot cannot replace recorded transaction identities"
            );
        }
        let catalog: serde_json::Value = crate::macos_live_lockscreen::catalog::parse(
            &crate::macos_live_lockscreen::catalog::read(&paths.manifest)?,
        )?;
        validate_catalog(&catalog)?;
        if let Some(asset) = catalog["assets"]
            .as_array()
            .unwrap()
            .iter()
            .find(|asset| asset["id"].as_str() == Some(&journal.asset_id))
        {
            install::ensure_exclusive_owned(asset, &journal.asset_id, paths)?;
        }
        let replace = journal.ownership.is_some() && latest(paths)?.as_deref() == Some(id);
        let targets = paths.resources(&journal.asset_id);
        let matches = |files: &[Option<std::path::PathBuf>; 2]| -> Result<bool> {
            for index in 0..2 {
                if actual.files[index].is_some() {
                    // A sparse repair never takes ownership of a replacement.
                    // Only the exact previously verified, untouched file qualifies.
                    if journal.untouched(index) {
                        let identity = journal
                            .repair_identity
                            .as_ref()
                            .context("missing repair receipt")?;
                        if journal.ownership.is_none()
                            || !ownership::same_stamp(
                                &actual.files[index],
                                &identity.before.files[index],
                            )
                        {
                            return Ok(false);
                        }
                        continue;
                    }
                    let Some(proof) = &files[index] else {
                        return Ok(false);
                    };
                    if !files_equal(&targets[index], proof)? {
                        return Ok(false);
                    }
                }
            }
            Ok(true)
        };
        if receipts.contains_key(&journal.asset_id) {
            ensure!(
                replace,
                "live media no longer matches its receipt; older recovery proof must be retained"
            );
            let expected = if journal.phase == Phase::Committed && !journal.remove {
                NEW
            } else {
                OLD
            };
            let files = expected.map(|name| {
                let file = dir.join(name);
                file.exists().then_some(file)
            });
            ensure!(
                matches(&files)?,
                "live media does not match the terminal transaction outcome"
            );
        } else {
            let mut proven = false;
            for candidate in &candidates {
                proven |= matches(&candidate.snapshots)?;
            }
            ensure!(
                proven,
                "live managed media has no matching recovery proof; cleanup refused"
            );
        }
        ownership::record_proven(paths, &journal.asset_id, actual, replace)
    })();
    receipt_result?;
    // Preserve committed ownership before retirement can fail part way. A
    // later transaction for another asset must not strand this asset's proof.
    if let Some(saved) = &journal.durable_snapshot {
        latest(paths)?; // Retain proof if the transaction pointer is unreadable.
        durable::finalize_transaction(paths, &journal.asset_id, saved)?;
    }
    if journal.remove && journal.phase == Phase::Committed {
        cleanup::finish_asset_staging(paths, &journal.asset_id)?;
    }
    Ok(())
}

pub(in crate::macos_live_lockscreen) fn durable_cleanup_bytes(
    paths: &Paths,
    id: &str,
) -> Result<u64> {
    let (_, journal) = read_journal(paths, id)?;
    if journal.durable_snapshot.is_some() {
        latest(paths)?;
    }
    match journal.durable_snapshot {
        Some(saved) => durable::retirement_bytes(paths, &journal.asset_id, &saved),
        None => Ok(0),
    }
}

/// Even terminal recovery evidence can still retain an old generation. A
/// standalone orphan cleanup may not steal it from the transaction lifecycle.
pub(in crate::macos_live_lockscreen) fn durable_generation_referenced(
    paths: &Paths,
    generation: &str,
) -> Result<bool> {
    if let Some(id) = latest(paths)? {
        read_journal(paths, &id)?;
    }
    let parent = paths.state.join("backups");
    paths.safe_path(&parent)?;
    if !parent.try_exists()? {
        return Ok(false);
    }
    for entry in fs::read_dir(parent)? {
        let entry = entry?;
        let path = entry.path();
        paths.safe_path(&path)?;
        if entry.file_name() == ".DS_Store" {
            continue;
        }
        if !regular_exists(&path.join("journal.json"))? {
            continue;
        }
        let id = entry
            .file_name()
            .to_str()
            .context("invalid transaction directory name")?
            .to_owned();
        let (dir, journal) = read_journal(paths, &id)?;
        if serde_json::to_string(&journal)?
            .to_ascii_uppercase()
            .contains(generation)
        {
            return Ok(true);
        }
        for file in ["before.json", "after.json"] {
            if String::from_utf8_lossy(&fs::read(dir.join(file))?)
                .to_ascii_uppercase()
                .contains(generation)
            {
                return Ok(true);
            }
        }
    }
    Ok(false)
}
