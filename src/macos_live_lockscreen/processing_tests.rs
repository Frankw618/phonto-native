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
        (Some(60), 2.0, 60.0),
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

#[test]
fn enhanced_outputs_freeze_ids_and_keep_old_recipes_exact() {
    use super::super::edit::{EncodingQuality as Q, OutputOptions, SuperResolution as S};
    let source = "EA714DFC-D75A-588E-AAC4-F79086C50A4E";
    let mut ids = std::collections::BTreeSet::new();
    for scale in [
        S::Off,
        S::Double,
        S::Triple,
        S::Quad,
        S::OneAndHalf,
        S::FastHalf,
        S::FastDouble,
        S::FastQuad,
    ] {
        for quality in [Q::Standard, Q::High, Q::Ultra, Q::Extreme] {
            for rate in [None, Some(60), Some(120), Some(240)] {
                let output = OutputOptions {
                    super_resolution: scale,
                    quality,
                };
                let data = recipe(
                    6.0,
                    EditInput {
                        interpolate_fps: rate,
                        output,
                        ..Default::default()
                    },
                );
                assert!(data.is_valid());
                let id = data.edit.variant_id(source);
                assert!(ids.insert(id.clone()));
                assert_eq!(id == source, output.is_default() && rate.is_none());
                assert_eq!(data.version, if output.is_default() { 1 } else { 2 });
                let json = serde_json::to_value(data).unwrap();
                assert_eq!(json["edit"].get("output").is_none(), output.is_default());
                assert_eq!(
                    serde_json::from_value::<ProcessingMetadata>(json).unwrap(),
                    data
                );
            }
        }
    }
}

#[test]
fn shared_output_examples_match_normalized_edits_variant_ids_and_bitrate_plans() {
    use super::super::{
        edit::{EncodingQuality as Q, OutputOptions, SuperResolution as S},
        output::OutputPlan,
    };
    for (name, rate, super_resolution, quality) in [
        ("probe-60", 60, S::Off, Q::Standard),
        ("probe-enhanced", 120, S::Double, Q::High),
        ("probe-extreme", 240, S::Double, Q::Extreme),
    ] {
        let fixture = SHARED_PROTOCOL_FIXTURES
            .iter()
            .find(|(key, _)| *key == name)
            .unwrap()
            .1;
        let value: Value = serde_json::from_str(fixture).unwrap();
        let data = recipe(
            6.,
            EditInput {
                interpolate_fps: Some(rate),
                output: OutputOptions {
                    super_resolution,
                    quality,
                },
                ..Default::default()
            },
        );
        let source = value["source_id"].as_str().unwrap();
        assert_eq!(value["variant_id"], data.edit.variant_id(source));
        assert_eq!(
            value["normalized_edit"],
            serde_json::to_value(data.edit).unwrap()
        );
        let mut info = fake_source_info();
        info.width = 1920;
        info.height = 1080;
        info.display_width = 1920;
        info.display_height = 1080;
        let plan = OutputPlan::new(&info, data.edit.output, f64::from(rate)).unwrap();
        assert_eq!(value["output"], serde_json::to_value(plan).unwrap());
        assert_eq!(value["output_fps"], f64::from(rate));
    }
}

#[test]
fn discontinued_scale_recipes_stay_readable_and_duplicate_skips_stay_zero_write() {
    use super::super::edit::{EncodingQuality, SuperResolution};
    use clap::ValueEnum;
    let f = Fixture::new();
    for key in ["quality-4x", "fast-4x"] {
        let mode = SuperResolution::from_str(key, false).unwrap();
        assert!(mode.to_possible_value().unwrap().is_hide_set());
        let mut options = skip_options(f.source.clone());
        options.edit.output.super_resolution = mode;
        options.edit.output.quality = EncodingQuality::High;
        let metadata = recipe(6., options.edit);
        let id = metadata.edit.variant_id(&install::asset_id(&f.source));
        processed_install(&f, &id, "Existing 4x", metadata);
        let before = snapshot(f._root.path());
        let item = listed_item(&api::list_at(&f.paths).unwrap(), &id);
        assert_eq!(item["processing"], serde_json::to_value(metadata).unwrap());
        options.expected_variant = Some(id);
        api::import_at(&f.paths, options, |_| Ok(fake_source_info()), false).unwrap();
        assert_eq!(snapshot(f._root.path()), before);
    }
}

