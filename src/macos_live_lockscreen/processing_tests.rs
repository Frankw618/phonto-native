//! Durable processing annotations must never become a second naming or I/O path.
use super::*;

#[test]
fn probe_reports_requested_interpolation_rate_without_writing_the_library() {
    let f = Fixture::new();
    fs::write(
        &f.source,
        include_bytes!("../../tests/fixtures/media/motion-4s.mp4"),
    )
    .unwrap();
    let before = snapshot(f._root.path());
    for (rate, speed, expected) in [
        (None, 0.5, 12.0),
        (Some(120), 0.5, 120.0),
        (Some(240), 2.0, 240.0),
    ] {
        let result = super::super::api::probe_at(
            &f.paths,
            f.source.clone(),
            super::super::edit::EditInput {
                speed: Some(speed),
                interpolate_fps: rate,
                ..Default::default()
            },
        )
        .unwrap();
        assert_eq!(result["output_fps"], expected);
        assert_eq!(result["nominal_fps"], 24.0);
        assert_eq!(result["output_duration_seconds"], 4.0 / speed);
    }
    assert_eq!(snapshot(f._root.path()), before);
}
use crate::macos_live_lockscreen::{
    api,
    edit::{EditInput, NormalizedEdit},
    processing::{ASSET_KEY, ProcessingMetadata},
};

fn recipe(duration: f64, input: EditInput) -> ProcessingMetadata {
    ProcessingMetadata::new(
        duration,
        NormalizedEdit::normalize(input, duration).unwrap(),
    )
}

fn processed_install(f: &Fixture, id: &str, name: &str, value: ProcessingMetadata) -> String {
    let plan = install::make_processed_catalog_plan(&f.paths, id, name, value).unwrap();
    transaction::execute_retained_fixture(&f.paths, &plan, stage_media).unwrap()
}

fn read_catalog(f: &Fixture) -> Value {
    serde_json::from_slice(&fs::read(&f.paths.manifest).unwrap()).unwrap()
}

fn update_asset(f: &Fixture, id: &str, update: impl FnOnce(&mut Value)) {
    let mut catalog = read_catalog(f);
    let asset = catalog["assets"]
        .as_array_mut()
        .unwrap()
        .iter_mut()
        .find(|asset| asset["id"] == id)
        .unwrap();
    update(asset);
    fs::write(
        &f.paths.manifest,
        serde_json::to_vec_pretty(&catalog).unwrap(),
    )
    .unwrap();
}

fn listed_item(library: &Value, id: &str) -> Value {
    library["items"]
        .as_array()
        .unwrap()
        .iter()
        .find(|item| item["id"] == id)
        .unwrap()
        .clone()
}

#[test]
fn processed_import_lists_recipe_after_original_source_is_removed() {
    let f = Fixture::new();
    let metadata = recipe(
        6.0,
        EditInput {
            start: Some(1.0),
            end: Some(5.0),
            speed: Some(0.5),
            interpolate_fps: Some(240),
            ..Default::default()
        },
    );
    let id = metadata.edit.variant_id(&install::asset_id(&f.source));
    let original_catalog = read_catalog(&f);
    processed_install(&f, &id, "原始标题", metadata);
    let imported_catalog = read_catalog(&f);
    assert_eq!(imported_catalog["assets"][0], original_catalog["assets"][0]);
    assert_eq!(
        imported_catalog["categories"][0],
        original_catalog["categories"][0]
    );
    assert_eq!(imported_catalog["future"], original_catalog["future"]);
    fs::remove_file(&f.source).unwrap();
    let before = snapshot(f._root.path());
    for _ in 0..2 {
        let item = listed_item(&api::list_at(&f.paths).unwrap(), &id);
        assert_eq!(item["name"], "原始标题");
        assert_eq!(item["processing"], serde_json::to_value(metadata).unwrap());
        assert_eq!(item["resource_state"], "ready");
    }
    assert_eq!(snapshot(f._root.path()), before);
}

#[test]
fn rename_reorder_and_their_restores_preserve_processing_metadata() {
    let f = Fixture::new();
    let first_metadata = recipe(
        6.0,
        EditInput {
            tidy_frames: true,
            ..Default::default()
        },
    );
    let second_metadata = recipe(
        12.0,
        EditInput {
            speed: Some(0.25),
            ..Default::default()
        },
    );
    let first = first_metadata
        .edit
        .variant_id(&install::asset_id(&f.source));
    let second = second_metadata
        .edit
        .variant_id(&install::asset_id(&f._root.path().join("second.mp4")));
    processed_install(&f, &first, "第一张", first_metadata);
    processed_install(&f, &second, "第二张", second_metadata);
    // Unknown auxiliary keys must survive metadata-only operations verbatim too.
    update_asset(&f, &first, |asset| {
        asset[ASSET_KEY]["future"] = json!({"keep":[1,null,true]})
    });
    fs::remove_file(&f.source).unwrap();
    let before = fs::read(&f.paths.manifest).unwrap();
    let media_before = [
        media_identity(&f.paths, &first),
        media_identity(&f.paths, &second),
    ];
    let rename = install::make_rename_plan(&f.paths, &first, "新标题").unwrap();
    let backup = transaction::execute_rename_retained_fixture(&f.paths, &rename).unwrap();
    let item = listed_item(&api::list_at(&f.paths).unwrap(), &first);
    assert_eq!(item["name"], "新标题");
    assert_eq!(
        item["processing"],
        serde_json::to_value(first_metadata).unwrap()
    );
    let renamed = read_catalog(&f);
    let original: Value = serde_json::from_slice(&before).unwrap();
    assert_eq!(
        without_names(renamed, &first),
        without_names(original, &first)
    );
    transaction::restore(&f.paths, &backup, false).unwrap();
    assert_eq!(fs::read(&f.paths.manifest).unwrap(), before);

    let reorder = install::make_reorder_plan(&f.paths, &[second.clone(), first.clone()]).unwrap();
    let backup = transaction::execute_reorder_retained_fixture(&f.paths, &reorder).unwrap();
    let library = api::list_at(&f.paths).unwrap();
    assert_eq!(library["items"][0]["id"], second);
    for (id, metadata) in [(&first, first_metadata), (&second, second_metadata)] {
        assert_eq!(
            listed_item(&library, id)["processing"],
            serde_json::to_value(metadata).unwrap()
        );
    }
    assert_eq!(
        [
            media_identity(&f.paths, &first),
            media_identity(&f.paths, &second)
        ],
        media_before
    );
    transaction::restore(&f.paths, &backup, false).unwrap();
    assert_eq!(fs::read(&f.paths.manifest).unwrap(), before);
    assert_eq!(
        [
            media_identity(&f.paths, &first),
            media_identity(&f.paths, &second)
        ],
        media_before
    );
}

