use super::*;
use crate::macos_live_lockscreen::{api, protocol};

fn ordered_fixture() -> (Fixture, Vec<String>) {
    let fixture = Fixture::new();
    fixture.historical_install();
    let first = install::asset_id(&fixture.source);
    let mut ids = vec![first];
    for name in ["second.mov", "third.mov"] {
        let source = fixture._root.path().join(name);
        fs::write(&source, b"source").unwrap();
        let plan = install::make_plan(&fixture.paths, &source, Some(name), false).unwrap();
        ids.push(plan.id.clone());
        transaction::execute_retained_fixture(&fixture.paths, &plan, stage_media).unwrap();
    }
    let mut catalog: Value =
        serde_json::from_slice(&fs::read(&fixture.paths.manifest).unwrap()).unwrap();
    let owned: Vec<_> = catalog["assets"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|asset| install::own(asset))
        .cloned()
        .collect();
    let mut assets = vec![catalog["assets"][0].clone()];
    for (index, mut asset) in owned.into_iter().enumerate() {
        asset["preferredOrder"] = json!([7, 3, 8][index]);
        asset["future-metadata"] = json!({"index":index, "keep":[null, true]});
        assets.push(asset);
        assets.push(json!({"id":format!("foreign-{index}"),"categories":["other"],"keep":index}));
    }
    catalog["assets"] = json!(assets);
    let category = catalog["categories"]
        .as_array_mut()
        .unwrap()
        .iter_mut()
        .find(|c| c["id"] == CATEGORY)
        .unwrap();
    category["custom-category"] = json!({"keep":true});
    category["preferredOrder"] = json!(42);
    category["subcategories"][0]["custom-subcategory"] = json!(["keep", null]);
    category["subcategories"][0]["preferredOrder"] = json!(99);
    category["subcategories"].as_array_mut().unwrap().insert(
        0,
        json!({"id":"other-subcategory","representativeAssetID":"keep-this", "custom":true}),
    );
    fs::write(
        &fixture.paths.manifest,
        serde_json::to_vec(&catalog).unwrap(),
    )
    .unwrap();
    (fixture, ids)
}

fn read_catalog(paths: &Paths) -> Value {
    serde_json::from_slice(&fs::read(&paths.manifest).unwrap()).unwrap()
}

fn own_ids(catalog: &Value) -> Vec<String> {
    catalog["assets"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|a| install::own(a))
        .map(|a| a["id"].as_str().unwrap().to_owned())
        .collect()
}

fn reporter() -> protocol::Reporter {
    protocol::Reporter::with_writer(true, Box::new(std::io::sink()))
}

#[test]
fn reorder_only_moves_owned_slots_and_preserves_unknown_category_metadata() {
    let (f, ids) = ordered_fixture();
    let before = read_catalog(&f.paths);
    let desired = vec![ids[2].clone(), ids[0].clone(), ids[1].clone()];
    let plan = install::make_reorder_plan(&f.paths, &desired).unwrap();
    let after: Value = serde_json::from_slice(&plan.after).unwrap();
    assert_eq!(own_ids(&after), desired);
    for index in [0, 2, 4, 6] {
        assert_eq!(after["assets"][index], before["assets"][index]);
    }
    for (rank, id) in desired.iter().enumerate() {
        let mut original = before["assets"]
            .as_array()
            .unwrap()
            .iter()
            .find(|a| a["id"] == *id)
            .unwrap()
            .clone();
        original["preferredOrder"] = json!(rank);
        assert_eq!(after["assets"][rank * 2 + 1], original);
    }
    let old_category = before["categories"]
        .as_array()
        .unwrap()
        .iter()
        .find(|c| c["id"] == CATEGORY)
        .unwrap();
    let new_category = after["categories"]
        .as_array()
        .unwrap()
        .iter()
        .find(|c| c["id"] == CATEGORY)
        .unwrap();
    let mut expected = old_category.clone();
    let first = &after["assets"][1];
    for key in ["representativeAssetID", "previewImage"] {
        let value = if key == "representativeAssetID" {
            &first["id"]
        } else {
            &first["previewImage"]
        };
        expected[key] = value.clone();
        expected["subcategories"][1][key] = value.clone();
    }
    assert_eq!(new_category, &expected);
    assert_eq!(after["future"], before["future"]);
    assert_eq!(after["categories"][0], before["categories"][0]);
    transaction::execute_reorder_retained_fixture(&f.paths, &plan).unwrap();
    let list = api::list_at(&f.paths).unwrap();
    for (rank, item) in list["items"].as_array().unwrap().iter().enumerate() {
        assert_eq!(item["id"], desired[rank]);
        assert_eq!(item["preferred_order"], rank);
    }
}

