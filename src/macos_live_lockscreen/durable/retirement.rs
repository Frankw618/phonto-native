//! Immutable generation inventory, retirement and guarded retries.
use super::*;
use crate::macos_live_lockscreen::selection;

/// Retire only the immutable files pinned in transaction evidence. Missing
/// recorded files are successful prior cleanup steps; a replacement, additional
/// file, or changed record is never adopted on retry. The record is removed last.
pub(in crate::macos_live_lockscreen) fn retire(
    paths: &Paths,
    id: &str,
    saved: &Snapshot,
    keep: Option<&str>,
) -> Result<()> {
    let parent = asset_root(paths, id)?;
    if !directory(paths, &parent)? {
        return Ok(());
    }
    ensure!(
        directory_identity(&parent)? == saved.directory,
        "durable owner directory was replaced"
    );
    for entry in fs::read_dir(&parent)? {
        let name = entry?
            .file_name()
            .to_str()
            .context("invalid durable generation")?
            .to_owned();
        ensure!(
            saved.generations.contains_key(&name) || keep == Some(name.as_str()),
            "new durable generation appeared during cleanup"
        );
    }
    for (generation, expected) in &saved.generations {
        if keep == Some(generation.as_str()) {
            continue;
        }
        let dir = parent.join(generation);
        if !directory(paths, &dir)? {
            continue;
        }
        ensure!(
            directory_identity(&dir)? == expected.directory,
            "durable generation directory was replaced"
        );
        let record_path = dir.join("record.json");
        let names = fs::read_dir(&dir)?
            .map(|e| e.map(|e| e.file_name().to_string_lossy().into_owned()))
            .collect::<std::io::Result<BTreeSet<_>>>()?;
        ensure!(
            names
                .iter()
                .all(|n| [NAMES[0], NAMES[1], "record.json", STAGING_RECORD].contains(&n.as_str())),
            "unknown durable file retained"
        );
        if names.is_empty() {
            fs::remove_dir(&dir)?;
            transaction::sync_parent(&dir)?;
            continue;
        }
        ensure!(
            metadata(paths, &record_path)?.as_ref() == Some(&expected.record_identity),
            "durable ownership record changed"
        );
        ensure!(
            serde_json::from_slice::<Value>(&fs::read(&record_path)?)?
                == serde_json::to_value(&expected.record)?,
            "durable ownership evidence changed"
        );
        if let Some(marker) = metadata(paths, &dir.join(STAGING_RECORD))? {
            ensure!(
                Some(&marker) == expected.staging_identity.as_ref(),
                "durable staging ownership marker changed"
            );
        }
        for (i, name) in NAMES.iter().enumerate() {
            let target = dir.join(name);
            if let Some(current) = metadata(paths, &target)? {
                ensure!(
                    current == expected.record.files[i].identity
                        && digest(paths, &target)? == expected.record.files[i].sha256,
                    "durable copy changed before cleanup"
                );
                ensure!(
                    metadata(paths, &record_path)?.as_ref() == Some(&expected.record_identity),
                    "durable record changed during cleanup"
                );
                transaction::remove_regular(&target)?;
            }
        }
        ensure!(
            metadata(paths, &record_path)?.as_ref() == Some(&expected.record_identity),
            "durable record changed before finalization"
        );
        if let Some(marker) = metadata(paths, &dir.join(STAGING_RECORD))? {
            ensure!(
                Some(&marker) == expected.staging_identity.as_ref(),
                "durable staging marker changed before removal"
            );
            transaction::remove_regular(&dir.join(STAGING_RECORD))?;
        }
        transaction::remove_regular(&record_path)?;
        fs::remove_dir(&dir)?;
        transaction::sync_parent(&dir)?;
    }
    if keep.is_none() {
        fs::remove_dir(&parent)?;
        transaction::sync_parent(&parent)?;
    }
    Ok(())
}
pub(in crate::macos_live_lockscreen) fn finalize_transaction(
    paths: &Paths,
    id: &str,
    saved: &Snapshot,
) -> Result<()> {
    let (_, value) = catalog(paths)?;
    let asset = value["assets"]
        .as_array()
        .unwrap()
        .iter()
        .find(|a| a["id"].as_str() == Some(id));
    if let Some(asset) = asset {
        install::ensure_exclusive_owned(asset, id, paths)?;
        let reference = parse_reference(asset)?;
        if let Some(reference) = &reference {
            read_master(paths, id, reference, true)?;
        }
        retire(
            paths,
            id,
            saved,
            reference.as_ref().map(|r| r.generation.as_str()),
        )
    } else {
        selection::ensure_not_selected(&paths.selection, id)?;
        install::ensure_resources_unshared(&value, &[id.to_owned()], paths)?;
        retire(paths, id, saved, None)
    }
}

pub(in crate::macos_live_lockscreen) fn retirement_bytes(
    paths: &Paths,
    id: &str,
    saved: &Snapshot,
) -> Result<u64> {
    let (_, value) = catalog(paths)?;
    let asset = value["assets"]
        .as_array()
        .unwrap()
        .iter()
        .find(|a| a["id"].as_str() == Some(id));
    if let Some(asset) = asset {
        install::ensure_exclusive_owned(asset, id, paths)?;
        let reference = parse_reference(asset)?;
        saved.remaining_except(paths, id, reference.as_ref().map(|r| r.generation.as_str()))
    } else {
        saved.remaining_bytes(paths, id)
    }
}
