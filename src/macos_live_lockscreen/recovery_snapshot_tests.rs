//! Recovery must validate the scope of persisted snapshots, not merely their shape.
use super::*;

fn edit_json(path: &Path, edit: impl FnOnce(&mut Value)) {
    let mut value = serde_json::from_slice(&fs::read(path).unwrap()).unwrap();
    edit(&mut value);
    fs::write(path, serde_json::to_vec_pretty(&value).unwrap()).unwrap();
}

fn committed_fixture(replace: bool, remove: bool) -> (Fixture, String) {
    let f = Fixture::new();
    if replace || remove {
        f.historical_install();
    }
    let plan = f.plan(remove);
    let backup = transaction::execute_retained_fixture(&f.paths, &plan, |dir| {
        if remove { Ok(()) } else { stage_media(dir) }
    })
    .unwrap();
    (f, backup)
}

fn assert_restore_refuses_without_writes(f: &Fixture, backup: &str) {
    let before = snapshot(f._root.path());
    for dry_run in [true, false] {
        assert!(
            transaction::restore(&f.paths, backup, dry_run).is_err(),
            "invalid backup accepted (dry_run={dry_run})"
        );
        assert_eq!(
            snapshot(f._root.path()),
            before,
            "rejected restore wrote files (dry_run={dry_run})"
        );
    }
}

#[test]
fn v1_recovery_rejects_unrelated_before_fields_for_import_replace_and_delete() {
    for (replace, remove) in [(false, false), (true, false), (false, true)] {
        let (f, backup) = committed_fixture(replace, remove);
        edit_json(
            &f.paths
                .state
                .join("backups")
                .join(&backup)
                .join("before.json"),
            |v| {
                v["future"]["data"] = json!("unrelated corrupted backup field");
            },
        );
        assert_restore_refuses_without_writes(&f, &backup);
    }
}

#[test]
fn v1_recovery_rejects_foreign_entries_and_relative_order_changes() {
    for change in [
        "asset",
        "category",
        "asset_order",
        "category_order",
        "other_owned",
    ] {
        let f = Fixture::new();
        edit_json(&f.paths.manifest, |v| {
            v["assets"]
                .as_array_mut()
                .unwrap()
                .push(json!({"id":"other-provider","future":1}));
            v["categories"]
                .as_array_mut()
                .unwrap()
                .push(json!({"id":"other-category","future":2}));
        });
        f.historical_install();
        let source = f._root.path().join("second.mp4");
        fs::write(&source, b"second source").unwrap();
        let plan = install::make_plan(&f.paths, &source, None, false).unwrap();
        let backup = transaction::execute_retained_fixture(&f.paths, &plan, stage_media).unwrap();
        edit_json(
            &f.paths
                .state
                .join("backups")
                .join(&backup)
                .join("before.json"),
            |v| match change {
                "asset" => v["assets"][0]["unknown"] = json!(1),
                "category" => v["categories"][0]["future"] = json!(["changed"]),
                "asset_order" => v["assets"].as_array_mut().unwrap().swap(0, 1),
                "category_order" => v["categories"].as_array_mut().unwrap().swap(0, 1),
                "other_owned" => {
                    v["assets"]
                        .as_array_mut()
                        .unwrap()
                        .iter_mut()
                        .find(|a| a["id"] == install::asset_id(&f.source))
                        .unwrap()["accessibilityLabel"] = json!("changed")
                }
                _ => unreachable!(),
            },
        );
        assert_restore_refuses_without_writes(&f, &backup);
    }
}

#[test]
fn v1_recovery_rejects_inconsistent_journal_and_target_ownership() {
    for (replace, remove) in [(false, false), (true, false), (false, true)] {
        for change in ["existed", "remove", "target", "old_exists"] {
            if change == "old_exists" && (replace || remove) {
                continue;
            }
            let (f, backup) = committed_fixture(replace, remove);
            edit_json(
                &f.paths
                    .state
                    .join("backups")
                    .join(&backup)
                    .join("journal.json"),
                |v| match change {
                    "existed" => v["existed"] = json!(!v["existed"].as_bool().unwrap()),
                    "remove" => v["remove"] = json!(!v["remove"].as_bool().unwrap()),
                    "target" => v["asset_id"] = json!(CATEGORY),
                    "old_exists" => v["old_exists"] = json!([true, false]),
                    _ => unreachable!(),
                },
            );
            assert_restore_refuses_without_writes(&f, &backup);
        }
    }
    for field in ["categories", "url-4K-SDR-240FPS", "previewImage"] {
        let (f, backup) = committed_fixture(true, false);
        edit_json(
            &f.paths
                .state
                .join("backups")
                .join(&backup)
                .join("before.json"),
            |v| {
                let asset = v["assets"]
                    .as_array_mut()
                    .unwrap()
                    .iter_mut()
                    .find(|a| a["id"] == install::asset_id(&f.source))
                    .unwrap();
                asset[field] = if field == "categories" {
                    json!(["apple-category"])
                } else {
                    json!("file:///unowned")
                };
            },
        );
        assert_restore_refuses_without_writes(&f, &backup);
    }
}