#[test]
fn reorder_same_order_normalizes_legacy_values_once_then_writes_nothing() {
    // ordered_fixture leaves preferredOrder 7, 3, 8 in array order, so the
    // shown order (by value) differs from the array order. Saving the array
    // order is therefore a real change and must be written.
    let (f, mut ids) = ordered_fixture();
    let untouched = snapshot(f._root.path());
    let plan = install::make_reorder_plan(&f.paths, &ids).unwrap();
    assert_ne!(plan.before, plan.after);
    api::reorder_at(&f.paths, &ids, true, &reporter(), false).unwrap();
    assert_eq!(
        snapshot(f._root.path()),
        untouched,
        "dry run writes nothing"
    );
    api::reorder_at(&f.paths, &ids, false, &reporter(), false).unwrap();
    let catalog = read_catalog(&f.paths);
    assert_eq!(own_ids(&catalog), ids);
    let values: Vec<i64> = catalog["assets"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|asset| install::own(asset))
        .map(|asset| asset["preferredOrder"].as_i64().unwrap())
        .collect();
    assert_eq!(values, vec![0, 1, 2]);
    // With sequential values the same order is a no-op: no state, no backup.
    fs::remove_dir_all(&f.paths.state).unwrap();
    let settled = snapshot(f._root.path());
    let plan = install::make_reorder_plan(&f.paths, &ids).unwrap();
    assert_eq!(plan.before, plan.after);
    for dry in [true, false] {
        api::reorder_at(&f.paths, &ids, dry, &reporter(), false).unwrap();
    }
    assert_eq!(snapshot(f._root.path()), settled);
    ids.reverse();
    api::reorder_at(&f.paths, &ids, true, &reporter(), false).unwrap();
    assert_eq!(snapshot(f._root.path()), settled);
}

#[test]
fn reorder_writes_when_the_request_matches_the_array_but_not_the_shown_order() {
    // Libraries imported before 0.6.0 hold preferredOrder 0 everywhere, so the
    // panel and the app show them by ID. A user arrangement that happens to
    // equal the array order must still be saved, or it silently disappears.
    let (f, ids) = ordered_fixture();
    let mut by_id = ids.clone();
    by_id.sort();
    let array_order: Vec<String> = by_id.iter().rev().cloned().collect();
    let mut catalog = read_catalog(&f.paths);
    let mut owned: std::collections::HashMap<String, Value> = catalog["assets"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|asset| install::own(asset))
        .map(|asset| (asset["id"].as_str().unwrap().to_owned(), asset.clone()))
        .collect();
    let mut next = array_order.iter();
    for asset in catalog["assets"].as_array_mut().unwrap() {
        if install::own(asset) {
            *asset = owned.remove(next.next().unwrap()).unwrap();
            asset["preferredOrder"] = json!(0);
        }
    }
    fs::write(&f.paths.manifest, serde_json::to_vec(&catalog).unwrap()).unwrap();
    let listed = |paths: &Paths| -> Vec<String> {
        api::list_at(paths).unwrap()["items"]
            .as_array()
            .unwrap()
            .iter()
            .map(|item| item["id"].as_str().unwrap().to_owned())
            .collect()
    };
    assert_eq!(listed(&f.paths), by_id, "ties show by ID, not array order");
    let plan = install::make_reorder_plan(&f.paths, &array_order).unwrap();
    assert_ne!(
        plan.before, plan.after,
        "the shown order changes, so this is a write"
    );
    api::reorder_at(&f.paths, &array_order, false, &reporter(), false).unwrap();
    assert_eq!(listed(&f.paths), array_order);
}

