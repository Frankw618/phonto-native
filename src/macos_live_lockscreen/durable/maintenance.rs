//! Batch review, change detection and per-item protection or repair.
use super::*;
use crate::macos_live_lockscreen::catalog;
use crate::macos_live_lockscreen::cleanup;
use crate::macos_live_lockscreen::protocol;

fn selected_assets(value: &Value, ids: &[String]) -> Result<Vec<Value>> {
    let assets = value["assets"]
        .as_array()
        .context("catalog assets missing")?;
    if ids.is_empty() {
        return Ok(assets.iter().filter(|a| install::own(a)).cloned().collect());
    }
    let mut seen = BTreeSet::new();
    ids.iter()
        .map(|id| {
            install::canonical_id(id)?;
            ensure!(seen.insert(id), "duplicate resource maintenance target");
            assets
                .iter()
                .find(|a| a["id"].as_str() == Some(id) && install::own(a))
                .cloned()
                .context("resource target is not an owned wallpaper")
        })
        .collect()
}
pub(in crate::macos_live_lockscreen) fn preview(paths: &Paths, ids: &[String]) -> Result<Report> {
    Ok(prepare(paths, ids)?.report)
}
struct ReviewedMaintenance {
    report: Report,
    catalog: Vec<u8>,
    resources: std::collections::BTreeMap<String, Value>,
}

fn prepare(paths: &Paths, ids: &[String]) -> Result<ReviewedMaintenance> {
    transaction::preview_ready(paths)?;
    let (bytes, value) = catalog(paths)?;
    let assets = selected_assets(&value, ids)?;
    let checks = install::LibraryResourceChecks::new(&value, paths);
    let mut report = Report::default();
    let mut evidence = Vec::new();
    let mut expected = std::collections::BTreeMap::new();
    for asset in assets {
        let id = asset["id"].as_str().context("missing owned id")?.to_owned();
        let name = asset["accessibilityLabel"]
            .as_str()
            .or_else(|| asset["localizedNameKey"].as_str())
            .unwrap_or(&id)
            .to_owned();
        let item = (|| -> Result<Item> {
            install::ensure_exclusive_owned(&asset, &id, paths)?;
            checks.ensure_unshared(&id)?;
            ownership::verify_existing(paths, &id)?;
            let current = paths
                .resources(&id)
                .iter()
                .map(|p| metadata(paths, p))
                .collect::<Result<Vec<_>>>()?;
            let masters = inspect_masters(paths, &id, true)?;
            let state =
                json!({"current":current,"durable":snapshot_masters(paths, &id, &masters)?});
            evidence.push(json!({"id":id,"state":state}));
            expected.insert(id.clone(), state);
            let (action, work, protected) = if let Some(reference) = parse_reference(&asset)? {
                let master = masters
                    .iter()
                    .find(|master| master.record.generation == reference.generation)
                    .context("referenced durable generation is missing")?;
                let mut work = 0_u64;
                for (i, existing) in current.iter().enumerate() {
                    if existing.is_none() {
                        work = work
                            .checked_add(master.record.files[i].identity.bytes)
                            .context("resource size overflow")?;
                    } else {
                        ensure!(
                            digest(paths, &paths.resources(&id)[i])?
                                == master.record.files[i].sha256,
                            "managed resource differs from durable master"
                        );
                    }
                }
                evidence.push(serde_json::to_value(&master.record)?);
                let durable_bytes = if work == 0 {
                    masters.iter().try_fold(0_u64, |n, master| {
                        n.checked_add(master.bytes()?)
                            .context("durable total overflow")
                    })?
                } else {
                    master.bytes()?
                };
                (
                    if work > 0 { "repair" } else { "none" },
                    work,
                    durable_bytes,
                )
            } else if current.iter().all(Option::is_some) {
                media::verify_mov(&paths.resources(&id)[0])?;
                media::verify_png(&paths.resources(&id)[1])?;
                let total = current.iter().flatten().try_fold(0_u64, |n, p| {
                    n.checked_add(p.bytes).context("resource size overflow")
                })?;
                ("protect", total, total)
            } else {
                ("unavailable", 0, 0)
            };
            report.durable_bytes = report
                .durable_bytes
                .checked_add(protected)
                .context("durable total overflow")?;
            Ok(Item {
                id: id.clone(),
                name: name.clone(),
                action: action.into(),
                bytes: work,
                reason: (action == "unavailable").then(|| {
                    "No complete managed pair or validated durable copy is available.".into()
                }),
            })
        })()
        .unwrap_or_else(|e| Item {
            id: id.clone(),
            name,
            action: "blocked".into(),
            bytes: 0,
            reason: Some(format!("{e:#}")),
        });
        match item.action.as_str() {
            "protect" => report.protect_count += 1,
            "repair" => report.repair_count += 1,
            "unavailable" => report.unavailable_count += 1,
            "blocked" => report.blocked_count += 1,
            _ => {}
        }
        report.items.push(item);
    }
    report.plan_token = Uuid::new_v5(&Uuid::NAMESPACE_OID, &serde_json::to_vec(&json!({"operation":"resources-v1","catalog":bytes,"ids":ids,"evidence":evidence,"report":report,"ownership":ownership::read(paths)?}))?).to_string();
    Ok(ReviewedMaintenance {
        report,
        catalog: bytes,
        resources: expected,
    })
}