#[test]
fn v1_recovery_rejects_changed_after_snapshot_before_interrupted_writes() {
    let f = Fixture::new();
    let plan = f.plan(false);
    let backup = transaction::interrupted_fixture(&f.paths, &plan, "applying").unwrap();
    edit_json(
        &f.paths
            .state
            .join("backups")
            .join(&backup)
            .join("after.json"),
        |v| {
            v["future"]["data"] = json!("unrelated field");
        },
    );
    assert_restore_refuses_without_writes(&f, &backup);
}

#[test]
fn v1_recovery_rejects_unknown_category_and_subcategory_changes() {
    for change in [
        "category_unknown",
        "subcategory_unknown",
        "foreign_subcategory",
        "subcategory_order",
    ] {
        let f = Fixture::new();
        f.historical_install();
        edit_json(&f.paths.manifest, |v| {
            let c = v["categories"]
                .as_array_mut()
                .unwrap()
                .iter_mut()
                .find(|c| c["id"] == CATEGORY)
                .unwrap();
            c["future"] = json!({"nested":1});
            c["subcategories"][0]["future"] = json!({"nested":2});
            c["subcategories"]
                .as_array_mut()
                .unwrap()
                .push(json!({"id":"foreign-subcategory","future":3}));
        });
        let backup = f.historical_install();
        edit_json(
            &f.paths
                .state
                .join("backups")
                .join(&backup)
                .join("before.json"),
            |v| {
                let c = v["categories"]
                    .as_array_mut()
                    .unwrap()
                    .iter_mut()
                    .find(|c| c["id"] == CATEGORY)
                    .unwrap();
                match change {
                    "category_unknown" => c["future"]["nested"] = json!(3),
                    "subcategory_unknown" => c["subcategories"][0]["future"]["nested"] = json!(4),
                    "foreign_subcategory" => c["subcategories"][1]["future"] = json!(5),
                    "subcategory_order" => c["subcategories"].as_array_mut().unwrap().swap(0, 1),
                    _ => unreachable!(),
                }
            },
        );
        assert_restore_refuses_without_writes(&f, &backup);
    }
}

#[test]
fn v1_recovery_preserves_legacy_import_replace_delete_and_processing_metadata() {
    for (replace, remove) in [(false, false), (true, false), (false, true)] {
        let f = Fixture::new();
        if replace || remove {
            f.historical_install();
            edit_json(&f.paths.manifest, |v| {
                let asset = v["assets"]
                    .as_array_mut()
                    .unwrap()
                    .iter_mut()
                    .find(|a| a["id"] == install::asset_id(&f.source))
                    .unwrap();
                asset["preferredOrder"] = json!(0);
                asset["phontoProcessing"] = json!({"version":1,"future":[1,2,3]});
            });
        }
        let manifest_before = fs::read(&f.paths.manifest).unwrap();
        let selection_before = fs::read(&f.paths.selection).unwrap();
        let resources_before = f
            .paths
            .resources(&install::asset_id(&f.source))
            .map(|p| fs::read(p).ok());
        let mut plan = f.plan(remove);
        if !remove {
            let mut after: Value = serde_json::from_slice(&plan.after).unwrap();
            let asset = after["assets"]
                .as_array_mut()
                .unwrap()
                .iter_mut()
                .find(|a| a["id"] == plan.id)
                .unwrap();
            asset["phontoProcessing"] = json!({"version":1,"future":[4,5,6]});
            plan.after = serde_json::to_vec_pretty(&after).unwrap();
        }
        let backup = transaction::execute_retained_fixture(&f.paths, &plan, |dir| {
            if remove { Ok(()) } else { stage_media(dir) }
        })
        .unwrap();
        let saved = snapshot(f._root.path());
        transaction::restore(&f.paths, &backup, true).unwrap();
        assert_eq!(snapshot(f._root.path()), saved);
        transaction::restore(&f.paths, &backup, false).unwrap();
        assert_eq!(fs::read(&f.paths.manifest).unwrap(), manifest_before);
        assert_eq!(fs::read(&f.paths.selection).unwrap(), selection_before);
        assert_eq!(
            f.paths.resources(&plan.id).map(|p| fs::read(p).ok()),
            resources_before
        );
    }
}