#[test]
fn reorder_rejects_invalid_incomplete_duplicate_foreign_and_unknown_ids_without_writing() {
    let (f, ids) = ordered_fixture();
    let foreign = "00000000-0000-0000-0000-000000000001".to_owned();
    let mut catalog = read_catalog(&f.paths);
    catalog["assets"][0]["id"] = json!(foreign);
    fs::write(&f.paths.manifest, serde_json::to_vec(&catalog).unwrap()).unwrap();
    let before = snapshot(f._root.path());
    let mut duplicate = ids.clone();
    duplicate[1] = duplicate[0].clone();
    let mut extra = ids.clone();
    extra.push(foreign);
    let mut unknown = ids.clone();
    unknown[1] = "00000000-0000-0000-0000-000000000002".into();
    let mut lower = ids.clone();
    lower[0] = lower[0].to_lowercase();
    for (order, code) in [
        (vec![], "invalid_input"),
        (ids[..2].to_vec(), "invalid_input"),
        (duplicate, "invalid_input"),
        (extra, "invalid_input"),
        (unknown, "not_found"),
        (lower, "invalid_input"),
        (vec!["invalid".into()], "invalid_input"),
    ] {
        let error = api::reorder_at(&f.paths, &order, false, &reporter(), false).unwrap_err();
        assert_eq!(protocol::code(&error), code);
        assert_eq!(snapshot(f._root.path()), before);
    }
}

#[test]
fn reorder_selected_and_missing_resources_restore_exact_catalog_without_media_snapshots() {
    let (f, mut ids) = ordered_fixture();
    fs::remove_file(&f.source).unwrap();
    fs::write(&f.paths.selection, selection_bytes(&ids[0], "Desktop")).unwrap();
    fs::remove_file(&f.paths.resources(&ids[1])[1]).unwrap();
    let selection = fs::read(&f.paths.selection).unwrap();
    let video = f.paths.resources(&ids[0])[0].clone();
    ids.reverse();
    let plan = install::make_reorder_plan(&f.paths, &ids).unwrap();
    let backup = transaction::execute_reorder_retained_fixture(&f.paths, &plan).unwrap();
    let directory = f.paths.state.join("backups").join(&backup);
    let journal: Value =
        serde_json::from_slice(&fs::read(directory.join("journal.json")).unwrap()).unwrap();
    assert_eq!(journal["version"], 3);
    assert_eq!(journal["operation"], "reorder");
    assert_eq!(journal["asset_id"], CATEGORY);
    assert_eq!(journal["old_exists"], json!([false, false]));
    let mut files: Vec<_> = fs::read_dir(&directory)
        .unwrap()
        .map(|e| e.unwrap().file_name())
        .collect();
    files.sort();
    assert_eq!(files, ["after.json", "before.json", "journal.json"]);
    fs::write(&video, b"later independent media change").unwrap();
    let before_dry = snapshot(f._root.path());
    transaction::restore(&f.paths, &backup, true).unwrap();
    assert_eq!(snapshot(f._root.path()), before_dry);
    transaction::restore(&f.paths, &backup, false).unwrap();
    assert_eq!(fs::read(&f.paths.manifest).unwrap(), plan.before);
    assert_eq!(fs::read(video).unwrap(), b"later independent media change");
    assert!(!f.paths.resources(&ids[1])[1].exists());
    assert_eq!(fs::read(&f.paths.selection).unwrap(), selection);
}

