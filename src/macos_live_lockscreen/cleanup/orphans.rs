//! Prove ownership of resources outside the catalog before offering cleanup.
use super::*;

pub(super) fn media_bytes(paths: &Paths, id: &str) -> Result<u64> {
    let mut total: u64 = 0;
    for path in paths.resources(id) {
        paths.safe_path(&path)?;
        if transaction::regular_exists(&path)? {
            total = total
                .checked_add(fs::symlink_metadata(&path)?.len())
                .context("orphan media size overflow")?;
        }
    }
    Ok(total)
}

/// Shared by Storage & Cleanup and complete uninstall. Receipts are the
/// authoritative evidence once present; validated historical snapshots may
/// prove media that predates receipts when their bytes still match.
pub(in crate::macos_live_lockscreen) fn orphan_media(
    paths: &Paths,
    catalog: &Value,
    receipts: &BTreeMap<String, ownership::Receipt>,
) -> Result<Vec<OrphanMedia>> {
    let assets = catalog["assets"]
        .as_array()
        .context("catalog assets missing")?;
    let listed = |id: &str| assets.iter().any(|asset| asset["id"].as_str() == Some(id));
    let owned = |id: &str| {
        assets
            .iter()
            .any(|asset| asset["id"].as_str() == Some(id) && install::own(asset))
    };
    let mut result: BTreeMap<String, OrphanMedia> = BTreeMap::new();
    for (id, receipt) in receipts {
        if owned(id) {
            continue;
        }
        let actual = ownership::current(paths, id)?;
        let existed = [actual.files[0].is_some(), actual.files[1].is_some()];
        if !existed.iter().any(|present| *present) {
            continue;
        }
        let mut problems = Vec::new();
        if ownership::identity_changed(receipt, &actual) {
            problems.push("the files no longer match their ownership record".to_owned());
        }
        if listed(id) {
            problems.push("the ID now belongs to a non-Phonto catalog asset".to_owned());
        }
        result.insert(
            id.clone(),
            OrphanMedia {
                id: id.clone(),
                existed,
                bytes: media_bytes(paths, id)?,
                proof: OrphanProof::Receipt(receipt.clone()),
                problems,
            },
        );
    }
    let historical = historical_resources(paths)?;
    let identity_bound: std::collections::BTreeSet<_> = historical
        .iter()
        .filter(|proof| proof.ownership.is_some())
        .map(|proof| proof.id.clone())
        .collect();
    for transaction::ResourceProof {
        id,
        snapshots,
        ownership: expected,
    } in historical
    {
        if listed(&id) || receipts.contains_key(&id) {
            continue;
        }
        // Once a journal records file identities, an older byte-only snapshot
        // cannot downgrade that evidence for the same asset.
        if expected.is_none() && identity_bound.contains(&id) {
            continue;
        }
        let actual = ownership::current(paths, &id)?;
        let identity_matches = expected
            .as_ref()
            .is_none_or(|receipt| !ownership::identity_changed(receipt, &actual));
        let mut existed = [false; 2];
        let mut proven = identity_matches;
        for (index, path) in paths.resources(&id).iter().enumerate() {
            paths.safe_path(path)?;
            existed[index] = transaction::regular_exists(path)?;
            if existed[index] {
                proven &= match &snapshots[index] {
                    Some(snapshot) => transaction::files_equal(path, snapshot)?,
                    None => false,
                };
            }
        }
        if !existed.iter().any(|present| *present) {
            continue;
        }
        match result.get_mut(&id) {
            Some(orphan) => {
                if proven && !orphan.problems.is_empty() {
                    orphan.problems.clear();
                    orphan.proof = OrphanProof::Snapshots(snapshots, expected);
                }
            }
            None => {
                result.insert(
                    id.clone(),
                    OrphanMedia {
                        bytes: media_bytes(paths, &id)?,
                        id,
                        existed,
                        proof: OrphanProof::Snapshots(snapshots, expected),
                        problems: if proven {
                            Vec::new()
                        } else if !identity_matches {
                            vec![
                                "the files no longer match their transaction's recorded identities"
                                    .to_owned(),
                            ]
                        } else {
                            vec!["the files no longer match a validated backup".to_owned()]
                        },
                    },
                );
            }
        }
    }
    Ok(result.into_values().collect())
}

pub(super) fn append_orphan_preview(
    paths: &Paths,
    catalog: &Value,
    report: &mut MaintenanceReport,
    fingerprint: &mut Vec<u8>,
) -> Result<Vec<OrphanMedia>> {
    let mut orphans = Vec::new();
    match ownership::read(paths) {
        Err(error) => report
            .blockers
            .push(format!("Cannot inspect ownership receipts: {error:#}")),
        Ok(receipts) => {
            // An uninspectable managed path (a symlink, an unreadable
            // backup) retains its orphan and is reported like any other
            // retained entry, without failing the whole preview.
            let found = match orphan_media(paths, catalog, &receipts) {
                Ok(found) => found,
                Err(error) => {
                    report
                        .blockers
                        .push(format!("Cannot inspect orphaned media: {error:#}"));
                    fingerprint.extend_from_slice(b"orphan-scan-failed");
                    Vec::new()
                }
            };
            // Selection is read only when something could be removed, so
            // an ordinary preview never depends on parsing the store.
            let selected = (!found.is_empty()).then(|| selection::load(&paths.selection));
            for mut orphan in found {
                if let Err(error) =
                    install::ensure_orphan_resources_unreferenced(catalog, &orphan.id, paths)
                {
                    orphan.problems.push(format!("{error:#}"));
                }
                match &selected {
                    Some(Ok(store)) if store.selected(&orphan.id) => orphan.problems.push(
                        "the files are still selected as wallpaper or screen saver".to_owned(),
                    ),
                    Some(Err(error)) => orphan.problems.push(format!(
                        "the wallpaper selection cannot be read ({error:#})"
                    )),
                    _ => {}
                }
                fingerprint.extend_from_slice(b"orphan");
                fingerprint.extend_from_slice(orphan.id.as_bytes());
                fingerprint.extend(serde_json::to_vec(&ownership::current(paths, &orphan.id)?)?);
                fingerprint.extend(orphan.problems.join("|").into_bytes());
                report.orphan_bytes = report
                    .orphan_bytes
                    .checked_add(orphan.bytes)
                    .context("orphan size overflow")?;
                let reason = if orphan.problems.is_empty() {
                    report.reclaimable_bytes = report
                        .reclaimable_bytes
                        .checked_add(orphan.bytes)
                        .context("cleanup size overflow")?;
                    None
                } else {
                    report.retained_bytes = report
                        .retained_bytes
                        .checked_add(orphan.bytes)
                        .context("cleanup size overflow")?;
                    let reason = format!(
                        "Retained orphaned media {}: {}.",
                        orphan.id,
                        orphan.problems.join("; ")
                    );
                    report.blockers.push(reason.clone());
                    Some(reason)
                };
                report.items.push(MaintenanceItem {
                    id: orphan.id.clone(),
                    kind: "orphan_media".to_owned(),
                    bytes: orphan.bytes,
                    disposition: if reason.is_none() { "remove" } else { "retain" }.to_owned(),
                    reason,
                });
                if orphan.problems.is_empty() {
                    orphans.push(orphan);
                }
            }
        }
    }
    Ok(orphans)
}