#[test]
fn unavailable_models_cannot_enable_incompatible_scale_presets() {
    use super::super::{
        edit::SuperResolution as S,
        upscale::{Capabilities, ModelState},
    };
    let caps = Capabilities {
        available: vec![],
        model: ModelState::DownloadRequired,
        model_width: 1920,
        model_height: 1080,
    };
    let message = |mode| protocol::detail(&caps.require(1920, 1080, mode).unwrap_err()).unwrap();
    assert!(message(S::Double).contains("downloading"));
    assert!(message(S::Triple).contains("does not support"));
    assert!(message(S::Quad).contains("does not support"));
}

#[test]
fn native_uhd_extreme_uses_encoder_cadence_after_speed_or_interpolation() {
    use super::super::{edit::EncodingQuality, output::OutputPlan};
    let mut info = fake_source_info();
    info.width = 3840;
    info.height = 2160;
    info.display_width = 3840;
    info.display_height = 2160;
    info.nominal_fps = 120.;
    let mut edit = NormalizedEdit::full();
    edit.output.quality = EncodingQuality::Extreme;
    assert!(OutputPlan::preview(&info, edit).is_err());
    edit.speed_num = 2;
    assert_eq!(
        OutputPlan::preview(&info, edit).unwrap().bitrate_bps,
        160_000_000
    );
    edit.tidy = true;
    edit.interpolate_fps = Some(120);
    assert!(OutputPlan::preview(&info, edit).is_err());
    edit.speed_num = 1;
    edit.interpolate_fps = Some(240);
    assert_eq!(
        OutputPlan::preview(&info, edit).unwrap().bitrate_bps,
        160_000_000
    );
}

#[test]
fn queued_confirmations_reject_a_new_variant_or_same_path_replacement_before_any_write() {
    for same_identity in [false, true] {
        let f = Fixture::new();
        fs::write(
            &f.source,
            include_bytes!("../../tests/fixtures/media/loop-6s.mp4"),
        )
        .unwrap();
        let mut options = skip_options(f.source.clone());
        options.edit.end = if same_identity { None } else { Some(4.0) };
        let planned = api::probe_at(&f.paths, f.source.clone(), options.edit).unwrap();
        options.expected_variant = Some(planned["variant_id"].as_str().unwrap().into());
        if same_identity {
            options.source_token = Some(planned["source_token"].as_str().unwrap().into())
        }
        fs::write(
            &f.source,
            include_bytes!("../../tests/fixtures/media/motion-4s.mp4"),
        )
        .unwrap();
        let actual = api::probe_at(&f.paths, f.source.clone(), options.edit).unwrap();
        assert_eq!(actual["variant_id"] == planned["variant_id"], same_identity);
        assert_ne!(actual["source_token"], planned["source_token"]);
        let before = snapshot(f._root.path());
        let error = api::import_inspected_at(&f.paths, options, false).unwrap_err();
        assert!(format!("{error:#}").contains("changed since confirmation"));
        assert_eq!(snapshot(f._root.path()), before);
    }
}

#[test]
fn output_plans_use_scaled_dimensions_bitrate_and_rotated_translation() {
    use super::super::{
        edit::{EncodingQuality as Q, OutputOptions, SuperResolution as S},
        output::OutputPlan,
    };
    let mut info = fake_source_info();
    info.width = 1920;
    info.height = 1080;
    info.display_width = 1080;
    info.display_height = 1920;
    info.transform.tx = 1080.0;
    for (q, bitrate) in [
        (Q::Standard, 30_000_000),
        (Q::High, 60_000_000),
        (Q::Ultra, 120_000_000),
        (Q::Extreme, 160_000_000),
    ] {
        let plan = OutputPlan::new(
            &info,
            OutputOptions {
                super_resolution: S::Double,
                quality: q,
            },
            240.,
        )
        .unwrap();
        assert_eq!(
            (
                plan.width,
                plan.height,
                plan.display_width,
                plan.display_height
            ),
            (3840, 2160, 2160, 3840)
        );
        assert_eq!(plan.bitrate_bps, bitrate);
        assert_eq!(plan.transform(&info).tx, 2160.);
    }
}

