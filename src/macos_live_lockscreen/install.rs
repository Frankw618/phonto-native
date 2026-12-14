//! Native aerial imports. We edit only our own JSON objects and let Apple's
//! WallpaperAerialsExtension play the resulting files after this command exits.
use super::{media, selection};
use anyhow::{Context, Result, ensure};
use serde_json::{Value, json};
use std::{
    fs,
    path::{Path, PathBuf},
    process::Command,
};
use uuid::Uuid;

const NAMESPACE: Uuid = Uuid::from_bytes([
    0x70, 0x68, 0x6f, 0x6e, 0x74, 0x6f, 0x77, 0x70, 0x70, 0x72, 0x6f, 0x6a, 0x65, 0x63, 0x74, 0x21,
]);
pub(super) const CATEGORY: &str = "8C75F1C2-7E7E-4B5C-9C5C-50484F4E544F";
pub(super) const SUBCATEGORY: &str = "8C75F1C2-7E7E-4B5C-9C5C-535542434154";

#[derive(Clone)]
pub(super) struct Paths {
    pub home: PathBuf,
    pub manifest: PathBuf,
    pub videos: PathBuf,
    pub thumbnails: PathBuf,
    pub selection: PathBuf,
    pub state: PathBuf,
    /// Explicit fixture inputs by default; current_paths installs live sources.
    pub system_manifest: PathBuf,
    /// None reads effective CFPreferences; Some reads an isolated JSON fixture.
    pub catalog_preferences: Option<PathBuf>,
}
impl Paths {
    pub fn new(home: PathBuf) -> Self {
        let aerials = home.join("Library/Application Support/com.apple.wallpaper/aerials");
        Self {
            manifest: aerials.join("manifest/entries.json"),
            videos: aerials.join("videos"),
            thumbnails: aerials.join("thumbnails"),
            selection: home
                .join("Library/Application Support/com.apple.wallpaper/Store/Index.plist"),
            state: home.join("Library/Application Support/Phonto"),
            system_manifest: home.join("system-manifest.json"),
            catalog_preferences: Some(home.join("catalog-preferences.json")),
            home,
        }
    }
    pub fn resources(&self, id: &str) -> [PathBuf; 2] {
        [
            self.videos.join(format!("{id}.mov")),
            self.thumbnails.join(format!("{id}.png")),
        ]
    }
    pub fn safe_path(&self, path: &Path) -> Result<()> {
        ensure!(
            path.starts_with(&self.home),
            "path is outside the configured home"
        );
        for ancestor in path.ancestors() {
            if ancestor == self.home {
                break;
            }
            match fs::symlink_metadata(ancestor) {
                Ok(meta) => ensure!(
                    !meta.file_type().is_symlink(),
                    "refusing symlink: {}",
                    ancestor.display()
                ),
                Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
                Err(e) => {
                    return Err(e).with_context(|| format!("inspecting {}", ancestor.display()));
                }
            }
        }
        Ok(())
    }
    pub fn check(&self) -> Result<()> {
        for p in [
            &self.manifest,
            &self.videos,
            &self.thumbnails,
            &self.selection,
            &self.state,
        ] {
            self.safe_path(p)?;
        }
        Ok(())
    }
}

pub(super) struct Plan {
    pub id: String,
    pub remove: bool,
    pub before: Vec<u8>,
    pub after: Vec<u8>,
    pub selected_store: Option<Vec<u8>>,
    pub existed: bool,
}

pub(super) fn current_paths() -> Result<Paths> {
    let mut paths = Paths::new(PathBuf::from(
        std::env::var_os("HOME").context("HOME is not set")?,
    ));
    paths.system_manifest = PathBuf::from(
        "/System/Library/ExtensionKit/Extensions/WallpaperAerialsExtension.appex/Contents/Resources/entries.json",
    );
    paths.catalog_preferences = None;
    Ok(paths)
}
pub(super) fn source_path(path: PathBuf, missing_ok: bool) -> Result<PathBuf> {
    if missing_ok {
        path.canonicalize()
            .or_else(|_| std::path::absolute(&path))
            .context("resolving original source path")
    } else {
        let path = path.canonicalize().context("source video does not exist")?;
        ensure!(path.is_file(), "source video is not a regular file");
        Ok(path)
    }
}
pub(super) fn asset_id(source: &Path) -> String {
    Uuid::new_v5(&NAMESPACE, source.to_string_lossy().as_bytes())
        .hyphenated()
        .to_string()
        .to_uppercase()
}

#[cfg(test)]
pub(super) fn make_plan(
    paths: &Paths,
    source: &Path,
    name: Option<&str>,
    remove: bool,
) -> Result<Plan> {
    let display = name.map(str::to_owned).unwrap_or_else(|| {
        source
            .file_stem()
            .unwrap_or_default()
            .to_string_lossy()
            .into_owned()
    });
    make_catalog_plan(paths, &asset_id(source), Some(&display), remove)
}

