//! Revalidate ownership before moving or removing any retained entry.
use super::*;

/// Every check from the preview is repeated under the operation lock before
/// the first unlink: no catalog entry or reference, not selected, unchanged
/// presence, and proof that still matches. Each unlink also rechecks the
/// identity of that resource. Media are unlinked, never opened for writing.
pub(super) fn discard_orphan(paths: &Paths, orphan: &OrphanMedia) -> Result<()> {
    install::canonical_id(&orphan.id)?;
    // An unfinished transaction owns the recovery of its media; nothing that
    // could still be restored is unlinked as an orphan.
    transaction::preview_ready(paths)?;
    match crate::macos_live_lockscreen::catalog::read(&paths.manifest) {
        Ok(bytes) => {
            let catalog: Value = crate::macos_live_lockscreen::catalog::parse(&bytes)?;
            install::validate_catalog(&catalog)?;
            ensure!(
                catalog["assets"]
                    .as_array()
                    .unwrap()
                    .iter()
                    .all(|asset| asset["id"].as_str() != Some(&orphan.id)),
                "the catalog lists this ID again; inspect again"
            );
            install::ensure_orphan_resources_unreferenced(&catalog, &orphan.id, paths)?;
        }
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
        Err(error) => return Err(error.into()),
    }
    selection::ensure_not_selected(&paths.selection, &orphan.id)?;
    let actual = ownership::current(paths, &orphan.id)?;
    ensure!(
        [actual.files[0].is_some(), actual.files[1].is_some()] == orphan.existed,
        "orphan media presence changed; inspect again"
    );
    let resources = paths.resources(&orphan.id);
    match &orphan.proof {
        OrphanProof::Receipt(receipt) => ownership::verify(receipt, &actual)?,
        OrphanProof::Snapshots(snapshots, expected) => {
            if let Some(expected) = expected {
                ownership::verify(expected, &actual)?;
            }
            for (index, path) in resources.iter().enumerate() {
                if orphan.existed[index] {
                    let snapshot = snapshots[index]
                        .as_ref()
                        .context("orphan proof is missing")?;
                    ensure!(
                        transaction::files_equal(path, snapshot)?,
                        "orphan media changed since the preview; inspect again"
                    );
                }
            }
            // Keep durable identity proof if only part of the media can be
            // removed. Recording also rechecks the identities captured before
            // the snapshot comparisons and refuses conflicting receipts.
            ownership::record_proven(paths, &orphan.id, actual.clone(), false)?;
        }
    }
    for (path, expected) in resources.iter().zip(&actual.files) {
        discard_orphan_resource(paths, path, expected)?;
    }
    ownership::forget_absent(paths, &orphan.id)
}

pub(super) fn discard_orphan_resource(
    paths: &Paths,
    path: &Path,
    expected: &Option<ownership::Stamp>,
) -> Result<()> {
    paths.safe_path(path)?;
    let actual = ownership::stamp(path)?;
    ensure!(
        actual.is_none() || ownership::same_stamp(&actual, expected),
        "orphan media identity changed before removal; inspect again"
    );
    transaction::remove_regular(path)
}

fn discard_retry(paths: &Paths, candidate: &Candidate) -> Result<()> {
    if candidate.kind == "durable_generation" {
        ensure_generation_unreferenced(paths, candidate)?;
    }
    let current = inspect_retry(paths, &candidate.id, &candidate.path)?;
    ensure!(
        same_stamps(&current.stamps, &candidate.stamps),
        "cleanup contents changed; inspect again"
    );
    for item in current
        .stamps
        .iter()
        .filter(|s| !s.directory && s.name != RECORD)
    {
        let path = candidate.path.join(&item.name);
        paths.safe_path(&path)?;
        let now = fs::symlink_metadata(&path)?;
        ensure!(
            now.is_file() && Stamp::from_metadata(item.name.clone(), &now).same_identity(item),
            "cleanup file changed before removal"
        );
        transaction::remove_regular(&path)?;
    }
    let mut directories: Vec<_> = current
        .stamps
        .iter()
        .filter(|s| s.directory && !s.name.is_empty())
        .collect();
    directories.sort_by_key(|s| std::cmp::Reverse(s.name.len()));
    for item in directories {
        let path = candidate.path.join(&item.name);
        paths.safe_path(&path)?;
        let now = fs::symlink_metadata(&path)?;
        ensure!(
            now.is_dir() && Stamp::from_metadata(item.name.clone(), &now).matches_original(item),
            "cleanup directory changed before removal"
        );
        fs::remove_dir(&path)?;
        transaction::sync_parent(&path)?;
    }
    let remaining = stamps(paths, &candidate.path)?;
    ensure!(
        remaining
            .first()
            .zip(current.stamps.first())
            .is_some_and(|(root, original)| root.matches_original(original)),
        "cleanup root changed before removal"
    );
    ensure!(
        remaining
            .iter()
            .all(|s| s.name.is_empty() || (!s.directory && s.name == RECORD)),
        "unexpected file appeared during cleanup"
    );
    transaction::remove_regular(&candidate.path.join(RECORD))?;
    fs::remove_dir(&candidate.path)?;
    transaction::sync_parent(&candidate.path)?;
    Ok(())
}