#[test]
fn only_exact_uhd_upscales_are_offered_and_native_inputs_keep_their_size() {
    use super::super::{
        edit::{EncodingQuality as Q, OutputOptions, SuperResolution as S},
        output::OutputPlan,
        upscale::Capabilities,
    };
    use clap::ValueEnum;
    for (width, height, allowed) in [
        (960, 540, &[][..]),
        (1280, 720, &[S::Triple]),
        (1920, 1080, &[S::Double, S::FastDouble]),
        (1920, 1088, &[]),
        (2560, 1440, &[S::OneAndHalf, S::FastHalf]),
        (3440, 1440, &[]),
        (3840, 2160, &[]),
        (4096, 2160, &[]),
        (7680, 4320, &[]),
    ] {
        for (w, h) in [(width, height), (height, width)] {
            let mut info = fake_source_info();
            info.width = w;
            info.height = h;
            info.display_width = w;
            info.display_height = h;
            let native = OutputPlan::new(&info, OutputOptions::default(), 240.).unwrap();
            assert_eq!((native.width, native.height), (w, h));
            assert!(
                Capabilities::inspect(&info)
                    .available
                    .iter()
                    .all(|m| allowed.contains(m))
            );
            for &mode in S::value_variants() {
                let options = OutputOptions {
                    super_resolution: mode,
                    quality: Q::Extreme,
                };
                let extreme = OutputPlan::new(&info, options, 240.);
                let eligible = allowed.contains(&mode) || (mode == S::Off && width == 3840);
                assert_eq!(extreme.is_ok(), eligible, "{w}x{h} {mode:?}");
                if let Ok(plan) = extreme {
                    let expected = if w > h { (3840, 2160) } else { (2160, 3840) };
                    assert_eq!((plan.width, plan.height), expected);
                    assert_eq!(plan.bitrate_bps, 160_000_000);
                }
                assert!(OutputPlan::new(&info, options, 120.).is_err());
                let standard = OutputOptions {
                    quality: Q::Standard,
                    ..options
                };
                assert_eq!(
                    OutputPlan::new(&info, standard, 60.).is_ok(),
                    mode == S::Off || allowed.contains(&mode)
                );
            }
        }
    }
}

#[test]
fn unsupported_output_is_rejected_before_check_staging_or_installation() {
    use super::super::edit::{EncodingQuality as Q, OutputOptions, SuperResolution as S};
    let f = Fixture::new();
    fs::write(
        &f.source,
        include_bytes!("../../tests/fixtures/media/motion-4s.mp4"),
    )
    .unwrap();
    let reporter = protocol::Reporter::with_writer(true, Box::new(std::io::sink()));
    let before = snapshot(f._root.path());
    for (quality, super_resolution) in [
        (Q::Extreme, S::Off),
        (Q::High, S::Quad),
        (Q::Ultra, S::Triple),
    ] {
        let mut options = skip_options(f.source.clone());
        options.edit.interpolate_fps = Some(240);
        options.edit.output = OutputOptions {
            super_resolution,
            quality,
        };
        for error in [
            api::probe_at(&f.paths, f.source.clone(), options.edit).unwrap_err(),
            api::check_at(&f.source, options.edit, f._root.path(), &reporter).unwrap_err(),
            api::import_inspected_at(&f.paths, options, false).unwrap_err(),
        ] {
            assert_eq!(protocol::code(&error), "invalid_input");
            assert!(protocol::detail(&error).is_some());
        }
        assert_eq!(snapshot(f._root.path()), before);
    }
}