pub(super) fn canonical_id(id: &str) -> Result<()> {
    if Uuid::parse_str(id).is_ok_and(|value| value.hyphenated().to_string().to_uppercase() == id) {
        return Ok(());
    }
    Err(super::protocol::failure_detailed(
        super::protocol::ErrorCode::InvalidInput,
        "asset ID must be canonical uppercase UUID",
        super::protocol::UserDetail::new(
            "backend.detail.invalid_asset_id",
            "The wallpaper ID is invalid. Refresh the wallpaper library and try again.",
        ),
    ))
}

pub(super) fn make_catalog_plan(
    paths: &Paths,
    id: &str,
    name: Option<&str>,
    remove: bool,
) -> Result<Plan> {
    canonical_id(id)?;
    paths.check()?;
    let id = id.to_owned();
    let before = super::catalog::read(&paths.manifest)
        .context("cannot read initialized Apple aerials manifest")?;
    let mut catalog: Value =
        super::catalog::parse(&before).context("invalid Apple aerials manifest")?;
    validate_catalog(&catalog)?;
    let existing = catalog["assets"]
        .as_array()
        .unwrap()
        .iter()
        .find(|v| v["id"].as_str() == Some(&id))
        .cloned();
    let existed = existing.is_some();
    if let Some(asset) = &existing {
        ensure_owned(asset, &id, paths)?;
    }
    super::ownership::verify_existing(paths, &id)?;
    if remove {
        super::durable::snapshot(paths, &id)?;
    }
    if existed && !remove {
        ensure_media_changes_unshared(&catalog, std::slice::from_ref(&id), paths, false)?;
    }
    for p in paths.resources(&id) {
        paths.safe_path(&p)?;
        if let Ok(meta) = fs::symlink_metadata(&p) {
            if !existed {
                return Err(unlisted_target_failure(paths, &catalog, &id, &p));
            }
            ensure!(
                meta.is_file(),
                "existing target is not an owned Phonto resource: {}",
                p.display()
            );
        }
    }
    let selected_store = if remove {
        if !existed {
            return Err(super::protocol::failure(
                crate::macos_live_lockscreen::protocol::ErrorCode::NotFound,
                "this Phonto entry is not installed",
            ));
        }
        Some(selection::ensure_not_selected(&paths.selection, &id)?)
    } else {
        None
    };
    if remove {
        ensure_resources_unshared(&catalog, std::slice::from_ref(&id), paths)?;
        catalog["assets"]
            .as_array_mut()
            .unwrap()
            .retain(|v| v["id"].as_str() != Some(&id));
    } else {
        let display = name
            .context("new wallpaper entry requires a name")?
            .to_owned();
        ensure!(
            !display.trim().is_empty(),
            "wallpaper name must not be empty"
        );
        let mut asset = existing.unwrap_or_else(|| json!({}));
        let files = paths.resources(&id);
        merge(
            &mut asset,
            json!({"id":id,"categories":[CATEGORY],"subcategories":[SUBCATEGORY],"previewImage":file_url(&files[1]),"accessibilityLabel":display,"localizedNameKey":display,"includeInShuffle":false,"pointsOfInterest":{},"shotID":format!("PHONTO_{}",&id[..8]),"showInTopLevel":true,"url-4K-SDR-240FPS":file_url(&files[0])}),
        )?;
        let assets = catalog["assets"].as_array_mut().unwrap();
        if let Some(index) = assets.iter().position(|v| v["id"].as_str() == Some(&id)) {
            assets[index] = asset;
        } else {
            let order = assets
                .iter()
                .filter(|a| own(a))
                .filter_map(|a| a["preferredOrder"].as_i64())
                .fold(-1, i64::max)
                .checked_add(1)
                .context("Phonto preferredOrder has no remaining integer value")?;
            asset["preferredOrder"] = json!(order);
            let index = assets.iter().rposition(own).map_or(assets.len(), |i| i + 1);
            assets.insert(index, asset);
        }
    }
    repair_category(&mut catalog)?;
    validate_catalog(&catalog)?;
    let after = serde_json::to_vec_pretty(&catalog)?;
    Ok(Plan {
        id,
        remove,
        before,
        after,
        selected_store,
        existed,
    })
}

/// A file already sits at the managed path of an entry the catalog does not
/// list. When Phonto can prove it produced that file, the next step is Storage
/// & Cleanup; otherwise the file is somebody else's and import stays refused.
fn unlisted_target_failure(
    paths: &Paths,
    catalog: &Value,
    id: &str,
    target: &Path,
) -> anyhow::Error {
    use super::protocol::{ErrorCode, UserDetail, failure_detailed};
    let proven = super::ownership::read(paths)
        .and_then(|receipts| super::cleanup::orphan_media(paths, catalog, &receipts))
        .is_ok_and(|orphans| {
            orphans
                .iter()
                .any(|orphan| orphan.id == id && orphan.problems.is_empty())
        });
    if proven {
        failure_detailed(
            ErrorCode::UnsafeEntry,
            format!(
                "a previous Phonto copy of this edit remains at {} but the catalog no longer lists it",
                target.display()
            ),
            UserDetail::new(
                "backend.detail.orphan_media_present",
                "A previous Phonto copy of this video still exists on disk, but the system catalog no longer lists it. Open Storage and Cleanup to remove the orphaned files, then import again.",
            ),
        )
    } else {
        failure_detailed(
            ErrorCode::UnsafeEntry,
            format!(
                "existing target is not an owned Phonto resource: {}",
                target.display()
            ),
            UserDetail::new(
                "backend.detail.unowned_target_exists",
                "A file already exists where this wallpaper would be stored, and Phonto cannot confirm that it created the file. It was left untouched; inspect the managed wallpaper folder before importing again.",
            ),
        )
    }
}

