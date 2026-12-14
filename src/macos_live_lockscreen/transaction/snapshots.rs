//! Catalog snapshot validation shared by admission, rollback and retirement.
use super::*;
use crate::macos_live_lockscreen::catalog;
use crate::macos_live_lockscreen::catalog_compatibility;
use crate::macos_live_lockscreen::durable;
use crate::macos_live_lockscreen::install;

#[allow(clippy::too_many_arguments)]
pub(super) fn validate_transaction_snapshots(
    paths: &Paths,
    operation: Option<Operation>,
    id: &str,
    remove: bool,
    existed: bool,
    before: &[u8],
    after: &[u8],
    catalog_upgrade: Option<UpgradeContext<'_>>,
) -> Result<()> {
    match operation {
        Some(Operation::Rename) => validate_rename_snapshots(paths, id, before, after),
        Some(Operation::Reorder) => validate_reorder_snapshots(paths, id, before, after),
        Some(Operation::Activate) => {
            bail!("activation evidence is required to validate selection snapshots")
        }
        Some(Operation::Repair) => durable::validate_repair(paths, id, before, after),
        Some(Operation::Protect) => durable::validate_protection_change(paths, id, before, after),
        Some(Operation::CatalogUpgrade) => catalog_compatibility::validate_snapshots(
            id,
            before,
            after,
            catalog_upgrade.context("catalog upgrade evidence missing")?,
        ),
        None => validate_resource_snapshots(paths, id, remove, existed, before, after),
    }
}

/// Version 1 imports may replace only their target asset and repair the owned
/// category. This independently checks persisted data, including legacy backups;
/// it never rebuilds a plan using the current catalog or an original video path.
fn validate_resource_snapshots(
    paths: &Paths,
    id: &str,
    remove: bool,
    existed: bool,
    before: &[u8],
    after: &[u8],
) -> Result<()> {
    use install::{canonical_id, ensure_owned};
    use serde_json::Value;
    canonical_id(id)?;
    ensure!(!remove || existed, "deletion journal has no existing asset");
    let mut before: Value = catalog::parse(before)?;
    let mut after: Value = catalog::parse(after)?;
    validate_catalog(&before)?;
    validate_catalog(&after)?;
    for (catalog, expected) in [(&before, existed), (&after, !remove)] {
        let target = catalog["assets"]
            .as_array()
            .unwrap()
            .iter()
            .find(|asset| asset["id"].as_str() == Some(id));
        ensure!(
            target.is_some() == expected,
            "journal operation does not match snapshot asset presence"
        );
        if let Some(asset) = target {
            ensure_owned(asset, id, paths)?;
        }
    }
    validate_resource_categories(&before, &after)?;
    // Preserve all non-target assets, including their unknown fields and relative
    // order. Historical imports appended the target; newer imports insert it
    // after the last owned asset, so its own array position is not prescribed.
    for catalog in [&mut before, &mut after] {
        catalog["assets"]
            .as_array_mut()
            .unwrap()
            .retain(|asset| asset["id"].as_str() != Some(id));
        catalog["categories"]
            .as_array_mut()
            .unwrap()
            .retain(|category| category["id"].as_str() != Some(install::CATEGORY));
    }
    ensure!(
        before == after,
        "resource backup changes unrelated catalog fields or entry order"
    );
    Ok(())
}