pub(super) fn prepare_ownership(paths: &Paths, candidate: &Candidate) -> Result<()> {
    ensure!(
        same_stamps(&stamps(paths, &candidate.path)?, &candidate.stamps),
        "cleanup entry changed; inspect again"
    );
    if candidate.kind == "durable_generation" {
        ensure_generation_unreferenced(paths, candidate)?;
    }
    let record_path = candidate.path.join(RECORD);
    paths.safe_path(&record_path)?;
    if candidate.kind == "transaction" && !record_path.try_exists()? {
        // Persist surviving resource ownership before discarding the snapshots
        // that prove it. A retry already completed this step before its record.
        transaction::preserve_ownership(paths, &candidate.id)?;
    }
    Ok(())
}

pub(super) fn discard(paths: &Paths, candidate: &Candidate) -> Result<()> {
    if candidate.retry {
        return discard_retry(paths, candidate);
    }
    prepare_ownership(paths, candidate)?;
    let record_path = candidate.path.join(RECORD);
    let record = Record {
        version: 2,
        id: candidate.id.clone(),
        kind: candidate.kind.clone(),
        root: candidate
            .stamps
            .first()
            .context("cleanup root was not inspected")?
            .clone(),
        entries: candidate
            .stamps
            .iter()
            .filter(|s| !s.name.is_empty() && s.name != RECORD)
            .cloned()
            .collect(),
        owner_id: candidate.owner_id.clone(),
    };
    transaction::atomic_bytes(&record_path, &serde_json::to_vec_pretty(&record)?)?;
    if candidate.kind == "transaction" {
        transaction::cleanup_detach_latest(paths, &candidate.id)?;
    }
    let gc = paths.state.join("cleanup");
    paths.safe_path(&gc)?;
    transaction::private_directories(&gc)?;
    transaction::sync_parent(&gc)?;
    let target = gc.join(&candidate.id);
    paths.safe_path(&target)?;
    ensure!(!target.try_exists()?, "cleanup destination already exists");
    paths.safe_path(&candidate.path)?;
    let source_meta = fs::symlink_metadata(&candidate.path)?;
    let expected_root = candidate
        .stamps
        .first()
        .context("cleanup root was not inspected")?;
    ensure!(
        source_meta.is_dir()
            && Stamp::from_metadata(String::new(), &source_meta).matches_original(expected_root),
        "cleanup directory was replaced"
    );
    let prepared = stamps(paths, &candidate.path)?;
    ensure!(
        same_stamps(
            prepared
                .iter()
                .filter(|s| !s.name.is_empty() && s.name != RECORD),
            candidate
                .stamps
                .iter()
                .filter(|s| !s.name.is_empty() && s.name != RECORD)
        ),
        "cleanup files changed while finalization was prepared"
    );
    fs::rename(&candidate.path, &target)?;
    transaction::sync_parent(&candidate.path)?;
    transaction::sync_parent(&target)?;
    let retry = inspect_retry(paths, &candidate.id, &target)?;
    ensure!(
        retry.stamps.len() == prepared.len()
            && retry
                .stamps
                .iter()
                .zip(&prepared)
                .all(|(current, original)| current.matches_original(original)),
        "cleanup files changed while the directory was moved"
    );
    discard_retry(paths, &retry)
}