/// Import annotations are committed in the same catalog transaction as the asset.
pub(super) fn make_processed_catalog_plan(
    paths: &Paths,
    id: &str,
    name: &str,
    processing: super::processing::ProcessingMetadata,
) -> Result<Plan> {
    ensure!(processing.is_valid(), "invalid import processing metadata");
    let mut plan = make_catalog_plan(paths, id, Some(name), false)?;
    let mut after: Value = super::catalog::parse(&plan.after)?;
    let asset = after["assets"]
        .as_array_mut()
        .unwrap()
        .iter_mut()
        .find(|asset| asset["id"].as_str() == Some(id))
        .context("imported asset is missing from the catalog plan")?;
    asset[super::processing::ASSET_KEY] = serde_json::to_value(processing)?;
    plan.after = serde_json::to_vec_pretty(&after)?;
    Ok(plan)
}

/// A name-only change deliberately bypasses upsert/category repair. Neither
/// the original source nor the currently selected wallpaper is needed here.
pub(super) fn make_rename_plan(paths: &Paths, id: &str, name: &str) -> Result<Plan> {
    let name = name.trim();
    if name.is_empty() {
        return Err(super::protocol::failure(
            crate::macos_live_lockscreen::protocol::ErrorCode::InvalidName,
            "wallpaper name must not be blank",
        ));
    }
    canonical_id(id)?;
    paths.check()?;
    let before =
        super::catalog::read(&paths.manifest).context("cannot read Apple aerials manifest")?;
    let mut catalog: Value = super::catalog::parse(&before).context("invalid aerials manifest")?;
    validate_catalog(&catalog)?;
    let asset = catalog["assets"]
        .as_array_mut()
        .unwrap()
        .iter_mut()
        .find(|asset| asset["id"].as_str() == Some(id))
        .ok_or_else(|| {
            super::protocol::failure(
                crate::macos_live_lockscreen::protocol::ErrorCode::NotFound,
                "this Phonto entry is not installed",
            )
        })?;
    ensure_exclusive_owned(asset, id, paths)?;
    for path in paths.resources(id) {
        paths.safe_path(&path)?;
        match fs::symlink_metadata(&path) {
            Ok(meta) => ensure!(meta.is_file(), "owned resource is not a regular file"),
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
            Err(error) => return Err(error.into()),
        }
    }
    let unchanged = asset["accessibilityLabel"].as_str() == Some(name)
        && asset["localizedNameKey"].as_str() == Some(name);
    let after = if unchanged {
        before.clone()
    } else {
        asset["accessibilityLabel"] = Value::String(name.to_owned());
        asset["localizedNameKey"] = Value::String(name.to_owned());
        serde_json::to_vec_pretty(&catalog)?
    };
    Ok(Plan {
        id: id.to_owned(),
        remove: false,
        before,
        after,
        selected_store: None,
        existed: true,
    })
}