/// Known repair fields may be stale or missing in the old owned category. Merge
/// only their canonical new values, retaining every unknown field and nested
/// subcategory. Removing the final owned asset legitimately removes its category.
fn validate_resource_categories(
    before: &serde_json::Value,
    after: &serde_json::Value,
) -> Result<()> {
    use install::{CATEGORY, SUBCATEGORY, own};
    use serde_json::{Value, json};
    let find_category = |catalog: &Value| {
        catalog["categories"]
            .as_array()
            .unwrap()
            .iter()
            .find(|category| category["id"].as_str() == Some(CATEGORY))
            .cloned()
    };
    let original = find_category(before);
    let actual = find_category(after);
    for category in [&original, &actual].into_iter().flatten() {
        ensure!(
            category["localizedNameKey"].as_str() == Some("Phonto"),
            "resource backup has a Phonto category ID collision"
        );
    }
    let representative = after["assets"]
        .as_array()
        .unwrap()
        .iter()
        .find(|asset| own(asset));
    let Some(representative) = representative else {
        ensure!(
            actual.is_none(),
            "resource backup leaves an empty Phonto category"
        );
        return Ok(());
    };
    let id = representative["id"]
        .as_str()
        .context("representative has no ID")?;
    let preview = representative["previewImage"]
        .as_str()
        .filter(|value| !value.is_empty())
        .context("representative has no preview")?;
    let mut expected = original.unwrap_or_else(|| json!({}));
    let mut subcategories = match expected.get("subcategories") {
        Some(value) => value
            .as_array()
            .context("Phonto subcategories are not an array")?
            .clone(),
        None => Vec::new(),
    };
    ensure!(
        subcategories
            .iter()
            .filter(|c| c["id"].as_str() == Some(SUBCATEGORY))
            .count()
            <= 1,
        "duplicate Phonto subcategory in resource backup"
    );
    let sub_index = subcategories
        .iter()
        .position(|c| c["id"].as_str() == Some(SUBCATEGORY));
    let mut subcategory = sub_index
        .map(|i| subcategories[i].clone())
        .unwrap_or_else(|| json!({}));
    if sub_index.is_some() {
        ensure!(
            subcategory["localizedNameKey"].as_str() == Some("Phonto"),
            "resource backup has a Phonto subcategory ID collision"
        );
    }
    for (target, fields) in [
        (
            &mut subcategory,
            json!({"id":SUBCATEGORY,"representativeAssetID":id,"previewImage":preview,"localizedDescriptionKey":"Phonto","localizedNameKey":"Phonto","preferredOrder":0}),
        ),
        (
            &mut expected,
            json!({"id":CATEGORY,"representativeAssetID":id,"previewImage":preview,"localizedDescriptionKey":"Phonto","localizedNameKey":"Phonto","preferredOrder":-1}),
        ),
    ] {
        target
            .as_object_mut()
            .context("Phonto category is not an object")?
            .extend(fields.as_object().unwrap().clone());
    }
    if let Some(index) = sub_index {
        subcategories[index] = subcategory;
    } else {
        subcategories.push(subcategory);
    }
    expected["subcategories"] = Value::Array(subcategories);
    ensure!(
        actual.as_ref() == Some(&expected),
        "resource backup changes unrelated Phonto category fields or subcategories"
    );
    Ok(())
}