#[test]
fn v1_recovery_allows_historical_owned_category_repairs() {
    for repair in [
        "stale",
        "missing_category",
        "missing_subcategory",
        "missing_subcategories",
    ] {
        let f = Fixture::new();
        f.historical_install();
        edit_json(&f.paths.manifest, |v| {
            let categories = v["categories"].as_array_mut().unwrap();
            let index = categories.iter().position(|c| c["id"] == CATEGORY).unwrap();
            if repair == "missing_category" {
                categories.remove(index);
                return;
            }
            let category = &mut categories[index];
            category["future"] = json!({"keep":"nested unknown"});
            match repair {
                "stale" => {
                    category["representativeAssetID"] = json!("old representative");
                    category["previewImage"] = json!("old image");
                    category["localizedDescriptionKey"] = json!("old description");
                    category["preferredOrder"] = json!(123);
                    category["subcategories"][0]["representativeAssetID"] =
                        json!("old representative");
                    category["subcategories"][0]["preferredOrder"] = json!(123);
                    category["subcategories"][0]["future"] = json!([1, 2, 3]);
                    category["subcategories"]
                        .as_array_mut()
                        .unwrap()
                        .push(json!({"id":"other","keep":true}));
                }
                "missing_subcategory" => {
                    category["subcategories"] = json!([{"id":"other","keep":true}])
                }
                "missing_subcategories" => {
                    category.as_object_mut().unwrap().remove("subcategories");
                }
                _ => unreachable!(),
            }
        });
        let before = fs::read(&f.paths.manifest).unwrap();
        let backup = f.historical_install();
        transaction::restore(&f.paths, &backup, true).unwrap();
        transaction::restore(&f.paths, &backup, false).unwrap();
        assert_eq!(
            fs::read(&f.paths.manifest).unwrap(),
            before,
            "repair {repair}"
        );
    }
}

#[test]
fn v1_recovery_rechecks_snapshot_scope_before_each_destructive_step() {
    for stop in ["before_video", "before_thumbnail", "before_manifest"] {
        let f = Fixture::new();
        f.historical_install();
        let plan = f.plan(false);
        let backup = transaction::interrupted_fixture(&f.paths, &plan, "manifest").unwrap();
        let mut after_external_edit = None;
        let result = transaction::restore_checked_fixture(&f.paths, &backup, |point| {
            if point == stop {
                edit_json(
                    &f.paths
                        .state
                        .join("backups")
                        .join(&backup)
                        .join("before.json"),
                    |v| {
                        v["future"]["data"] = json!("changed during restoration");
                    },
                );
                after_external_edit = Some(snapshot(f._root.path()));
            }
            Ok(())
        });
        assert!(result.is_err(), "scope change accepted at {stop}");
        assert_eq!(
            snapshot(f._root.path()),
            after_external_edit.unwrap(),
            "restoration wrote after detecting changed scope at {stop}"
        );
    }
}

#[test]
fn v1_recovery_checks_saved_resource_presence_and_allows_missing_original_resources() {
    for change in ["missing_backup", "false_journal_flag"] {
        let (f, backup) = committed_fixture(true, false);
        let directory = f.paths.state.join("backups").join(&backup);
        if change == "missing_backup" {
            fs::remove_file(directory.join("old-thumbnail.png")).unwrap();
        } else {
            edit_json(&directory.join("journal.json"), |v| {
                v["old_exists"] = json!([false, false])
            });
        }
        assert_restore_refuses_without_writes(&f, &backup);
    }
    for remove in [false, true] {
        let f = Fixture::new();
        f.historical_install();
        let targets = f.paths.resources(&install::asset_id(&f.source));
        fs::remove_file(&targets[1]).unwrap();
        let before = fs::read(&f.paths.manifest).unwrap();
        let video_before = fs::read(&targets[0]).unwrap();
        let plan = f.plan(remove);
        let backup = transaction::execute_retained_fixture(&f.paths, &plan, |dir| {
            if remove { Ok(()) } else { stage_media(dir) }
        })
        .unwrap();
        transaction::restore(&f.paths, &backup, true).unwrap();
        transaction::restore(&f.paths, &backup, false).unwrap();
        assert_eq!(fs::read(&f.paths.manifest).unwrap(), before);
        assert_eq!(fs::read(&targets[0]).unwrap(), video_before);
        assert!(!targets[1].exists());
    }
}
