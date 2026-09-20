//! Listing managed storage must remain read-only and independent of originals.
use super::*;

fn listed(f: &Fixture) -> Value {
    let library = api::list_at(&f.paths).unwrap();
    assert_eq!(library["items"].as_array().unwrap().len(), 1);
    library["items"][0].clone()
}

fn assert_storage(item: &Value, video: u64, thumbnail: u64, state: &str) {
    assert_eq!(item["resource_state"], state);
    assert_eq!(
        item["storage"],
        json!({"video_bytes": video, "thumbnail_bytes": thumbnail, "reclaimable_bytes": video + thumbnail})
    );
}

#[test]
fn storage_lists_exact_managed_lengths_without_writes_or_source_dependency() {
    let f = Fixture::new();
    f.install();
    let id = install::asset_id(&f.source);
    let resources = f.paths.resources(&id);
    // A missing original has no bearing on independent managed media.
    fs::remove_file(&f.source).unwrap();
    let before = snapshot(f._root.path());
    let item = listed(&f);
    assert_storage(
        &item,
        mov_fixture().len() as u64,
        png_fixture().len() as u64,
        "ready",
    );
    assert_eq!(item["video_path"], resources[0].to_string_lossy().as_ref());
    assert_eq!(
        item["thumbnail_path"],
        resources[1].to_string_lossy().as_ref()
    );
    assert_eq!(snapshot(f._root.path()), before);
}

#[test]
fn storage_counts_only_existing_managed_files_including_zero_length_files() {
    let f = Fixture::new();
    f.install();
    let resources = f.paths.resources(&install::asset_id(&f.source));
    for (video, thumbnail, state) in [
        (None, Some(7), "missing"),
        (Some(11), None, "missing"),
        (None, None, "missing"),
        (Some(0), Some(0), "ready"),
    ] {
        for (path, size) in resources.iter().zip([video, thumbnail]) {
            if let Some(size) = size {
                fs::write(path, vec![0; size]).unwrap();
            } else if path.exists() {
                fs::remove_file(path).unwrap();
            }
        }
        let before = snapshot(f._root.path());
        assert_storage(
            &listed(&f),
            video.unwrap_or(0) as u64,
            thumbnail.unwrap_or(0) as u64,
            state,
        );
        assert_eq!(snapshot(f._root.path()), before);
    }
}

#[test]
fn storage_preserves_lengths_larger_than_four_gib_without_reading_media() {
    let f = Fixture::new();
    f.install();
    let resources = f.paths.resources(&install::asset_id(&f.source));
    let bytes = (1_u64 << 32) + 123;
    fs::OpenOptions::new()
        .write(true)
        .open(&resources[0])
        .unwrap()
        .set_len(bytes)
        .unwrap();
    assert_storage(&listed(&f), bytes, png_fixture().len() as u64, "ready");
    assert_eq!(fs::read(&f.source).unwrap(), b"source bytes");
}

#[test]
fn storage_hides_unsafe_symlink_and_nonregular_resources() {
    use std::os::unix::fs::symlink;
    let f = Fixture::new();
    f.install();
    let resources = f.paths.resources(&install::asset_id(&f.source));
    fs::remove_file(&resources[0]).unwrap();
    symlink(&f.source, &resources[0]).unwrap();
    for directory in [false, true] {
        if directory {
            fs::remove_file(&resources[0]).unwrap();
            fs::create_dir(&resources[0]).unwrap();
        }
        let item = listed(&f);
        assert_eq!(item["resource_state"], "unsafe");
        assert!(item.get("storage").is_none());
        assert!(item["video_path"].is_null());
        assert!(item["thumbnail_path"].is_null());
        assert_eq!(item["can_delete"], false);
        assert_eq!(fs::read(&f.source).unwrap(), b"source bytes");
    }
}

#[test]
fn storage_hides_metadata_errors_instead_of_reporting_zero_bytes() {
    let f = Fixture::new();
    f.install();
    let resources = f.paths.resources(&install::asset_id(&f.source));
    fs::remove_file(&resources[0]).unwrap();
    fs::remove_dir(&f.paths.videos).unwrap();
    fs::write(&f.paths.videos, b"not a directory").unwrap();
    // ENOTDIR reliably exercises a metadata failure other than NotFound,
    // without depending on whether the test runner bypasses permissions.
    assert_ne!(
        fs::symlink_metadata(&resources[0]).unwrap_err().kind(),
        std::io::ErrorKind::NotFound
    );
    let before = snapshot(f._root.path());
    let item = listed(&f);
    assert_eq!(item["resource_state"], "unsafe");
    assert!(item.get("storage").is_none());
    assert!(item["video_path"].is_null());
    assert!(item["thumbnail_path"].is_null());
    assert_eq!(snapshot(f._root.path()), before);
}

