//! Validate the exact catalog, selection, resource and recovery snapshot set.
use super::*;
use crate::macos_live_lockscreen::catalog;

pub(super) fn validate_snapshots(paths: &Paths, dir: &Path, journal: &Journal) -> Result<()> {
    check_directory(paths, dir, journal)?;
    for name in ["before.json", "after.json", "journal.json"] {
        paths.safe_path(&dir.join(name))?;
    }
    let (before, after): (Value, Value) = if journal.manifest_existed {
        (
            catalog::parse(&fs::read(dir.join("before.json"))?)?,
            catalog::parse(&fs::read(dir.join("after.json"))?)?,
        )
    } else {
        ensure!(
            journal.resources.is_empty(),
            "uninstall journal has resources without a catalog"
        );
        return Ok(());
    };
    install::validate_catalog(&before)?;
    install::validate_catalog(&after)?;
    let mut expected = before.clone();
    let mut owned_ids = BTreeSet::new();
    for asset in before["assets"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|a| install::own(a))
    {
        let id = asset["id"].as_str().context("snapshot asset ID missing")?;
        install::canonical_id(id)?;
        install::ensure_owned(asset, id, paths)?;
        owned_ids.insert(id.to_owned());
    }
    let recorded_ids: BTreeSet<String> = journal
        .resources
        .iter()
        .filter(|r| !r.orphan)
        .map(|r| r.id.clone())
        .collect();
    ensure!(
        owned_ids == recorded_ids,
        "uninstall journal does not match owned snapshot assets"
    );
    for resource in journal.resources.iter().filter(|r| r.orphan) {
        ensure!(
            before["assets"]
                .as_array()
                .unwrap()
                .iter()
                .all(|a| a["id"].as_str() != Some(&resource.id)),
            "orphan ID collides with an existing catalog asset"
        );
        // Historical ownership evidence is copied separately and independently
        // validated, so later backup GC never removes the uninstall's proof.
        let proof_path = dir.join(format!("{}-ownership.json", resource.id));
        paths.safe_path(&proof_path)?;
        let proof: Value = serde_json::from_slice(&fs::read(proof_path)?)?;
        install::ensure_owned(&proof, &resource.id, paths)?;
    }
    install::ensure_resources_unshared(
        &before,
        &journal
            .resources
            .iter()
            .map(|r| r.id.clone())
            .collect::<Vec<_>>(),
        paths,
    )?;
    if let Some(category) = before["categories"]
        .as_array()
        .unwrap()
        .iter()
        .find(|c| c["id"].as_str() == Some(install::CATEGORY))
    {
        install::ensure_category_removable(category)?;
    }
    expected["assets"]
        .as_array_mut()
        .unwrap()
        .retain(|asset| !install::own(asset));
    expected["categories"]
        .as_array_mut()
        .unwrap()
        .retain(|category| category["id"].as_str() != Some(install::CATEGORY));
    ensure!(
        expected == after,
        "uninstall snapshot modifies unrelated catalog data"
    );
    Ok(())
}

pub(super) fn check_catalog(
    paths: &Paths,
    dir: &Path,
    journal: &Journal,
    allow_before: bool,
) -> Result<()> {
    if !journal.manifest_existed {
        ensure!(
            !paths.manifest.exists(),
            "catalog appeared during uninstall"
        );
        return Ok(());
    }
    let current = catalog::read(&paths.manifest)?;
    let after = fs::read(dir.join("after.json"))?;
    if journal.phase == Phase::Prepared {
        ensure!(
            current == fs::read(dir.join("before.json"))?,
            "catalog changed after uninstall preparation"
        );
        return Ok(());
    }
    ensure!(
        current == after || (allow_before && current == fs::read(dir.join("before.json"))?),
        "catalog changed outside the uninstall transaction; refusing to overwrite it"
    );
    Ok(())
}

pub(super) fn check_selection(paths: &Paths, dir: &Path, journal: &Journal) -> Result<()> {
    if journal.resources.is_empty() {
        return Ok(());
    }
    let current = selection::load(&paths.selection)?;
    ensure!(
        current.bytes == fs::read(dir.join("selection.plist"))?,
        "wallpaper selection changed during uninstall"
    );
    ensure!(
        journal.resources.iter().all(|r| !current.selected(&r.id)),
        "a Phonto wallpaper is selected; uninstall refused"
    );
    Ok(())
}