/// Independently restrict saved reorder snapshots before committing or restoring.
/// Assets are compared by ID; their allowed positions are the original owned slots.
fn validate_reorder_snapshots(paths: &Paths, id: &str, before: &[u8], after: &[u8]) -> Result<()> {
    use install::{CATEGORY, SUBCATEGORY, canonical_id, ensure_owned, own};
    use serde_json::Value;
    ensure!(
        id == CATEGORY,
        "reorder journal must target the Phonto category"
    );
    let mut before: Value = catalog::parse(before)?;
    let mut after: Value = catalog::parse(after)?;
    validate_catalog(&before)?;
    validate_catalog(&after)?;
    let original = before["assets"].as_array().unwrap();
    let reordered = after["assets"].as_array().unwrap();
    ensure!(
        original.len() == reordered.len(),
        "reorder changed the asset count"
    );
    let mut originals = std::collections::HashMap::new();
    for asset in original.iter().filter(|asset| own(asset)) {
        let id = asset["id"].as_str().unwrap();
        canonical_id(id)?;
        ensure_owned(asset, id, paths)?;
        let mut comparable = asset.clone();
        comparable.as_object_mut().unwrap().remove("preferredOrder");
        originals.insert(id, comparable);
    }
    let mut rank = 0i64;
    for (left, right) in original.iter().zip(reordered) {
        ensure!(
            own(left) == own(right),
            "reorder moved a non-Phonto asset slot"
        );
        if !own(right) {
            ensure!(left == right, "reorder changed a non-Phonto asset");
            continue;
        }
        let id = right["id"].as_str().unwrap();
        canonical_id(id)?;
        ensure_owned(right, id, paths)?;
        ensure!(
            right["preferredOrder"].as_i64() == Some(rank),
            "reorder has nonsequential preferredOrder"
        );
        rank = rank.checked_add(1).context("reorder rank overflow")?;
        let mut comparable = right.clone();
        comparable.as_object_mut().unwrap().remove("preferredOrder");
        ensure!(
            originals.remove(id).as_ref() == Some(&comparable),
            "reorder changed owned asset fields or IDs"
        );
    }
    ensure!(
        rank > 0 && originals.is_empty(),
        "reorder changed the owned asset set"
    );
    let representative = reordered.iter().find(|asset| own(asset)).unwrap().clone();
    // Remove only the explicitly permitted representative fields, retaining all
    // nested unknown data and other subcategories in both snapshots.
    for (catalog, require_representative) in [(&mut before, false), (&mut after, true)] {
        let category = catalog["categories"]
            .as_array_mut()
            .unwrap()
            .iter_mut()
            .find(|category| category["id"].as_str() == Some(CATEGORY))
            .context("reorder category missing")?;
        ensure!(
            category["localizedNameKey"].as_str() == Some("Phonto"),
            "reorder category ID collision"
        );
        if require_representative {
            ensure!(
                category["representativeAssetID"] == representative["id"]
                    && category["previewImage"] == representative["previewImage"],
                "reorder category representative is not its first owned asset"
            );
        }
        category
            .as_object_mut()
            .unwrap()
            .remove("representativeAssetID");
        category.as_object_mut().unwrap().remove("previewImage");
        let subcategories = category["subcategories"]
            .as_array_mut()
            .context("reorder subcategories missing")?;
        ensure!(
            subcategories
                .iter()
                .filter(|category| category["id"].as_str() == Some(SUBCATEGORY))
                .count()
                == 1,
            "reorder subcategory missing or duplicated"
        );
        let subcategory = subcategories
            .iter_mut()
            .find(|category| category["id"].as_str() == Some(SUBCATEGORY))
            .unwrap();
        ensure!(
            subcategory["localizedNameKey"].as_str() == Some("Phonto"),
            "reorder subcategory ID collision"
        );
        if require_representative {
            ensure!(
                subcategory["representativeAssetID"] == representative["id"]
                    && subcategory["previewImage"] == representative["previewImage"],
                "reorder subcategory representative is not its first owned asset"
            );
        }
        subcategory
            .as_object_mut()
            .unwrap()
            .remove("representativeAssetID");
        subcategory.as_object_mut().unwrap().remove("previewImage");
        catalog.as_object_mut().unwrap().remove("assets");
    }
    ensure!(before == after, "reorder changed unrelated catalog fields");
    Ok(())
}

/// A rename backup can only reverse the two display-name fields. Validate
/// persisted snapshots before recovery too, without reading any video data.
fn validate_rename_snapshots(paths: &Paths, id: &str, before: &[u8], after: &[u8]) -> Result<()> {
    let mut before: serde_json::Value = catalog::parse(before)?;
    let mut after: serde_json::Value = catalog::parse(after)?;
    for catalog in [&mut before, &mut after] {
        validate_catalog(catalog)?;
        let asset = catalog["assets"]
            .as_array_mut()
            .unwrap()
            .iter_mut()
            .find(|asset| asset["id"].as_str() == Some(id))
            .context("rename snapshot is missing its existing asset")?;
        install::ensure_owned(asset, id, paths)?;
        let object = asset
            .as_object_mut()
            .context("rename asset is not an object")?;
        object.remove("accessibilityLabel");
        object.remove("localizedNameKey");
    }
    ensure!(
        before == after,
        "rename backup changes more than display-name fields"
    );
    Ok(())
}