#[test]
fn reorder_rejects_unsafe_resource_paths_and_category_structure() {
    for variant in 0..5 {
        let (f, mut ids) = ordered_fixture();
        ids.reverse();
        let mut catalog = read_catalog(&f.paths);
        match variant {
            0 => catalog["assets"][1]["previewImage"] = json!("file:///tmp/not-owned.png"),
            1 => {
                let resource = &f.paths.resources(&ids[0])[0];
                fs::remove_file(resource).unwrap();
                std::os::unix::fs::symlink(&f.source, resource).unwrap();
            }
            2 => catalog["categories"][1]["subcategories"] = json!([]),
            3 => catalog["categories"][1]["localizedNameKey"] = json!("Someone else"),
            _ => {
                let duplicate = catalog["categories"][1]["subcategories"][1].clone();
                catalog["categories"][1]["subcategories"]
                    .as_array_mut()
                    .unwrap()
                    .push(duplicate);
            }
        }
        fs::write(&f.paths.manifest, serde_json::to_vec(&catalog).unwrap()).unwrap();
        let manifest = fs::read(&f.paths.manifest).unwrap();
        assert!(api::reorder_at(&f.paths, &ids, false, &reporter(), false).is_err());
        assert_eq!(fs::read(&f.paths.manifest).unwrap(), manifest);
    }
}

#[test]
fn reorder_conflicts_abort_before_commit_and_preserve_later_catalog() {
    let (f, mut ids) = ordered_fixture();
    ids.reverse();
    let plan = install::make_reorder_plan(&f.paths, &ids).unwrap();
    let mut external: Value = serde_json::from_slice(&plan.before).unwrap();
    external["external-update"] = json!("preserve");
    let bytes = serde_json::to_vec(&external).unwrap();
    let error = transaction::reorder_checked_fixture(&f.paths, &plan, |point| {
        if point == "applying" {
            fs::write(&f.paths.manifest, &bytes)?;
        }
        Ok(())
    })
    .unwrap_err();
    assert_eq!(protocol::code(&error), "catalog_changed");
    assert_eq!(fs::read(&f.paths.manifest).unwrap(), bytes);
    assert_eq!(transaction::backend_state(&f.paths).0, "ready");
    let snapshot_before = snapshot(f._root.path());
    assert!(transaction::execute_reorder_retained_fixture(&f.paths, &plan).is_err());
    assert_eq!(snapshot(f._root.path()), snapshot_before);
}

#[test]
fn interrupted_reorder_recovers_and_failure_after_commit_rolls_back() {
    for stop in ["prepared", "applying", "manifest"] {
        let (f, mut ids) = ordered_fixture();
        ids.reverse();
        let plan = install::make_reorder_plan(&f.paths, &ids).unwrap();
        let backup = transaction::interrupted_reorder_fixture(&f.paths, &plan, stop).unwrap();
        assert_eq!(transaction::backend_state(&f.paths).0, "recovery_required");
        assert!(api::reorder_at(&f.paths, &ids, true, &reporter(), false).is_err());
        transaction::restore(&f.paths, &backup, false).unwrap();
        assert_eq!(fs::read(&f.paths.manifest).unwrap(), plan.before);
    }
    let (f, mut ids) = ordered_fixture();
    ids.reverse();
    let plan = install::make_reorder_plan(&f.paths, &ids).unwrap();
    assert!(
        transaction::reorder_checked_fixture(&f.paths, &plan, |point| {
            if point == "manifest" {
                bail!("injected post-manifest failure");
            }
            Ok(())
        })
        .is_err()
    );
    assert_eq!(fs::read(&f.paths.manifest).unwrap(), plan.before);
    assert_eq!(transaction::backend_state(&f.paths).0, "ready");
}

#[test]
fn reorder_restore_rejects_later_catalog_and_invalid_journal_identity() {
    for variant in 0..5 {
        let (f, mut ids) = ordered_fixture();
        ids.reverse();
        let plan = install::make_reorder_plan(&f.paths, &ids).unwrap();
        let backup = transaction::execute_reorder_retained_fixture(&f.paths, &plan).unwrap();
        if variant == 0 {
            let mut bytes = fs::read(&f.paths.manifest).unwrap();
            bytes.push(b' ');
            fs::write(&f.paths.manifest, bytes).unwrap();
        } else {
            let path = f
                .paths
                .state
                .join("backups")
                .join(&backup)
                .join("journal.json");
            let mut journal: Value = serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
            match variant {
                1 => journal["asset_id"] = json!(ids[0]),
                2 => journal["old_exists"] = json!([true, false]),
                3 => journal["remove"] = json!(true),
                _ => journal["existed"] = json!(false),
            }
            fs::write(path, serde_json::to_vec(&journal).unwrap()).unwrap();
        }
        let before = snapshot(f._root.path());
        for dry in [true, false] {
            assert!(transaction::restore(&f.paths, &backup, dry).is_err());
        }
        assert_eq!(snapshot(f._root.path()), before);
    }
}