#[test]
fn enhanced_import_and_skip_preserve_apple_catalog_selection_and_original() {
    use super::super::edit::{EncodingQuality as Q, SuperResolution as S};
    let _gpu = frame_processor_test_guard();
    let f = Fixture::new();
    let original = include_bytes!("../../tests/fixtures/media/motion-4s.mp4");
    fs::write(&f.source, original).unwrap();
    let before = read_catalog(&f);
    let selection = fs::read(&f.paths.selection).unwrap();
    let mut edit = EditInput {
        end: Some(0.5),
        interpolate_fps: Some(120),
        ..Default::default()
    };
    edit.output.quality = Q::High;
    let available =
        super::super::upscale::Capabilities::inspect(&source::probe(&f.source).unwrap()).available;
    edit.output.super_resolution = [S::Double, S::FastDouble]
        .into_iter()
        .find(|m| available.contains(m))
        .unwrap_or_default();
    let probe = api::probe_at(&f.paths, f.source.clone(), edit).unwrap();
    let id = probe["variant_id"].as_str().unwrap();
    let request = |dry_run| api::ImportOptions {
        dry_run,
        edit,
        expected_variant: Some(id.to_owned()),
        source_token: Some(probe["source_token"].as_str().unwrap().to_owned()),
        name: Some("Test clip".into()),
        ..skip_options(f.source.clone())
    };
    let untouched = snapshot(f._root.path());
    api::import_inspected_at(&f.paths, request(true), false).unwrap();
    assert_eq!(snapshot(f._root.path()), untouched);
    api::import_inspected_at(&f.paths, request(false), false).unwrap();
    let saved = snapshot(f._root.path());
    let listed = listed_item(&api::list_at(&f.paths).unwrap(), id);
    assert_eq!(listed["name"], "Test clip");
    assert_eq!(listed["processing"]["version"], 2);
    assert_eq!(listed["processing"]["edit"]["output"]["quality"], "high");
    assert_eq!(listed["protection_state"], "protected");
    let after = read_catalog(&f);
    assert_eq!(after["assets"][0], before["assets"][0]);
    let actual = source::probe(&f.paths.resources(id)[0]).unwrap();
    assert_eq!(
        actual.width,
        probe["output"]["width"].as_i64().unwrap() as i32
    );
    assert!((actual.duration_seconds - 0.5).abs() < 0.001);
    api::import_inspected_at(&f.paths, request(false), false).unwrap();
    assert_eq!(saved, snapshot(f._root.path()));
    assert_eq!(fs::read(&f.paths.selection).unwrap(), selection);
    assert_eq!(fs::read(&f.source).unwrap(), original);
}

#[test]
fn encoding_runs_outside_writer_lease_and_late_catalog_drift_blocks_publication() {
    use std::io::{self, Write};
    struct Observer(install::Paths);
    impl Write for Observer {
        fn write(&mut self, data: &[u8]) -> io::Result<usize> {
            let event: Value = serde_json::from_slice(data).unwrap();
            if event["stage"] == "thumbnail" {
                let _lease = transaction::Lock::acquire(&self.0)
                    .expect("No global lease during movie processing");
                let mut changed: Value = serde_json::from_slice(&fs::read(&self.0.manifest)?)?;
                changed["future"]["concurrent"] = json!(true);
                fs::write(&self.0.manifest, serde_json::to_vec(&changed)?)?;
            }
            Ok(data.len())
        }
        fn flush(&mut self) -> io::Result<()> {
            Ok(())
        }
    }
    let f = Fixture::new();
    fs::write(
        &f.source,
        include_bytes!("../../tests/fixtures/media/motion-4s.mp4"),
    )
    .unwrap();
    let mut options = skip_options(f.source.clone());
    options.edit.end = Some(0.5);
    let reporter = protocol::Reporter::with_writer(true, Box::new(Observer(f.paths.clone())));
    let result = api::import_with_probe(
        &f.paths,
        reporter,
        options,
        |path| {
            let inspected = source::inspect(path)?;
            Ok((inspected.info.clone(), Some(inspected)))
        },
        false,
    );
    assert_eq!(protocol::code(&result.unwrap_err()), "catalog_changed");
    assert_eq!(read_catalog(&f)["future"]["concurrent"], true);
    assert_eq!(read_catalog(&f)["assets"].as_array().unwrap().len(), 1);
    assert!(!f.paths.state.join("managed-media").exists());
}

#[test]
fn vfr_estimate_counts_the_last_hold_but_does_not_lower_encoder_cadence() {
    let f = Fixture::new();
    fs::write(
        &f.source,
        include_bytes!("../../tests/fixtures/media/vfr-tail-6s.mp4"),
    )
    .unwrap();
    for (speed, expected) in [(1., 16.), (2., 32.), (0.5, 8.)] {
        let probe = api::probe_at(
            &f.paths,
            f.source.clone(),
            EditInput {
                speed: Some(speed),
                ..Default::default()
            },
        )
        .unwrap();
        assert_eq!(probe["nominal_fps"], 24.0);
        assert_eq!(probe["output_fps"], expected);
        assert_eq!(probe["output"]["bitrate_bps"], 30_000_000);
    }
}