pub(in crate::macos_live_lockscreen) fn apply(
    paths: &Paths,
    ids: &[String],
    token: &str,
) -> Result<(MaintenanceStatus, Report)> {
    apply_checked(paths, ids, token, |_| Ok(()))
}
pub(in crate::macos_live_lockscreen) fn apply_checked<F>(
    paths: &Paths,
    ids: &[String],
    token: &str,
    mut after_item: F,
) -> Result<(MaintenanceStatus, Report)>
where
    F: FnMut(&str) -> Result<()>,
{
    let _lock = transaction::Lock::acquire(paths)?;
    let review = prepare(paths, ids)?;
    apply_reviewed(paths, review, token, &mut after_item)
}

// Keep the exact bytes used by the confirmation token, including while large
// media are hashed. Only our own successful commits may advance this baseline.
fn apply_reviewed(
    paths: &Paths,
    review: ReviewedMaintenance,
    token: &str,
    after_item: &mut impl FnMut(&str) -> Result<()>,
) -> Result<(MaintenanceStatus, Report)> {
    let ReviewedMaintenance {
        mut report,
        catalog: mut expected,
        resources: reviewed,
    } = review;
    changed(
        report.plan_token == token,
        "Resource maintenance changed since preview; review a new plan.",
    )?;
    if report.blocked_count != 0 {
        return Err(protocol::failure(
            protocol::ErrorCode::UnsafeEntry,
            "Resource maintenance is blocked; inspect the affected wallpapers.",
        ));
    }
    let result = (|| -> Result<()> {
        for item in &report.items {
            if !matches!(item.action.as_str(), "protect" | "repair") {
                continue;
            }
            changed(
                catalog::read(&paths.manifest)? == expected,
                "Catalog changed during resource maintenance.",
            )?;
            let current = paths
                .resources(&item.id)
                .iter()
                .map(|p| metadata(paths, p))
                .collect::<Result<Vec<_>>>()?;
            let masters = inspect_masters(paths, &item.id, false)?;
            let current =
                json!({"current":current,"durable":snapshot_masters(paths,&item.id,&masters)?});
            changed(
                reviewed.get(&item.id) == Some(&current),
                "Resources changed during resource maintenance; review a new plan.",
            )?;
            let mut plan = Plan {
                id: item.id.clone(),
                remove: false,
                before: expected.clone(),
                after: expected.clone(),
                selected_store: None,
                existed: true,
            };
            let backup = if item.action == "protect" {
                let reference = prepare_import(&mut plan)?;
                transaction::execute_protection_locked(paths, &plan, |_| {
                    publish(paths, &item.id, &reference, &paths.resources(&item.id))
                })?
            } else {
                transaction::execute_repair_locked(paths, &plan, |stage| {
                    let (_, live_catalog) = catalog(paths)?;
                    let asset = live_catalog["assets"]
                        .as_array()
                        .unwrap()
                        .iter()
                        .find(|a| a["id"] == item.id)
                        .context("repair target disappeared")?;
                    let reference =
                        parse_reference(asset)?.context("repair master reference missing")?;
                    // prepare() just verified every digest under the writer lock.
                    // Reuse that evidence only for unchanged identities, and verify
                    // each copied file against its independent master hash.
                    let master = masters
                        .iter()
                        .find(|m| m.record.generation == reference.generation)
                        .context("reviewed generation disappeared")?;
                    for (i, name) in ["new-video.mov", "new-thumbnail.png"].iter().enumerate() {
                        if !current["current"][i].is_null() {
                            continue;
                        }
                        let file = stage.join(name);
                        transaction::atomic_copy(&master.directory.join(NAMES[i]), &file)?;
                        ensure!(
                            digest(paths, &file)? == master.record.files[i].sha256,
                            "staged repair does not match the verified master"
                        );
                    }
                    let observed = paths
                        .resources(&item.id)
                        .iter()
                        .map(|p| metadata(paths, p))
                        .collect::<Result<Vec<_>>>()?;
                    let snapshot = snapshot_masters(
                        paths,
                        &item.id,
                        &inspect_masters(paths, &item.id, false)?,
                    )?;
                    changed(
                        json!({"current":observed,"durable":snapshot}) == current,
                        "Resources changed during repair staging.",
                    )?;
                    Ok(())
                })?
            };
            report.completed_count += 1;
            expected = plan.after;
            after_item(&item.id)?;
            ensure!(
                !cleanup::outcome(paths, &backup).pending,
                "Resources were committed, but transaction cleanup still needs attention."
            );
        }
        changed(
            catalog::read(&paths.manifest)? == expected,
            "Catalog changed after resource maintenance.",
        )?;
        Ok(())
    })();
    if let Err(error) = result {
        if report.completed_count == 0 {
            return Err(error);
        }
        report.failure = Some(format!("{error:#}"));
        return Ok((MaintenanceStatus::Partial, report));
    }
    let status = if report.protect_count + report.repair_count == 0 {
        MaintenanceStatus::Unchanged
    } else {
        MaintenanceStatus::Completed
    };
    Ok((status, report))
}
fn changed(condition: bool, message: &str) -> Result<()> {
    if condition {
        Ok(())
    } else {
        Err(protocol::failure(
            protocol::ErrorCode::CatalogChanged,
            message,
        ))
    }
}

#[cfg(test)]
pub(in crate::macos_live_lockscreen) fn apply_after_inspection_fixture(
    paths: &Paths,
    token: &str,
    during_review: impl FnOnce(),
) -> Result<(MaintenanceStatus, Report)> {
    let _lock = transaction::Lock::acquire(paths)?;
    let review = prepare(paths, &[])?;
    during_review();
    apply_reviewed(paths, review, token, &mut |_| Ok(()))
}
