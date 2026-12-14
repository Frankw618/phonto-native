use super::*;
use crate::macos_live_lockscreen::catalog_compatibility as catalog;

const MIGRATIONS: [(u64, u64); 2] = [(1, 2), (2, 3)];

fn outdated_fixture(from: u64, to: u64) -> (Fixture, String) {
    let f = Fixture::new();
    f.install();
    let id = f.plan(false).id;
    fs::write(&f.paths.selection, activation_tests::store(&id)).unwrap();
    let plan = super::super::activation::plan(&f.paths, &id).unwrap();
    fs::write(&f.paths.selection, plan.after).unwrap();
    let mut catalog: Value = serde_json::from_slice(&fs::read(&f.paths.manifest).unwrap()).unwrap();
    catalog["version"] = json!(from);
    fs::write(&f.paths.manifest, serde_json::to_vec(&catalog).unwrap()).unwrap();
    write_version(&f.paths.system_manifest, json!(to));
    (f, id)
}

#[test]
fn catalog_compatibility_list_reports_selected_but_system_rejected_catalog() {
    for (from, to) in MIGRATIONS {
        let (f, _) = outdated_fixture(from, to);
        let before = snapshot(f._root.path());
        let list = api::list_at(&f.paths).unwrap();
        assert_eq!(list["items"][0]["resource_state"], "ready");
        assert_eq!(list["items"][0]["selection"], "selected");
        assert_eq!(list["catalog_compatibility"]["state"], "upgrade_required");
        assert_eq!(snapshot(f._root.path()), before);
    }
}

#[test]
fn catalog_compatibility_rejects_activation_even_when_selection_is_unchanged() {
    for (from, to) in MIGRATIONS {
        let (f, id) = outdated_fixture(from, to);
        let before = snapshot(f._root.path());
        let result = api::activation_result_at(&f.paths, &id, false, false);
        assert!(
            result.is_err(),
            "an already-selected asset must not hide an incompatible catalog"
        );
        assert_eq!(snapshot(f._root.path()), before);
    }
}

fn write_version(path: &Path, version: Value) {
    let mut value: Value = serde_json::from_slice(&fs::read(path).unwrap()).unwrap();
    value["version"] = version;
    fs::write(path, serde_json::to_vec(&value).unwrap()).unwrap();
}

#[test]
fn catalog_compatibility_classification_is_fail_closed_without_hiding_items() {
    for (local, system, state, eligible) in [
        (json!(1), json!(1), "compatible", false),
        (json!(2), json!(1), "compatible", false),
        (json!(2), json!(2), "compatible", false),
        (json!(1), json!(2), "upgrade_required", true),
        (json!(2), json!(3), "upgrade_required", true),
        (json!(3), json!(3), "compatible", false),
        (json!(1), json!(3), "unsupported", false),
        (json!(3), json!(1), "unsupported", false),
        (json!(3), json!(2), "unsupported", false),
        (json!(3), json!(4), "unsupported", false),
        (json!(4), json!(3), "unsupported", false),
        (json!(4), json!(4), "unsupported", false),
        (json!(0), json!(2), "unsupported", false),
        (Value::Null, json!(2), "unsupported", false),
        (json!("2"), json!(2), "unsupported", false),
        (json!(1.5), json!(2), "unsupported", false),
    ] {
        let (f, _) = outdated_fixture(1, 2);
        write_version(&f.paths.manifest, local);
        write_version(&f.paths.system_manifest, system);
        let before = snapshot(f._root.path());
        let list = api::list_at(&f.paths).unwrap();
        assert_eq!(list["items"].as_array().unwrap().len(), 1);
        assert_eq!(list["catalog_compatibility"]["state"], state);
        assert_eq!(list["catalog_compatibility"]["can_upgrade"], eligible);
        let mut wire = list;
        wire["version"] = json!(1);
        wire["type"] = json!("result");
        protocol::validate_wire_value(&wire).unwrap();
        assert_eq!(snapshot(f._root.path()), before);
    }
}