/// Metadata-only ordering: foreign slots and every asset's other fields survive.
pub(super) fn make_reorder_plan(paths: &Paths, ids: &[String]) -> Result<Plan> {
    use super::protocol::{ErrorCode, failure_detailed, tag};
    if ids.is_empty() {
        return Err(failure_detailed(
            ErrorCode::InvalidInput,
            "wallpaper order is empty",
            super::protocol::UserDetail::new(
                "backend.detail.empty_wallpaper_order",
                "The order must include every wallpaper currently in Phonto.",
            ),
        ));
    }
    let mut requested = std::collections::HashSet::new();
    for id in ids {
        canonical_id(id)?;
        if !requested.insert(id.as_str()) {
            return Err(failure_detailed(
                ErrorCode::InvalidInput,
                "wallpaper order contains duplicate IDs",
                super::protocol::UserDetail::new(
                    "backend.detail.duplicate_wallpaper_order",
                    "The order contains duplicate wallpapers. Refresh the library and try again.",
                ),
            ));
        }
    }
    paths.check().map_err(|e| tag(e, ErrorCode::UnsafeEntry))?;
    let before =
        super::catalog::read(&paths.manifest).context("cannot read Apple aerials manifest")?;
    let mut catalog: Value =
        super::catalog::parse(&before).map_err(|e| tag(e, ErrorCode::ValidationFailed))?;
    validate_catalog(&catalog).map_err(|e| tag(e, ErrorCode::ValidationFailed))?;
    let assets = catalog["assets"].as_array().unwrap();
    let mut owned = std::collections::HashMap::new();
    let mut current = Vec::new();
    for asset in assets.iter().filter(|a| own(a)) {
        let id = asset["id"].as_str().unwrap();
        canonical_id(id)?;
        ensure_exclusive_owned(asset, id, paths).map_err(|e| tag(e, ErrorCode::UnsafeEntry))?;
        for path in paths.resources(id) {
            paths
                .safe_path(&path)
                .map_err(|e| tag(e, ErrorCode::UnsafeEntry))?;
            match fs::symlink_metadata(&path) {
                Ok(meta) if !meta.is_file() => {
                    return Err(failure_detailed(
                        ErrorCode::UnsafeEntry,
                        "owned resource is not a regular file",
                        super::protocol::UserDetail::new(
                            "backend.detail.unsafe_wallpaper_order",
                            "The wallpaper resource path is unsafe. The order could not be saved.",
                        ),
                    ));
                }
                Err(e) if e.kind() != std::io::ErrorKind::NotFound => return Err(e.into()),
                _ => {}
            }
        }
        current.push(id.to_owned());
        owned.insert(id.to_owned(), asset.clone());
    }
    for id in ids {
        if !assets.iter().any(|a| a["id"].as_str() == Some(id)) {
            return Err(failure_detailed(
                ErrorCode::NotFound,
                "ordered wallpaper no longer exists",
                super::protocol::UserDetail::new(
                    "backend.detail.missing_ordered_wallpaper",
                    "A wallpaper in the order no longer exists. Refresh the wallpaper library and try again.",
                ),
            ));
        }
        if !owned.contains_key(id) {
            return Err(failure_detailed(
                ErrorCode::InvalidInput,
                "order includes a non-Phonto asset",
                super::protocol::UserDetail::new(
                    "backend.detail.foreign_wallpaper_order",
                    "The order can contain only wallpapers managed by Phonto.",
                ),
            ));
        }
    }
    if current.len() != ids.len() {
        return Err(failure_detailed(
            ErrorCode::InvalidInput,
            "order does not include every Phonto asset",
            super::protocol::UserDetail::new(
                "backend.detail.incomplete_wallpaper_order",
                "The wallpaper library has changed. The order must include every current Phonto wallpaper. Refresh the library and try again.",
            ),
        ));
    }
    // Only a request that already matches the saved state is a no-op: the
    // same array order *and* sequential preferredOrder values. Libraries from
    // before 0.6.0 hold 0 everywhere and are shown by ID, so saving their
    // array order is a real change that must be written and normalized.
    let sequential = assets
        .iter()
        .filter(|a| own(a))
        .enumerate()
        .all(|(index, a)| a["preferredOrder"].as_i64() == Some(index as i64));
    let after = if current == ids && sequential {
        before.clone()
    } else {
        let mut order = ids.iter().enumerate();
        for asset in catalog["assets"].as_array_mut().unwrap() {
            if own(asset) {
                let (index, id) = order.next().unwrap();
                *asset = owned.remove(id).unwrap();
                asset["preferredOrder"] = json!(i64::try_from(index)?);
            }
        }
        update_reorder_representative(&mut catalog).map_err(|e| tag(e, ErrorCode::UnsafeEntry))?;
        serde_json::to_vec_pretty(&catalog)?
    };
    Ok(Plan {
        id: CATEGORY.to_owned(),
        remove: false,
        existed: true,
        selected_store: None,
        before,
        after,
    })
}

/// Reordering never repairs category structure or replaces subcategory objects.
fn update_reorder_representative(catalog: &mut Value) -> Result<()> {
    let representative = catalog["assets"]
        .as_array()
        .unwrap()
        .iter()
        .find(|a| own(a))
        .context("reorder has no owned representative")?
        .clone();
    let category = catalog["categories"]
        .as_array_mut()
        .unwrap()
        .iter_mut()
        .find(|c| c["id"].as_str() == Some(CATEGORY))
        .context("Phonto category is missing")?;
    ensure!(
        category["localizedNameKey"].as_str() == Some("Phonto"),
        "Phonto category ID collision"
    );
    category["representativeAssetID"] = representative["id"].clone();
    category["previewImage"] = representative["previewImage"].clone();
    let subcategories = category["subcategories"]
        .as_array_mut()
        .context("Phonto subcategories are missing")?;
    ensure!(
        subcategories
            .iter()
            .filter(|c| c["id"].as_str() == Some(SUBCATEGORY))
            .count()
            == 1,
        "Phonto subcategory is missing or duplicated"
    );
    let subcategory = subcategories
        .iter_mut()
        .find(|c| c["id"].as_str() == Some(SUBCATEGORY))
        .unwrap();
    ensure!(
        subcategory["localizedNameKey"].as_str() == Some("Phonto"),
        "Phonto subcategory ID collision"
    );
    subcategory["representativeAssetID"] = representative["id"].clone();
    subcategory["previewImage"] = representative["previewImage"].clone();
    Ok(())
}

pub(super) fn validate_catalog(catalog: &Value) -> Result<()> {
    ensure!(catalog.is_object(), "manifest root is not an object");
    for key in ["assets", "categories"] {
        let items = catalog[key]
            .as_array()
            .with_context(|| format!("manifest {key} is not an array"))?;
        let mut ids = std::collections::HashSet::new();
        for item in items {
            let id = item
                .get("id")
                .and_then(Value::as_str)
                .context("catalog item has no string id")?;
            ensure!(ids.insert(id), "duplicate catalog id: {id}");
        }
    }
    Ok(())
}
pub(super) fn own(asset: &Value) -> bool {
    asset["categories"]
        .as_array()
        .is_some_and(|a| a.iter().any(|v| v.as_str() == Some(CATEGORY)))
}
pub(super) fn ensure_owned(asset: &Value, id: &str, paths: &Paths) -> Result<()> {
    ensure!(own(asset), "asset ID collision with a non-Phonto entry");
    let resources = paths.resources(id);
    ensure!(
        asset["url-4K-SDR-240FPS"].as_str() == Some(file_url(&resources[0]).as_str())
            && asset["previewImage"].as_str() == Some(file_url(&resources[1]).as_str()),
        "Phonto entry points to unexpected resource paths; refusing to overwrite or delete"
    );
    Ok(())
}