#[test]
fn storage_rejects_symlinked_parent_without_following_the_target() {
    use std::os::unix::fs::symlink;
    let f = Fixture::new();
    f.install();
    let elsewhere = f._root.path().join("other-videos");
    fs::rename(&f.paths.videos, &elsewhere).unwrap();
    symlink(&elsewhere, &f.paths.videos).unwrap();
    let before = snapshot(&elsewhere);
    let error = api::list_at(&f.paths).unwrap_err();
    assert_eq!(protocol::code(&error), "unsafe_entry");
    assert_eq!(snapshot(&elsewhere), before);
    assert_eq!(fs::read(&f.source).unwrap(), b"source bytes");
}

#[test]
fn storage_never_discloses_foreign_catalog_path_or_sizes() {
    let f = Fixture::new();
    f.install();
    let mut catalog: Value = serde_json::from_slice(&fs::read(&f.paths.manifest).unwrap()).unwrap();
    let asset = catalog["assets"]
        .as_array_mut()
        .unwrap()
        .iter_mut()
        .find(|asset| install::own(asset))
        .unwrap();
    asset["url-4K-SDR-240FPS"] = json!(format!("file://{}", f.source.display()));
    fs::write(&f.paths.manifest, serde_json::to_vec(&catalog).unwrap()).unwrap();
    let before = snapshot(f._root.path());
    let item = listed(&f);
    assert_eq!(item["resource_state"], "unsafe");
    assert!(item.get("storage").is_none());
    assert!(item["video_path"].is_null());
    assert!(item["thumbnail_path"].is_null());
    assert!(!item.to_string().contains(f.source.to_str().unwrap()));
    assert_eq!(snapshot(f._root.path()), before);
}

#[test]
fn storage_delete_estimate_matches_managed_bytes_and_cleans_recovery_copies() {
    let f = Fixture::new();
    let prior_backup = f.install();
    let item = listed(&f);
    let source_before = fs::read(&f.source).unwrap();
    assert_eq!(
        item["storage"]["reclaimable_bytes"],
        item["storage"]["video_bytes"].as_u64().unwrap()
            + item["storage"]["thumbnail_bytes"].as_u64().unwrap()
    );
    let remove = f.plan(true);
    let backup = transaction::execute(&f.paths, &remove, |_| Ok(())).unwrap();
    assert!(!f.paths.state.join("backups").join(backup).exists());
    assert!(!f.paths.state.join("backups").join(prior_backup).exists());
    assert!(!f.paths.state.join("latest").exists());
    assert!(f.paths.resources(&remove.id).iter().all(|p| !p.exists()));
    assert_eq!(fs::read(&f.source).unwrap(), source_before);
    assert_eq!(transaction::backend_state(&f.paths), ("ready", None));
}

#[test]
fn storage_protocol_accepts_legacy_absence_and_null_but_rejects_invalid_metadata() {
    let fixture: Value = serde_json::from_str(include_str!(
        "../../tests/fixtures/protocol/list-storage.json"
    ))
    .unwrap();
    for invalid in [
        json!({"video_bytes": -1, "thumbnail_bytes": 0, "reclaimable_bytes": 0}),
        json!({"video_bytes": 0.5, "thumbnail_bytes": 0, "reclaimable_bytes": 0}),
        json!({"video_bytes": 0, "thumbnail_bytes": 0}),
        json!({"video_bytes": 1, "thumbnail_bytes": 2, "reclaimable_bytes": 4}),
        json!({"video_bytes": u64::MAX, "thumbnail_bytes": 1, "reclaimable_bytes": 0}),
    ] {
        let mut malformed = fixture.clone();
        malformed["items"][0]["storage"] = invalid;
        assert!(protocol::validate_wire_value(&malformed).is_err());
    }
    let mut unsafe_storage = fixture.clone();
    unsafe_storage["items"][0]["resource_state"] = json!("unsafe");
    assert!(protocol::validate_wire_value(&unsafe_storage).is_err());
    for key in ["video_path", "thumbnail_path"] {
        let mut absent_path = fixture.clone();
        absent_path["items"][0][key] = Value::Null;
        assert!(protocol::validate_wire_value(&absent_path).is_err());
    }
    let mut null_storage = fixture;
    null_storage["items"][0]["storage"] = Value::Null;
    protocol::validate_wire_value(&null_storage).unwrap();
    let legacy: Value = serde_json::from_str(include_str!(
        "../../tests/fixtures/protocol/list-ready.json"
    ))
    .unwrap();
    assert!(legacy["items"][0].get("storage").is_none());
    protocol::validate_wire_value(&legacy).unwrap();
}