#[test]
fn reorder_rejects_tampered_snapshots_beyond_allowed_order_and_representatives() {
    for variant in 0..7 {
        let (f, mut ids) = ordered_fixture();
        ids.reverse();
        let mut plan = install::make_reorder_plan(&f.paths, &ids).unwrap();
        let backup = transaction::execute_reorder_retained_fixture(&f.paths, &plan).unwrap();
        let mut after: Value = serde_json::from_slice(&plan.after).unwrap();
        match variant {
            0 => after["assets"][1]["accessibilityLabel"] = json!("tampered"),
            1 => after["assets"].as_array_mut().unwrap().swap(0, 1),
            2 => after["assets"][1]["preferredOrder"] = json!(4),
            3 => after["future"] = json!("tampered"),
            4 => after["categories"][1]["subcategories"][0]["custom"] = json!(false),
            5 => after["categories"][1]["subcategories"][1]["custom-subcategory"] = json!(null),
            _ => after["categories"][1]["representativeAssetID"] = json!(ids[1]),
        }
        plan.after = serde_json::to_vec(&after).unwrap();
        fs::write(
            f.paths
                .state
                .join("backups")
                .join(&backup)
                .join("after.json"),
            &plan.after,
        )
        .unwrap();
        fs::write(&f.paths.manifest, &plan.after).unwrap();
        let before = snapshot(f._root.path());
        assert!(transaction::restore(&f.paths, &backup, false).is_err());
        assert!(transaction::execute_reorder_retained_fixture(&f.paths, &plan).is_err());
        assert_eq!(snapshot(f._root.path()), before);
    }
}

#[test]
fn new_import_appends_after_owned_assets_and_replacement_keeps_order_value() {
    let (f, mut ids) = ordered_fixture();
    ids.reverse();
    let plan = install::make_reorder_plan(&f.paths, &ids).unwrap();
    transaction::execute_reorder_retained_fixture(&f.paths, &plan).unwrap();
    let before = read_catalog(&f.paths);
    let source = f._root.path().join("new-last.mov");
    fs::write(&source, b"source").unwrap();
    let new_plan = install::make_plan(&f.paths, &source, None, false).unwrap();
    let after: Value = serde_json::from_slice(&new_plan.after).unwrap();
    let mut expected_ids = ids.clone();
    expected_ids.push(new_plan.id.clone());
    assert_eq!(own_ids(&after), expected_ids);
    assert_eq!(after["assets"][6]["id"], new_plan.id);
    assert_eq!(after["assets"][6]["preferredOrder"], 3);
    assert_eq!(after["assets"][7], before["assets"][6]);
    assert_eq!(
        after["categories"][1]["custom-category"],
        before["categories"][1]["custom-category"]
    );
    assert_eq!(
        after["categories"][1]["subcategories"][0],
        before["categories"][1]["subcategories"][0]
    );
    assert_eq!(
        after["categories"][1]["subcategories"][1]["custom-subcategory"],
        before["categories"][1]["subcategories"][1]["custom-subcategory"]
    );
    let replace = install::make_catalog_plan(&f.paths, &ids[1], Some("replace"), false).unwrap();
    let replaced: Value = serde_json::from_slice(&replace.after).unwrap();
    assert_eq!(own_ids(&replaced), ids);
    assert_eq!(replaced["assets"][3]["preferredOrder"], 1);
    let mut missing_order = before.clone();
    missing_order["assets"][3]
        .as_object_mut()
        .unwrap()
        .remove("preferredOrder");
    fs::write(
        &f.paths.manifest,
        serde_json::to_vec(&missing_order).unwrap(),
    )
    .unwrap();
    let replace = install::make_catalog_plan(&f.paths, &ids[1], Some("replace"), false).unwrap();
    assert!(
        serde_json::from_slice::<Value>(&replace.after).unwrap()["assets"][3]
            .get("preferredOrder")
            .is_none()
    );
}