/// Destructive operations require exclusive ownership, not merely membership
/// in our category alongside another provider's category or subcategory.
pub(super) fn ensure_exclusive_owned(asset: &Value, id: &str, paths: &Paths) -> Result<()> {
    ensure_owned(asset, id, paths)?;
    ensure!(
        asset["categories"]
            .as_array()
            .is_some_and(|values| { values.len() == 1 && values[0].as_str() == Some(CATEGORY) }),
        "wallpaper also belongs to an external category; deletion refused"
    );
    if let Some(subcategories) = asset.get("subcategories") {
        ensure!(
            subcategories.as_array().is_some_and(|values| {
                values.len() <= 1
                    && values
                        .iter()
                        .all(|value| value.as_str() == Some(SUBCATEGORY))
            }),
            "wallpaper belongs to an unknown subcategory; deletion refused"
        );
    }
    Ok(())
}

/// Shared catalog objects must not lose resources just because an owned asset
/// happens to use the same path. Names and UUID-shaped filenames are not proof.
pub(super) fn ensure_resources_unshared(
    catalog: &Value,
    removing: &[String],
    paths: &Paths,
) -> Result<()> {
    ensure_media_changes_unshared(catalog, removing, paths, true)
}

/// Read-only, single-catalog inspection. Mutations continue to use the fresh
/// conservative checker below. Index references once instead of cloning and
/// traversing the complete catalog for every displayed wallpaper.
pub(super) struct LibraryResourceChecks<'a> {
    catalog: &'a Value,
    paths: &'a Paths,
    unshared: Option<std::collections::HashMap<String, bool>>,
}

impl<'a> LibraryResourceChecks<'a> {
    pub fn new(catalog: &'a Value, paths: &'a Paths) -> Self {
        Self {
            catalog,
            paths,
            unshared: Self::index(catalog, paths).ok(),
        }
    }

    pub fn ensure_unshared(&self, id: &str) -> Result<()> {
        if let Some(allowed) = self.unshared.as_ref().and_then(|index| index.get(id)) {
            ensure!(
                *allowed,
                "retained catalog data references a changing Phonto resource or collection; mutation refused"
            );
            return Ok(());
        }
        // The last asset removes its collection, and malformed representative
        // metadata can change which repair is valid. Keep the original checker
        // for these uncommon shapes instead of approximating its semantics.
        ensure_resources_unshared(self.catalog, &[id.to_owned()], self.paths)
    }