#[test]
fn replacing_source_duration_restores_the_previous_recipe_with_the_same_legacy_id() {
    let f = Fixture::new();
    let id = install::asset_id(&f.source);
    let old = recipe(6.0, EditInput::default());
    let new = recipe(12.0, EditInput::default());
    assert_eq!(old.edit.variant_id(&id), id);
    assert_eq!(new.edit.variant_id(&id), id);
    processed_install(&f, &id, "旧标题", old);
    let before = fs::read(&f.paths.manifest).unwrap();
    let backup = processed_install(&f, &id, "新标题", new);
    assert_eq!(
        listed_item(&api::list_at(&f.paths).unwrap(), &id)["processing"],
        serde_json::to_value(new).unwrap()
    );
    transaction::restore(&f.paths, &backup, true).unwrap();
    transaction::restore(&f.paths, &backup, false).unwrap();
    assert_eq!(fs::read(&f.paths.manifest).unwrap(), before);
    let item = listed_item(&api::list_at(&f.paths).unwrap(), &id);
    assert_eq!(item["name"], "旧标题");
    assert_eq!(item["processing"], serde_json::to_value(old).unwrap());
}

#[test]
fn malformed_optional_processing_keeps_the_library_readable_without_writes() {
    let f = Fixture::new();
    let id = install::asset_id(&f.source);
    let other = install::asset_id(&f._root.path().join("second.mp4"));
    let valid = recipe(6.0, EditInput::default());
    processed_install(&f, &id, "第一张", valid);
    processed_install(&f, &other, "第二张", valid);
    let valid_json = serde_json::to_value(valid).unwrap();
    let mut invalid_values = vec![
        json!(null),
        json!("not a recipe"),
        json!({"version":99,"future":[1,2,3]}),
    ];
    for (field, value) in [
        ("start_us", json!(-1)),
        ("end_us", json!(7_000_000)),
        ("speed_den", json!(0)),
        ("interpolate_fps", json!(240)),
    ] {
        let mut invalid = valid_json.clone();
        invalid["edit"][field] = value;
        invalid_values.push(invalid);
    }
    for (field, value) in [
        ("version", json!(2)),
        ("source_duration_seconds", json!(0.0)),
    ] {
        let mut invalid = valid_json.clone();
        invalid[field] = value;
        invalid_values.push(invalid);
    }
    for invalid in invalid_values {
        update_asset(&f, &id, |asset| asset[ASSET_KEY] = invalid.clone());
        let before = snapshot(f._root.path());
        let library = api::list_at(&f.paths).unwrap();
        assert_eq!(library["items"].as_array().unwrap().len(), 2);
        assert!(
            listed_item(&library, &id)["processing"].is_null(),
            "accepted {invalid}"
        );
        assert_eq!(listed_item(&library, &id)["name"], "第一张");
        assert_eq!(listed_item(&library, &other)["processing"], valid_json);
        assert_eq!(snapshot(f._root.path()), before);
    }
}

#[test]
fn legacy_skip_preserves_title_and_absent_or_raw_processing_byte_for_byte() {
    for raw in [
        None,
        Some(json!({"version":99,"future":{"keep":[null,1]}})),
        Some(json!("invalid raw metadata")),
    ] {
        let f = Fixture::new();
        f.historical_install();
        let id = install::asset_id(&f.source);
        update_asset(&f, &id, |asset| {
            asset["accessibilityLabel"] = json!("旧标题 · 0–6 秒 · 1×");
            asset["localizedNameKey"] = asset["accessibilityLabel"].clone();
            if let Some(raw) = &raw {
                asset[ASSET_KEY] = raw.clone();
            } else {
                asset.as_object_mut().unwrap().remove(ASSET_KEY);
            }
        });
        let before = snapshot(f._root.path());
        api::import_at(
            &f.paths,
            skip_options(f.source.clone()),
            |_| Ok(fake_source_info()),
            false,
        )
        .unwrap();
        assert_eq!(snapshot(f._root.path()), before);
        let item = listed_item(&api::list_at(&f.paths).unwrap(), &id);
        assert_eq!(item["name"], "旧标题 · 0–6 秒 · 1×");
        assert!(item["processing"].is_null());
    }
}

#[test]
fn invalid_processing_plan_is_rejected_before_any_filesystem_change() {
    let f = Fixture::new();
    let id = install::asset_id(&f.source);
    let mut invalid = recipe(6.0, EditInput::default());
    invalid.edit.interpolate_fps = Some(240);
    let before = snapshot(f._root.path());
    assert!(install::make_processed_catalog_plan(&f.paths, &id, "标题", invalid).is_err());
    assert_eq!(snapshot(f._root.path()), before);
}