#[test]
fn catalog_compatibility_overrides_duplicates_and_unreadable_evidence_are_rejected() {
    for (from, to) in MIGRATIONS {
        for prefs in [
            json!({"AerialManifestForceLocal":true}),
            json!({"AerialManifestForceLocal":"invalid"}),
            json!({"AerialManifestLocalPathOverride":"/tmp/other"}),
            json!({"AerialManifestURLOverride":"https://example.invalid"}),
        ] {
            let (f, _) = outdated_fixture(from, to);
            fs::write(
                f.paths.catalog_preferences.as_ref().unwrap(),
                serde_json::to_vec(&prefs).unwrap(),
            )
            .unwrap();
            assert_eq!(
                catalog::inspect(&f.paths).state,
                catalog::State::Unsupported
            );
            assert!(catalog::prepare(&f.paths).is_err());
        }
        for file in ["system", "preferences", "local"] {
            let (f, _) = outdated_fixture(from, to);
            let path = match file {
                "system" => &f.paths.system_manifest,
                "preferences" => f.paths.catalog_preferences.as_ref().unwrap(),
                _ => &f.paths.manifest,
            };
            fs::write(
                path,
                b"{\"version\":1,\"version\":2,\"assets\":[],\"categories\":[]}",
            )
            .unwrap();
            assert_eq!(catalog::inspect(&f.paths).state, catalog::State::Unknown);
            assert!(catalog::prepare(&f.paths).is_err());
        }
        assert!(catalog::parse(br#"{"version":1,"unknown":{"x":1,"x":2}}"#).is_err());
    }
}

#[test]
fn catalog_upgrade_preserves_every_other_field_media_and_selection_and_retains_backup() {
    for (from, to) in MIGRATIONS {
        let (f, id) = outdated_fixture(from, to);
        let mut original: Value =
            serde_json::from_slice(&fs::read(&f.paths.manifest).unwrap()).unwrap();
        original["unknown"] = json!({"future":[true,null,{"nested":17}]});
        original["assets"].as_array_mut().unwrap().insert(
            0,
            json!({"id":"backdrop","categories":["other"],"future":{"a":1}}),
        );
        original["categories"]
            .as_array_mut()
            .unwrap()
            .push(json!({"id":"wallper","keep":[7,3]}));
        fs::write(&f.paths.manifest, serde_json::to_vec(&original).unwrap()).unwrap();
        let before = fs::read(&f.paths.manifest).unwrap();
        let selection = fs::read(&f.paths.selection).unwrap();
        let resources = f.paths.resources(&id).map(|p| fs::read(p).unwrap());
        let ownership = fs::read(f.paths.state.join("ownership.json")).unwrap();
        let initial = snapshot(f._root.path());
        let plan = catalog::prepare(&f.paths).unwrap();
        assert_eq!(snapshot(f._root.path()), initial);
        let (status, report, backup) = catalog::apply(&f.paths, &plan.report.plan_token).unwrap();
        assert_eq!(status, catalog::UpgradeStatus::Upgraded);
        assert!(report.changes_required);
        let backup = backup.unwrap();
        assert_eq!(
            transaction::backend_state(&f.paths),
            ("ready", Some(backup.clone()))
        );
        let after: Value = serde_json::from_slice(&fs::read(&f.paths.manifest).unwrap()).unwrap();
        original["version"] = json!(to);
        assert_eq!(after, original);
        assert_eq!(fs::read(&f.paths.selection).unwrap(), selection);
        assert_eq!(
            f.paths.resources(&id).map(|p| fs::read(p).unwrap()),
            resources
        );
        assert_eq!(
            fs::read(f.paths.state.join("ownership.json")).unwrap(),
            ownership
        );
        let journal: Value = serde_json::from_slice(
            &fs::read(
                f.paths
                    .state
                    .join("backups")
                    .join(&backup)
                    .join("journal.json"),
            )
            .unwrap(),
        )
        .unwrap();
        assert_eq!(journal["version"], if from == 1 { 9 } else { 10 });
        assert_eq!(journal["operation"], "catalog_upgrade");
        assert!(
            transaction::validated_resources(&f.paths, &backup)
                .unwrap()
                .is_empty()
        );
        transaction::restore(&f.paths, &backup, true).unwrap();
        transaction::restore(&f.paths, &backup, false).unwrap();
        assert_eq!(fs::read(&f.paths.manifest).unwrap(), before);
        assert_eq!(fs::read(&f.paths.selection).unwrap(), selection);
    }
}

#[test]
fn catalog_upgrade_unchanged_and_stale_tokens_are_zero_write() {
    for (local, system) in [(1, 1), (2, 1), (2, 2), (3, 3)] {
        let f = Fixture::new();
        // No state directory or operation lock exists in this fixture.
        write_version(&f.paths.manifest, json!(local));
        write_version(&f.paths.system_manifest, json!(system));
        let plan = catalog::prepare(&f.paths).unwrap();
        assert_eq!(plan.report.from_version, local);
        assert_eq!(plan.report.to_version, local);
        assert!(plan.write_context().is_err());
        let before = snapshot(f._root.path());
        let (status, _, backup) = catalog::apply(&f.paths, &plan.report.plan_token).unwrap();
        assert_eq!(status, catalog::UpgradeStatus::Unchanged);
        assert!(backup.is_none());
        assert_eq!(snapshot(f._root.path()), before);
        assert!(catalog::apply(&f.paths, "stale").is_err());
        assert_eq!(snapshot(f._root.path()), before);
    }
    for (from, to) in MIGRATIONS {
        let (f, _) = outdated_fixture(from, to);
        let plan = catalog::prepare(&f.paths).unwrap();
        write_version(&f.paths.system_manifest, json!(1));
        let before = snapshot(f._root.path());
        assert!(catalog::apply(&f.paths, &plan.report.plan_token).is_err());
        assert_eq!(snapshot(f._root.path()), before);
    }
}

#[test]
fn catalog_upgrade_rechecks_environment_before_commit_and_preserves_external_edits() {
    for (from, to) in MIGRATIONS {
        for change in ["system", "preferences", "catalog"] {
            let (f, _) = outdated_fixture(from, to);
            let plan = catalog::prepare(&f.paths).unwrap();
            let original = fs::read(&f.paths.manifest).unwrap();
            let result = transaction::catalog_upgrade_checked_fixture(&f.paths, &plan, |point| {
                if point == "applying" {
                    match change {
                        "system" => write_version(&f.paths.system_manifest, json!(4)),
                        "preferences" => fs::write(
                            f.paths.catalog_preferences.as_ref().unwrap(),
                            br#"{"AerialManifestForceLocal":true}"#,
                        )
                        .unwrap(),
                        _ => {
                            let mut v: Value = serde_json::from_slice(&original).unwrap();
                            v["external"] = json!("keep");
                            fs::write(&f.paths.manifest, serde_json::to_vec(&v).unwrap()).unwrap();
                        }
                    }
                }
                Ok(())
            });
            assert!(result.is_err());
            let current = fs::read(&f.paths.manifest).unwrap();
            if change == "catalog" {
                assert_eq!(
                    serde_json::from_slice::<Value>(&current).unwrap()["external"],
                    "keep"
                );
            } else {
                assert_eq!(current, original);
            }
        }
    }
}

#[test]
fn catalog_upgrade_rolls_back_failed_commits_and_rejects_later_changes_or_tampering() {
    for (from, to) in MIGRATIONS {
        for point in ["applying", "manifest"] {
            let (f, _) = outdated_fixture(from, to);
            let plan = catalog::prepare(&f.paths).unwrap();
            let before = plan.catalog.before.clone();
            assert!(
                transaction::catalog_upgrade_checked_fixture(&f.paths, &plan, |p| {
                    if p == point {
                        bail!("injected upgrade failure")
                    }
                    Ok(())
                })
                .is_err()
            );
            assert_eq!(fs::read(&f.paths.manifest).unwrap(), before);
        }
        for tamper in [
            "live",
            "before",
            "after",
            "evidence",
            "generation",
            "future_generation",
        ] {
            let (f, _) = outdated_fixture(from, to);
            let plan = catalog::prepare(&f.paths).unwrap();
            let (_, _, backup) = catalog::apply(&f.paths, &plan.report.plan_token).unwrap();
            let backup = backup.unwrap();
            let dir = f.paths.state.join("backups").join(&backup);
            let path = match tamper {
                "live" => f.paths.manifest.clone(),
                "before" => dir.join("before.json"),
                "after" => dir.join("after.json"),
                _ => dir.join("journal.json"),
            };
            let mut v: Value = serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
            if tamper == "generation" {
                v["version"] = json!(if from == 1 { 10 } else { 9 });
            } else if tamper == "future_generation" {
                v["version"] = json!(11);
            } else if tamper == "evidence" {
                v["catalog_upgrade"]["system_catalog"] =
                    json!("{\"version\":4,\"assets\":[],\"categories\":[]}");
            } else {
                v["future-change"] = json!(true);
            }
            fs::write(path, serde_json::to_vec(&v).unwrap()).unwrap();
            let before = snapshot(f._root.path());
            if tamper != "live" {
                assert!(transaction::validated_resources(&f.paths, &backup).is_err());
                let cleanup = super::super::cleanup::preview_backups(&f.paths).unwrap();
                assert!(
                    cleanup
                        .items
                        .iter()
                        .any(|item| item.id == format!("backups/{backup}")
                            && item.disposition == "retain")
                );
                let uninstall = super::super::uninstall::preview(&f.paths).unwrap();
                assert!(!uninstall.blockers.is_empty());
            }
            for dry_run in [true, false] {
                assert!(transaction::restore(&f.paths, &backup, dry_run).is_err());
                assert_eq!(snapshot(f._root.path()), before);
            }
        }
    }
}

#[test]
fn catalog_compatibility_import_skip_is_rejected_before_probing_or_writing() {
    for (from, to) in MIGRATIONS {
        let (f, _) = outdated_fixture(from, to);
        let before = snapshot(f._root.path());
        let error = api::import_at(
            &f.paths,
            skip_options(f.source.clone()),
            |_| panic!("incompatible import must stop before probing"),
            false,
        )
        .unwrap_err();
        assert!(format!("{error:#}").contains("older wallpaper catalog"));
        assert_eq!(snapshot(f._root.path()), before);
    }
}

#[test]
fn catalog_compatibility_import_rechecks_after_media_staging() {
    let f = Fixture::new();
    let plan = f.plan(false);
    let original = plan.before.clone();
    let result = transaction::execute(&f.paths, &plan, |dir| {
        stage_media(dir)?;
        write_version(&f.paths.system_manifest, json!(3));
        Ok(())
    });
    assert!(result.is_err());
    assert_eq!(fs::read(&f.paths.manifest).unwrap(), original);
    assert!(f.paths.resources(&plan.id).iter().all(|p| !p.exists()));
}

#[test]
fn catalog_protocol_fixtures_and_invalid_outcomes() {
    for text in [
        include_str!("../../tests/fixtures/protocol/list-catalog-compatible.json"),
        include_str!("../../tests/fixtures/protocol/list-catalog-compatible-v3.json"),
        include_str!("../../tests/fixtures/protocol/list-catalog-upgrade-required.json"),
        include_str!("../../tests/fixtures/protocol/list-catalog-upgrade-required-v3.json"),
        include_str!("../../tests/fixtures/protocol/list-catalog-unsupported.json"),
        include_str!("../../tests/fixtures/protocol/list-catalog-unknown.json"),
        include_str!("../../tests/fixtures/protocol/catalog-upgrade-planned.json"),
        include_str!("../../tests/fixtures/protocol/catalog-upgrade-planned-v3.json"),
        include_str!("../../tests/fixtures/protocol/catalog-upgrade-upgraded.json"),
        include_str!("../../tests/fixtures/protocol/catalog-upgrade-upgraded-v3.json"),
        include_str!("../../tests/fixtures/protocol/catalog-upgrade-unchanged.json"),
        include_str!("../../tests/fixtures/protocol/catalog-upgrade-unchanged-v3.json"),
        include_str!("../../tests/fixtures/protocol/error-catalog-incompatible.json"),
    ] {
        protocol::validate_wire_value(&serde_json::from_str(text).unwrap()).unwrap();
    }
    let base: Value = serde_json::from_str(include_str!(
        "../../tests/fixtures/protocol/catalog-upgrade-upgraded.json"
    ))
    .unwrap();
    for (key, value) in [
        ("from_version", json!(2)),
        ("to_version", json!(3)),
        ("changes_required", json!(false)),
        ("plan_token", json!("")),
    ] {
        let mut invalid = base.clone();
        invalid["report"][key] = value;
        assert!(protocol::validate_wire_value(&invalid).is_err());
    }
    let mut invalid = base;
    invalid["backup_id"] = Value::Null;
    assert!(protocol::validate_wire_value(&invalid).is_err());
    let base: Value = serde_json::from_str(include_str!(
        "../../tests/fixtures/protocol/list-catalog-compatible.json"
    ))
    .unwrap();
    for field in [
        "state",
        "local_version",
        "system_version",
        "can_upgrade",
        "detail",
    ] {
        let mut invalid = base.clone();
        invalid["catalog_compatibility"]
            .as_object_mut()
            .unwrap()
            .remove(field);
        assert!(protocol::validate_wire_value(&invalid).is_err());
    }
}

#[test]
fn catalog_upgrade_changes_only_the_root_version_byte_for_all_json_spellings() {
    for (from, to) in MIGRATIONS {
        for text in [
            r#"{"version":$VERSION,"assets":[],"categories":[]}"#,
            "{\n  \"assets\" : [], \n\t\"version\" : $VERSION , \"categories\":[]\n}\n",
            r#"{"assets":[],"categories":[],"version":$VERSION}"#,
            r#"{"assets":[],"ver\u0073ion":$VERSION,"categories":[]}"#,
            r#"{"nested":{"version":17},"text":"\"version\":1","version":$VERSION,"assets":[],"categories":[]}"#,
            r#"{"huge":1844674407370955161600001,"exponent":1.23400e-09,"negative_zero":-0.0,"assets":[],"version":$VERSION,"categories":[]}"#,
        ] {
            let text = text.replace("$VERSION", &from.to_string());
            let f = Fixture::new();
            write_version(&f.paths.system_manifest, json!(to));
            fs::write(&f.paths.manifest, text.as_bytes()).unwrap();
            let plan = catalog::prepare(&f.paths).unwrap();
            let before = &plan.catalog.before;
            let after = &plan.catalog.after;
            assert_eq!(before.len(), after.len());
            let differences: Vec<_> = before.iter().zip(after).filter(|(a, b)| a != b).collect();
            assert_eq!(
                differences,
                vec![(&(b'0' + from as u8), &(b'0' + to as u8))]
            );
            assert_eq!(catalog::parse(before).unwrap()["version"], from);
            assert_eq!(catalog::parse(after).unwrap()["version"], to);
            catalog::validate_snapshots(CATEGORY, before, after, plan.write_context().unwrap())
                .unwrap();
        }
    }
}

#[test]
fn catalog_upgrade_interrupted_phases_recover_and_cleanup_accepts_reviewed_generations() {
    for (from, to) in MIGRATIONS {
        for phase in ["prepared", "applying", "rolling_back", "committed"] {
            let (f, _) = outdated_fixture(from, to);
            let plan = catalog::prepare(&f.paths).unwrap();
            let (_, _, backup) = catalog::apply(&f.paths, &plan.report.plan_token).unwrap();
            let backup = backup.unwrap();
            let journal_path = f
                .paths
                .state
                .join("backups")
                .join(&backup)
                .join("journal.json");
            let mut journal: Value =
                serde_json::from_slice(&fs::read(&journal_path).unwrap()).unwrap();
            journal["phase"] = json!(phase);
            fs::write(journal_path, serde_json::to_vec(&journal).unwrap()).unwrap();
            if matches!(phase, "prepared" | "rolling_back") {
                fs::write(&f.paths.manifest, &plan.catalog.before).unwrap();
            }
            transaction::restore(&f.paths, &backup, true).unwrap();
            transaction::restore(&f.paths, &backup, false).unwrap();
            assert_eq!(fs::read(&f.paths.manifest).unwrap(), plan.catalog.before);
        }
        let (f, _) = outdated_fixture(from, to);
        let plan = catalog::prepare(&f.paths).unwrap();
        let (_, _, backup) = catalog::apply(&f.paths, &plan.report.plan_token).unwrap();
        let backup = backup.unwrap();
        let current = fs::read(&f.paths.manifest).unwrap();
        let report = super::super::cleanup::preview_backups(&f.paths).unwrap();
        super::super::cleanup::apply(&f.paths, &report.plan_token).unwrap();
        assert!(!f.paths.state.join("backups").join(backup).exists());
        assert_eq!(fs::read(&f.paths.manifest).unwrap(), current);
    }
}