    fn index(catalog: &Value, paths: &Paths) -> Result<std::collections::HashMap<String, bool>> {
        use std::collections::{HashMap, HashSet};
        let owned: Vec<_> = catalog["assets"]
            .as_array()
            .context("missing assets")?
            .iter()
            .filter(|asset| own(asset))
            .collect();
        ensure!(
            owned.len() > 1,
            "single asset uses the collection-removal checker"
        );
        // Removing one entry can only change the representative to the first
        // or second owned entry. Both must pass repair_category's preconditions.
        for asset in owned.iter().take(2) {
            ensure!(
                asset["id"].is_string()
                    && asset["previewImage"]
                        .as_str()
                        .is_some_and(|s| !s.is_empty()),
                "representative needs individual validation"
            );
        }
        let mut ids = HashSet::new();
        let mut exclusive = HashSet::new();
        let mut resource_ids: HashMap<PathBuf, Vec<String>> = HashMap::new();
        for asset in &owned {
            let id = asset["id"].as_str().context("missing owned id")?;
            canonical_id(id)?;
            ids.insert(id.to_owned());
            if ensure_exclusive_owned(asset, id, paths).is_ok() {
                exclusive.insert(id.to_owned());
            }
            for path in paths.resources(id) {
                resource_ids
                    .entry(path.clone())
                    .or_default()
                    .push(id.to_owned());
                if let Ok(resolved) = path.canonicalize() {
                    resource_ids
                        .entry(resolved)
                        .or_default()
                        .push(id.to_owned());
                }
            }
        }
        let mut normalized = catalog.clone();
        repair_category(&mut normalized)?;
        for category in normalized["categories"]
            .as_array_mut()
            .unwrap()
            .iter_mut()
            .filter(|category| category["id"].as_str() == Some(CATEGORY))
        {
            let object = category.as_object_mut().context("invalid category")?;
            object.remove("representativeAssetID");
            object.remove("previewImage");
            if let Some(children) = object
                .get_mut("subcategories")
                .and_then(Value::as_array_mut)
            {
                for child in children
                    .iter_mut()
                    .filter(|child| child["id"].as_str() == Some(SUBCATEGORY))
                {
                    let child = child.as_object_mut().context("invalid subcategory")?;
                    child.remove("representativeAssetID");
                    child.remove("previewImage");
                }
            }
        }
        struct Scanner<'a> {
            ids: &'a HashSet<String>,
            resources: &'a HashMap<PathBuf, Vec<String>>,
            uses: HashMap<String, HashSet<Option<String>>>,
            resolutions: HashMap<PathBuf, Option<PathBuf>>,
        }
        impl Scanner<'_> {
            fn text(&mut self, text: &str, origin: Option<&str>, is_value: bool) {
                let upper = text.to_ascii_uppercase();
                // Canonical UUIDs may appear inside a larger unknown string or
                // key. Sliding windows retain the old substring semantics.
                for bytes in upper.as_bytes().windows(36) {
                    if let Ok(id) = std::str::from_utf8(bytes)
                        && self.ids.contains(id)
                    {
                        self.uses
                            .entry(id.to_owned())
                            .or_default()
                            .insert(origin.map(str::to_owned));
                    }
                }
                if is_value && let Some(path) = local_resource_path(text) {
                    let resolved = self
                        .resolutions
                        .entry(path.clone())
                        .or_insert_with(|| path.canonicalize().ok());
                    for path in std::iter::once(&path).chain(resolved.iter()) {
                        if let Some(ids) = self.resources.get(path) {
                            for id in ids {
                                self.uses
                                    .entry(id.clone())
                                    .or_default()
                                    .insert(origin.map(str::to_owned));
                            }
                        }
                    }
                }
            }
            fn walk(&mut self, value: &Value, origin: Option<&str>) {
                match value {
                    Value::String(text) => self.text(text, origin, true),
                    Value::Array(values) => {
                        for value in values {
                            self.walk(value, origin);
                        }
                    }
                    Value::Object(values) => {
                        for (key, value) in values {
                            self.text(key, origin, false);
                            self.walk(value, origin);
                        }
                    }
                    _ => {}
                }
            }
        }
        let mut scanner = Scanner {
            ids: &ids,
            resources: &resource_ids,
            uses: HashMap::new(),
            resolutions: HashMap::new(),
        };
        for (key, value) in normalized.as_object().context("invalid catalog")? {
            scanner.text(key, None, false);
            if key == "assets" {
                for asset in value.as_array().context("invalid assets")? {
                    scanner.walk(asset, asset["id"].as_str());
                }
            } else {
                scanner.walk(value, None);
            }
        }
        Ok(ids
            .iter()
            .map(|id| {
                (
                    id.clone(),
                    exclusive.contains(id)
                        && scanner.uses.get(id).is_none_or(|origins| {
                            origins.iter().all(|origin| origin.as_deref() == Some(id))
                        }),
                )
            })
            .collect())
    }
}

#[cfg(test)]
#[path = "library_inspection_tests.rs"]
mod library_inspection_tests;

fn ensure_media_changes_unshared(
    catalog: &Value,
    removing: &[String],
    paths: &Paths,
    deleting: bool,
) -> Result<()> {
    let targets: Vec<PathBuf> = removing.iter().flat_map(|id| paths.resources(id)).collect();
    let mut retained = catalog.clone();
    let assets = retained["assets"]
        .as_array_mut()
        .context("catalog assets missing")?;
    for asset in assets.iter().filter(|asset| {
        asset["id"]
            .as_str()
            .is_some_and(|id| removing.iter().any(|target| target == id))
    }) {
        ensure_exclusive_owned(asset, asset["id"].as_str().unwrap(), paths)?;
    }
    assets.retain(|asset| {
        !asset["id"]
            .as_str()
            .is_some_and(|id| removing.iter().any(|target| target == id))
    });
    let removing_collection = deleting && !assets.iter().any(own);
    // Check the retained structure, including unknown fields. Representative
    // fields that category repair deliberately updates are not false conflicts.
    if deleting {
        repair_category(&mut retained)?;
    } else {
        // Replacement keeps both collections and their canonical links to the
        // replaced asset. Retain unknown fields and foreign children for the
        // same reference checks applied to all other catalog objects.
        for category in retained["categories"]
            .as_array_mut()
            .context("catalog categories missing")?
            .iter_mut()
            .filter(|category| category["id"].as_str() == Some(CATEGORY))
        {
            let object = category
                .as_object_mut()
                .context("Phonto category is not an object")?;
            object.remove("representativeAssetID");
            object.remove("previewImage");
            if let Some(children) = object
                .get_mut("subcategories")
                .and_then(Value::as_array_mut)
            {
                for child in children
                    .iter_mut()
                    .filter(|child| child["id"].as_str() == Some(SUBCATEGORY))
                {
                    let object = child
                        .as_object_mut()
                        .context("Phonto subcategory is not an object")?;
                    object.remove("representativeAssetID");
                    object.remove("previewImage");
                }
            }
        }
    }
    let mut ids: Vec<&str> = removing.iter().map(String::as_str).collect();
    if removing_collection {
        ids.extend([CATEGORY, SUBCATEGORY]);
    }
    ensure_catalog_unreferenced(&retained, &targets, &ids)
}