#[test]
fn reorder_cli_preserves_complete_order_and_dry_run() {
    use clap::Parser;
    let first = "00000000-0000-0000-0000-000000000001";
    let second = "00000000-0000-0000-0000-000000000002";
    let args = crate::Args::try_parse_from([
        "phonto",
        "reorder-lockscreen-wallpapers",
        first,
        second,
        "--dry-run",
        "--json",
    ])
    .unwrap();
    assert!(args.json);
    match args.command.unwrap() {
        crate::Command::ReorderLockscreenWallpapers { ids, dry_run } => {
            assert_eq!(ids, [first, second]);
            assert!(dry_run);
        }
        _ => panic!("incorrect parsed command"),
    }
    assert!(
        crate::Args::try_parse_from(["phonto", "reorder-lockscreen-wallpapers", "--dry-run"])
            .is_err()
    );
}

#[test]
fn reorder_protocol_status_and_optional_order_are_validated() {
    for status in ["planned", "reordered", "unchanged"] {
        protocol::validate_wire_value(&json!({"version":1,"type":"result","command":"reorder","status":status,"backup_id":null})).unwrap();
    }
    assert!(protocol::validate_wire_value(&json!({"version":1,"type":"result","command":"reorder","status":"renamed","backup_id":null})).is_err());
    let mut list: Value = serde_json::from_str(include_str!(
        "../../tests/fixtures/protocol/list-ready.json"
    ))
    .unwrap();
    list["items"][0]
        .as_object_mut()
        .unwrap()
        .remove("preferred_order");
    protocol::validate_wire_value(&list).unwrap();
    list["items"][0]["preferred_order"] = json!("invalid");
    assert!(protocol::validate_wire_value(&list).is_err());
}

#[test]
fn list_follows_the_system_settings_order_of_preferred_order_then_id() {
    // System Settings sorts a category by preferredOrder and breaks ties by
    // asset ID; the manifest array order is not what the user sees.
    let (f, ids) = ordered_fixture();
    let listed = |paths: &Paths| -> Vec<String> {
        api::list_at(paths).unwrap()["items"]
            .as_array()
            .unwrap()
            .iter()
            .map(|item| item["id"].as_str().unwrap().to_owned())
            .collect()
    };
    // ordered_fixture assigns preferredOrder 7, 3, 8 in array order.
    assert_eq!(
        listed(&f.paths),
        vec![ids[1].clone(), ids[0].clone(), ids[2].clone()]
    );
    // Ties: place the owned slots in reverse ID order with equal values and
    // expect the listing to come back sorted by ID.
    let mut by_id = ids.clone();
    by_id.sort();
    let mut catalog = read_catalog(&f.paths);
    let mut owned: std::collections::HashMap<String, Value> = catalog["assets"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|asset| install::own(asset))
        .map(|asset| (asset["id"].as_str().unwrap().to_owned(), asset.clone()))
        .collect();
    let mut reversed = by_id.iter().rev();
    for asset in catalog["assets"].as_array_mut().unwrap() {
        if install::own(asset) {
            *asset = owned.remove(reversed.next().unwrap()).unwrap();
            asset["preferredOrder"] = json!(0);
        }
    }
    fs::write(&f.paths.manifest, serde_json::to_vec(&catalog).unwrap()).unwrap();
    assert_eq!(listed(&f.paths), by_id);
    // Saving the listed order as-is normalizes the values without moving anything visible.
    let plan = install::make_reorder_plan(&f.paths, &by_id).unwrap();
    transaction::execute_reorder_retained_fixture(&f.paths, &plan).unwrap();
    assert_eq!(listed(&f.paths), by_id);
}