/// Orphan cleanup leaves the catalog untouched. Its reference check must not
/// simulate the category repair performed by an ordinary deletion transaction.
pub(super) fn ensure_orphan_resources_unreferenced(
    catalog: &Value,
    id: &str,
    paths: &Paths,
) -> Result<()> {
    ensure_catalog_unreferenced(catalog, &paths.resources(id), &[id])
}

pub(super) fn ensure_catalog_unreferenced(
    catalog: &Value,
    targets: &[PathBuf],
    ids: &[&str],
) -> Result<()> {
    fn references(value: &Value, targets: &[PathBuf], ids: &[&str]) -> bool {
        match value {
            Value::String(text) => {
                ids.iter().any(|id| text.to_ascii_uppercase().contains(id))
                    || local_resource_path(text).is_some_and(|path| {
                        targets.iter().any(|target| {
                            &path == target
                                || path.canonicalize().ok().is_some_and(|resolved| {
                                    target.canonicalize().ok().as_ref() == Some(&resolved)
                                })
                        })
                    })
            }
            Value::Array(values) => values.iter().any(|value| references(value, targets, ids)),
            Value::Object(values) => values.iter().any(|(key, value)| {
                ids.iter().any(|id| key.to_ascii_uppercase().contains(id))
                    || references(value, targets, ids)
            }),
            _ => false,
        }
    }
    ensure!(
        !references(catalog, targets, ids),
        "retained catalog data references a changing Phonto resource or collection; mutation refused"
    );
    Ok(())
}

/// Decode one layer of a local file URL, including percent-escape case and
/// localhost spellings. This is for conservative reference detection only;
/// it never authorizes writing the decoded path.
fn local_resource_path(text: &str) -> Option<PathBuf> {
    let is_url = !text.starts_with('/');
    let raw = if text.starts_with('/') {
        text
    } else if text
        .get(..5)
        .is_some_and(|s| s.eq_ignore_ascii_case("file:"))
    {
        let rest = &text[5..];
        if let Some(rest) = rest.strip_prefix("//") {
            let slash = rest.find('/')?;
            let host = &rest[..slash];
            if !host.is_empty() && !host.eq_ignore_ascii_case("localhost") {
                return None;
            }
            &rest[slash..]
        } else {
            rest
        }
    } else {
        return None;
    };
    let raw = if is_url {
        raw.split(['?', '#']).next()?
    } else {
        raw
    };
    let mut decoded = Vec::with_capacity(raw.len());
    let bytes = raw.as_bytes();
    let mut index = 0;
    while index < bytes.len() {
        if is_url && bytes[index] == b'%' {
            let value = u8::from_str_radix(
                std::str::from_utf8(bytes.get(index + 1..index + 3)?).ok()?,
                16,
            )
            .ok()?;
            decoded.push(value);
            index += 3;
        } else {
            decoded.push(bytes[index]);
            index += 1;
        }
    }
    let decoded = String::from_utf8(decoded).ok()?;
    let path = Path::new(&decoded);
    if !path.is_absolute() {
        return None;
    }
    let mut normalized = PathBuf::new();
    for part in path.components() {
        match part {
            std::path::Component::ParentDir => {
                normalized.pop();
            }
            std::path::Component::CurDir => {}
            _ => normalized.push(part.as_os_str()),
        }
    }
    Some(normalized)
}

pub(super) fn ensure_category_removable(category: &Value) -> Result<()> {
    ensure!(
        category["id"].as_str() == Some(CATEGORY)
            && category["localizedNameKey"].as_str() == Some("Phonto"),
        "Phonto category ID collision; deletion refused"
    );
    if let Some(children) = category.get("subcategories") {
        let children = children
            .as_array()
            .context("Phonto subcategories are not an array")?;
        ensure!(
            children.len() <= 1
                && children.iter().all(|child| {
                    child["id"].as_str() == Some(SUBCATEGORY)
                        && child["localizedNameKey"].as_str() == Some("Phonto")
                }),
            "Phonto category contains unknown subcategories; deletion refused"
        );
    }
    Ok(())
}
fn merge(target: &mut Value, fields: Value) -> Result<()> {
    let obj = target
        .as_object_mut()
        .context("owned catalog entry is not an object")?;
    for (k, v) in fields.as_object().unwrap() {
        obj.insert(k.clone(), v.clone());
    }
    Ok(())
}
fn repair_category(catalog: &mut Value) -> Result<()> {
    let representative = catalog["assets"]
        .as_array()
        .unwrap()
        .iter()
        .find(|a| own(a))
        .cloned();
    let categories = catalog["categories"].as_array_mut().unwrap();
    let index = categories
        .iter()
        .position(|c| c["id"].as_str() == Some(CATEGORY));
    if let Some(index) = index {
        ensure!(
            categories[index]["localizedNameKey"].as_str() == Some("Phonto"),
            "Phonto category ID collision; refusing to overwrite"
        );
    }
    if let Some(rep) = representative {
        let id = rep["id"]
            .as_str()
            .context("owned representative has no id")?;
        let preview = rep["previewImage"]
            .as_str()
            .filter(|s| !s.is_empty())
            .context("owned representative has no preview")?;
        let mut category = index
            .map(|i| categories[i].clone())
            .unwrap_or_else(|| json!({}));
        // Preserve unknown fields inside our subcategory as well as other
        // subcategories; inserting a new wallpaper must not undo that metadata.
        let mut subcategories = match category.get("subcategories") {
            Some(value) => value
                .as_array()
                .context("Phonto subcategories are not an array")?
                .clone(),
            None => Vec::new(),
        };
        ensure!(
            subcategories
                .iter()
                .filter(|sub| sub["id"].as_str() == Some(SUBCATEGORY))
                .count()
                <= 1,
            "duplicate Phonto subcategory"
        );
        let sub_index = subcategories
            .iter()
            .position(|sub| sub["id"].as_str() == Some(SUBCATEGORY));
        let mut subcategory = sub_index
            .map(|i| subcategories[i].clone())
            .unwrap_or_else(|| json!({}));
        if sub_index.is_some() {
            ensure!(
                subcategory["localizedNameKey"].as_str() == Some("Phonto"),
                "Phonto subcategory ID collision"
            );
        }
        merge(
            &mut subcategory,
            json!({"id":SUBCATEGORY,"representativeAssetID":id,"previewImage":preview,"localizedDescriptionKey":"Phonto","localizedNameKey":"Phonto","preferredOrder":0}),
        )?;
        if let Some(i) = sub_index {
            subcategories[i] = subcategory;
        } else {
            subcategories.push(subcategory);
        }
        merge(
            &mut category,
            json!({"id":CATEGORY,"representativeAssetID":id,"previewImage":preview,"subcategories":subcategories,"localizedDescriptionKey":"Phonto","localizedNameKey":"Phonto","preferredOrder":-1}),
        )?;
        if let Some(i) = index {
            categories[i] = category;
        } else {
            categories.push(category);
        }
    } else if let Some(i) = index {
        ensure_category_removable(&categories[i])?;
        categories.remove(i);
    }
    Ok(())
}

pub(super) fn verify_installed(paths: &Paths, id: &str) -> Result<()> {
    paths.check()?;
    let raw = super::catalog::read(&paths.manifest)?;
    let catalog: Value = super::catalog::parse(&raw)?;
    validate_catalog(&catalog)?;
    let asset = catalog["assets"]
        .as_array()
        .unwrap()
        .iter()
        .find(|a| a["id"].as_str() == Some(id))
        .context("installed entry not found for this source path")?;
    ensure_owned(asset, id, paths)?;
    ensure!(
        asset["subcategories"]
            .as_array()
            .is_some_and(|a| a.iter().any(|v| v.as_str() == Some(SUBCATEGORY))),
        "owned entry has no expected subcategory"
    );
    let category = catalog["categories"]
        .as_array()
        .unwrap()
        .iter()
        .find(|c| c["id"].as_str() == Some(CATEGORY))
        .context("Phonto category missing")?;
    let rep = category["representativeAssetID"]
        .as_str()
        .context("category representative missing")?;
    ensure!(
        catalog["assets"]
            .as_array()
            .unwrap()
            .iter()
            .any(|a| a["id"].as_str() == Some(rep) && own(a)),
        "category representative is dangling"
    );
    ensure!(
        category["subcategories"]
            .as_array()
            .is_some_and(|s| s.iter().any(|v| v["id"].as_str() == Some(SUBCATEGORY))),
        "Phonto subcategory missing"
    );
    let resources = paths.resources(id);
    for p in &resources {
        paths.safe_path(p)?;
        ensure!(p.is_file(), "installed resource missing: {}", p.display());
    }
    media::verify_mov(&resources[0])?;
    media::verify_png(&resources[1])?;
    Ok(())
}

pub(super) fn file_url(path: &Path) -> String {
    let mut result = String::from("file://");
    for &b in path.as_os_str().as_encoded_bytes() {
        if b.is_ascii_alphanumeric() || b"/-._~".contains(&b) {
            result.push(b as char);
        } else {
            use std::fmt::Write;
            write!(&mut result, "%{b:02X}").unwrap();
        }
    }
    result
}
pub(super) fn extract_thumbnail(video: &Path, dest: &Path) -> Result<()> {
    let directory = tempfile::Builder::new().prefix("thumbnail-").tempdir_in(
        dest.parent()
            .context("thumbnail destination has no parent")?,
    )?;
    let output = Command::new("/usr/bin/qlmanage")
        .args(["-t", "-s", "640", "-o"])
        .arg(directory.path())
        .arg(video)
        .output()
        .context("running system thumbnail generator")?;
    if !output.status.success() {
        return Err(super::protocol::failure_detailed(
            crate::macos_live_lockscreen::protocol::ErrorCode::EncodingFailed,
            format!(
                "thumbnail generation failed: {}",
                String::from_utf8_lossy(&output.stderr)
            ),
            super::protocol::UserDetail::new(
                "backend.detail.thumbnail_generation_failed",
                "The system thumbnail generator did not create an image for the output, so it was not registered. Try again; if it still fails, try another selection or video.",
            ),
        ));
    }
    let name = video.file_name().context("source has no filename")?;
    let mut name = name.to_os_string();
    name.push(".png");
    fs::copy(directory.path().join(name), dest).context("copying generated thumbnail")?;
    Ok(())
}
