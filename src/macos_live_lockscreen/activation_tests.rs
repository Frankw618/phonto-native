use super::*;
use crate::macos_live_lockscreen::activation;

pub(super) fn store(id: &str) -> Vec<u8> {
    let scope = || {
        dict(vec![
            ("Desktop", aerial_record(id)),
            ("Idle", aerial_record(id)),
            (
                "FutureMetadata",
                dict(vec![("keep", plist::Value::String("unchanged".into()))]),
            ),
        ])
    };
    let root = dict(vec![
        ("SystemDefault", scope()),
        ("AllSpacesAndDisplays", scope()),
        ("Displays", dict(vec![("display-1", scope())])),
        (
            "Spaces",
            dict(vec![(
                "space-1",
                dict(vec![("Displays", dict(vec![("display-2", scope())]))]),
            )]),
        ),
        ("FutureRoot", plist::Value::String("preserve me".into())),
    ]);
    let mut bytes = Vec::new();
    root.to_writer_binary(&mut bytes).unwrap();
    bytes
}

fn fixture() -> (Fixture, String) {
    let fixture = Fixture::new();
    fixture.install();
    fs::write(&fixture.paths.selection, store("apple-asset")).unwrap();
    let id = fixture.plan(false).id;
    (fixture, id)
}

fn mutate_store(f: &Fixture, change: impl FnOnce(&mut plist::Value)) {
    let mut value =
        plist::Value::from_reader(std::io::Cursor::new(fs::read(&f.paths.selection).unwrap()))
            .unwrap();
    change(&mut value);
    let mut bytes = Vec::new();
    value.to_writer_binary(&mut bytes).unwrap();
    fs::write(&f.paths.selection, bytes).unwrap();
}

fn desktop_choice(value: &mut plist::Value) -> &mut plist::Dictionary {
    value
        .as_dictionary_mut()
        .unwrap()
        .get_mut("SystemDefault")
        .unwrap()
        .as_dictionary_mut()
        .unwrap()
        .get_mut("Desktop")
        .unwrap()
        .as_dictionary_mut()
        .unwrap()
        .get_mut("Content")
        .unwrap()
        .as_dictionary_mut()
        .unwrap()
        .get_mut("Choices")
        .unwrap()
        .as_array_mut()
        .unwrap()[0]
        .as_dictionary_mut()
        .unwrap()
}

fn configuration(value: plist::Value, encoded: bool) -> plist::Value {
    if encoded {
        let mut bytes = Vec::new();
        value.to_writer_binary(&mut bytes).unwrap();
        plist::Value::Data(bytes)
    } else {
        value
    }
}

#[test]
fn activation_rejects_hidden_choice_selection_before_change_or_unchanged_without_writing() {
    for initially_selected in [false, true] {
        for field in ["Alternate", "assetID", "selectedID", "Files"] {
            let (f, id) = fixture();
            if initially_selected {
                fs::write(&f.paths.selection, store(&id)).unwrap();
            }
            mutate_store(&f, |value| {
                let hidden = dict(vec![("Desktop", aerial_record("hidden-asset"))]);
                let extra = match field {
                    "assetID" | "selectedID" => plist::Value::String("hidden-asset".into()),
                    "Files" => plist::Value::Array(vec![hidden]),
                    _ => hidden,
                };
                desktop_choice(value).insert(field.into(), extra);
            });
            let before = snapshot(f._root.path());
            assert!(
                api::activation_result_at(&f.paths, &id, false, false).is_err(),
                "{field}, initially_selected={initially_selected}"
            );
            assert_eq!(before, snapshot(f._root.path()));
        }
    }
}

#[test]
fn activation_rejects_hidden_configuration_selection_before_change_or_unchanged_without_writing() {
    for initially_selected in [false, true] {
        for encoded in [false, true] {
            for field in ["Desktop", "assetID", "selectedID"] {
                let (f, id) = fixture();
                if initially_selected {
                    fs::write(&f.paths.selection, store(&id)).unwrap();
                }
                mutate_store(&f, |value| {
                    let primary = if initially_selected {
                        id.as_str()
                    } else {
                        "apple-asset"
                    };
                    let hidden = match field {
                        "Desktop" => aerial_record("hidden-asset"),
                        _ => plist::Value::String("hidden-asset".into()),
                    };
                    desktop_choice(value).insert(
                        "Configuration".into(),
                        configuration(
                            dict(vec![
                                ("assetID", plist::Value::String(primary.into())),
                                (
                                    "Future",
                                    plist::Value::Array(vec![dict(vec![(field, hidden)])]),
                                ),
                            ]),
                            encoded,
                        ),
                    );
                });
                let before = snapshot(f._root.path());
                assert!(
                    selection::snapshot_from_bytes(&fs::read(&f.paths.selection).unwrap())
                        .unwrap()
                        .selected("hidden-asset")
                );
                assert!(
                    api::activation_result_at(&f.paths, &id, false, false).is_err(),
                    "{field}, encoded={encoded}, initially_selected={initially_selected}"
                );
                assert_eq!(before, snapshot(f._root.path()));
            }
        }
    }
}

#[test]
fn activation_preserves_ordinary_nested_metadata_through_rollback_and_unchanged() {
    for encoded in [false, true] {
        let (f, id) = fixture();
        // UUID-looking metadata is not an extra selection identity unless its
        // field gives it selection meaning.
        let metadata = dict(vec![
            (
                "recordID",
                plist::Value::String("AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA".into()),
            ),
            (
                "Options",
                plist::Value::Array(vec![dict(vec![
                    ("label", plist::Value::String("keep".into())),
                    ("EncodedOptionValues", plist::Value::Data(vec![1, 2, 3, 4])),
                ])]),
            ),
        ]);
        mutate_store(&f, |value| {
            let choice = desktop_choice(value);
            choice.insert("FutureChoice".into(), metadata.clone());
            choice.insert(
                "Configuration".into(),
                configuration(
                    dict(vec![
                        ("assetID", plist::Value::String("apple-asset".into())),
                        ("selectedID", plist::Value::String("apple-asset".into())),
                        ("FutureConfiguration", metadata.clone()),
                    ]),
                    encoded,
                ),
            );
        });
        let before = snapshot(f._root.path());
        let plan = activation::plan(&f.paths, &id).unwrap();
        assert_eq!(before, snapshot(f._root.path()));
        let mut after = plist::Value::from_reader(std::io::Cursor::new(&plan.after)).unwrap();
        let choice = desktop_choice(&mut after);
        assert_eq!(choice["FutureChoice"], metadata);
        let config = plist::Value::from_reader(std::io::Cursor::new(
            choice["Configuration"].as_data().unwrap(),
        ))
        .unwrap();
        let config = config.as_dictionary().unwrap();
        assert_eq!(config["FutureConfiguration"], metadata);
        assert_eq!(config["assetID"].as_string(), Some(id.as_str()));
        assert_eq!(config["selectedID"].as_string(), Some(id.as_str()));
        let catalog = fs::read(&f.paths.manifest).unwrap();
        let media = paths_media(&f.paths, &id);
        assert!(
            transaction::activation_fixture(
                &f.paths,
                &plan,
                |point| {
                    if point == "after_selection" {
                        bail!("simulated selection write failure")
                    }
                    Ok(())
                },
                true,
            )
            .is_err()
        );
        assert_eq!(fs::read(&f.paths.selection).unwrap(), plan.before);
        assert_eq!(fs::read(&f.paths.manifest).unwrap(), catalog);
        assert_eq!(paths_media(&f.paths, &id), media);
        assert_eq!(transaction::backend_state(&f.paths).0, "ready");
        api::activation_result_at(&f.paths, &id, false, false).unwrap();
        let before = snapshot(f._root.path());
        let result =
            serde_json::to_value(api::activation_result_at(&f.paths, &id, false, false).unwrap())
                .unwrap();
        assert_eq!(result["status"], "unchanged");
        assert_eq!(before, snapshot(f._root.path()));
    }
}

#[test]
fn activation_rejects_hidden_selection_inside_configuration_identity_values() {
    for field in ["assetID", "selectedID"] {
        let (f, id) = fixture();
        mutate_store(&f, |value| {
            let mut config = dict(vec![("assetID", plist::Value::String(id.clone()))]);
            config.as_dictionary_mut().unwrap().insert(
                field.into(),
                dict(vec![(
                    "selectedID",
                    plist::Value::String("hidden-asset".into()),
                )]),
            );
            desktop_choice(value).insert("Configuration".into(), configuration(config, true));
        });
        let before = snapshot(f._root.path());
        assert!(
            api::activation_result_at(&f.paths, &id, false, false).is_err(),
            "{field}"
        );
        assert_eq!(before, snapshot(f._root.path()));
    }
}

#[test]
fn activation_plans_all_desktop_idle_scopes_without_writing() {
    let (f, id) = fixture();
    fs::remove_file(&f.source).unwrap();
    let before = snapshot(f._root.path());
    let plan = activation::plan(&f.paths, &id).unwrap();
    assert_eq!(plan.changed_nodes, 8);
    assert_eq!(before, snapshot(f._root.path()));
    let parsed = selection::snapshot_from_bytes(&plan.after).unwrap();
    assert!(parsed.selected(&id));
    assert!(!parsed.selected("apple-asset"));
    assert!(
        parsed
            .contexts(&id)
            .iter()
            .any(|c| c.slot == selection::Slot::ScreenSaver)
    );
    assert!(
        parsed
            .contexts(&id)
            .iter()
            .any(|c| c.scope == selection::Scope::Display)
    );
    let result = api::activation_result_at(&f.paths, &id, true, false).unwrap();
    assert_eq!(serde_json::to_value(result).unwrap()["status"], "planned");
    assert_eq!(before, snapshot(f._root.path()));
}

#[test]
fn activation_changes_selection_only_then_same_target_is_zero_write() {
    let (f, id) = fixture();
    let catalog = fs::read(&f.paths.manifest).unwrap();
    let media = paths_media(&f.paths, &id);
    let result =
        serde_json::to_value(api::activation_result_at(&f.paths, &id, false, false).unwrap())
            .unwrap();
    assert_eq!(result["status"], "activated");
    assert!(result["backup_id"].is_null());
    assert_eq!(result["cleanup"]["pending"], false);
    assert_eq!(fs::read(&f.paths.manifest).unwrap(), catalog);
    assert_eq!(paths_media(&f.paths, &id), media);
    let before = snapshot(f._root.path());
    let result =
        serde_json::to_value(api::activation_result_at(&f.paths, &id, false, false).unwrap())
            .unwrap();
    assert_eq!(result["status"], "unchanged");
    assert_eq!(result["changed_nodes"], 0);
    assert_eq!(before, snapshot(f._root.path()));
}

fn paths_media(paths: &Paths, id: &str) -> Vec<Vec<u8>> {
    paths
        .resources(id)
        .iter()
        .map(|p| fs::read(p).unwrap())
        .collect()
}

#[test]
fn activation_converts_known_image_provider_preserving_unknown_metadata() {
    let (f, id) = fixture();
    mutate_store(&f, |value| {
        let choice = value
            .as_dictionary_mut()
            .unwrap()
            .get_mut("SystemDefault")
            .unwrap()
            .as_dictionary_mut()
            .unwrap()
            .get_mut("Desktop")
            .unwrap()
            .as_dictionary_mut()
            .unwrap()
            .get_mut("Content")
            .unwrap()
            .as_dictionary_mut()
            .unwrap()
            .get_mut("Choices")
            .unwrap()
            .as_array_mut()
            .unwrap()[0]
            .as_dictionary_mut()
            .unwrap();
        choice.insert(
            "Provider".into(),
            plist::Value::String("com.apple.wallpaper.choice.image".into()),
        );
        choice.insert("Configuration".into(), plist::Value::Data(Vec::new()));
        choice.insert("FutureChoice".into(), plist::Value::String("keep".into()));
        choice.insert(
            "Files".into(),
            plist::Value::Array(vec![plist::Value::String("old image bookmark".into())]),
        );
    });
    let plan = activation::plan(&f.paths, &id).unwrap();
    let value = plist::Value::from_reader(std::io::Cursor::new(plan.after)).unwrap();
    let choice = &value.as_dictionary().unwrap()["SystemDefault"]
        .as_dictionary()
        .unwrap()["Desktop"]
        .as_dictionary()
        .unwrap()["Content"]
        .as_dictionary()
        .unwrap()["Choices"]
        .as_array()
        .unwrap()[0];
    assert_eq!(
        choice.as_dictionary().unwrap()["FutureChoice"].as_string(),
        Some("keep")
    );
    assert!(
        choice.as_dictionary().unwrap()["Files"]
            .as_array()
            .unwrap()
            .is_empty()
    );
    assert_eq!(
        value.as_dictionary().unwrap()["FutureRoot"].as_string(),
        Some("preserve me")
    );
}

#[test]
fn activation_rejects_unknown_linked_partial_and_multi_choice_shapes_without_writing() {
    for mode in [
        "linked",
        "unknown",
        "partial",
        "multiple",
        "nested",
        "unknown_root",
    ] {
        let (f, id) = fixture();
        mutate_store(&f, |value| {
            let root = value.as_dictionary_mut().unwrap();
            if mode == "unknown_root" {
                root.insert("Linked".into(), plist::Value::Boolean(true));
                return;
            }
            if mode == "nested" {
                root.insert(
                    "UnknownScope".into(),
                    dict(vec![("Desktop", aerial_record("other"))]),
                );
                return;
            }
            for scope in ["SystemDefault", "AllSpacesAndDisplays"] {
                let map = root.get_mut(scope).unwrap().as_dictionary_mut().unwrap();
                match mode {
                    "linked" => {
                        map.insert("Linked".into(), aerial_record("other"));
                    }
                    "partial" => {
                        map.remove("Idle");
                    }
                    _ => {
                        let choices = map
                            .get_mut("Desktop")
                            .unwrap()
                            .as_dictionary_mut()
                            .unwrap()
                            .get_mut("Content")
                            .unwrap()
                            .as_dictionary_mut()
                            .unwrap()
                            .get_mut("Choices")
                            .unwrap()
                            .as_array_mut()
                            .unwrap();
                        if mode == "multiple" {
                            choices.push(choices[0].clone());
                        } else {
                            choices[0].as_dictionary_mut().unwrap().insert(
                                "Provider".into(),
                                plist::Value::String("unknown.provider".into()),
                            );
                        }
                    }
                }
            }
        });
        let before = snapshot(f._root.path());
        assert!(
            api::activation_result_at(&f.paths, &id, false, false).is_err(),
            "{mode}"
        );
        assert_eq!(before, snapshot(f._root.path()), "{mode}");
    }
}

#[test]
fn activation_missing_resources_have_a_typed_wire_error_without_writes() {
    for index in 0..2 {
        let (f, id) = fixture();
        fs::remove_file(&f.paths.resources(&id)[index]).unwrap();
        let before = snapshot(f._root.path());
        let error = api::activation_result_at(&f.paths, &id, false, false).unwrap_err();
        assert_eq!(protocol::code(&error), "not_found");
        let bytes = std::sync::Arc::new(std::sync::Mutex::new(Vec::new()));
        protocol::Reporter::with_writer(true, Box::new(JsonCapture(bytes.clone())))
            .error(&error, None);
        let value: Value = serde_json::from_slice(&bytes.lock().unwrap()).unwrap();
        let expected: Value = serde_json::from_str(include_str!(
            "../../tests/fixtures/protocol/activation-missing-resource-error.json"
        ))
        .unwrap();
        assert_eq!(value, expected);
        assert_eq!(snapshot(f._root.path()), before);
    }
}

#[test]
fn activation_revalidates_missing_resources_before_and_after_selection_publication() {
    for point in ["planned", "prepared", "before_selection", "after_selection"] {
        for index in 0..2 {
            let (f, id) = fixture();
            let plan = activation::plan(&f.paths, &id).unwrap();
            let missing = &f.paths.resources(&id)[index];
            if point == "planned" {
                fs::remove_file(missing).unwrap();
            }
            let result = transaction::activation_fixture(
                &f.paths,
                &plan,
                |actual| {
                    if actual == point {
                        fs::remove_file(missing)?;
                    }
                    Ok(())
                },
                true,
            );
            let error = result.unwrap_err();
            assert_eq!(protocol::code(&error), "not_found", "{point}: {error:#}");
            assert_eq!(
                fs::read(&f.paths.selection).unwrap(),
                plan.before,
                "{point}"
            );
            assert!(!missing.exists());
            assert_eq!(transaction::backend_state(&f.paths).0, "ready");
        }
    }
}

#[test]
fn activation_rejects_missing_foreign_invalid_and_changed_owned_resources() {
    let (f, id) = fixture();
    for bad in ["invalid", "AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA"] {
        let before = snapshot(f._root.path());
        assert!(activation::plan(&f.paths, bad).is_err());
        assert_eq!(before, snapshot(f._root.path()));
    }
    fs::write(
        f.paths.resources(&id)[0].clone(),
        b"external media replacement",
    )
    .unwrap();
    let before = snapshot(f._root.path());
    assert!(activation::plan(&f.paths, &id).is_err());
    assert_eq!(before, snapshot(f._root.path()));
}

#[test]
fn activation_rejects_lock_and_post_plan_selection_or_catalog_changes() {
    let (f, id) = fixture();
    let plan = activation::plan(&f.paths, &id).unwrap();
    let lock = transaction::Lock::acquire(&f.paths).unwrap();
    assert!(transaction::execute_activation(&f.paths, &plan).is_err());
    drop(lock);
    fs::write(&f.paths.selection, store("later-user-choice")).unwrap();
    let before = snapshot(f._root.path());
    assert!(transaction::execute_activation(&f.paths, &plan).is_err());
    assert_eq!(before, snapshot(f._root.path()));
    let plan = activation::plan(&f.paths, &id).unwrap();
    let mut catalog: Value = serde_json::from_slice(&fs::read(&f.paths.manifest).unwrap()).unwrap();
    catalog["external"] = json!("later change");
    fs::write(&f.paths.manifest, serde_json::to_vec(&catalog).unwrap()).unwrap();
    let before = snapshot(f._root.path());
    assert!(transaction::execute_activation(&f.paths, &plan).is_err());
    assert_eq!(before, snapshot(f._root.path()));
}

#[test]
fn activation_interruption_blocks_other_writes_and_restores_each_checkpoint() {
    for point in ["prepared", "before_selection", "after_selection"] {
        let (f, id) = fixture();
        let plan = activation::plan(&f.paths, &id).unwrap();
        assert!(
            transaction::activation_fixture(
                &f.paths,
                &plan,
                |actual| {
                    if actual == point {
                        bail!("simulated interruption")
                    }
                    Ok(())
                },
                false
            )
            .is_err()
        );
        let (state, backup) = transaction::backend_state(&f.paths);
        assert_eq!(state, "recovery_required");
        assert!(transaction::preview_ready(&f.paths).is_err());
        let rename = install::make_rename_plan(&f.paths, &id, "other").unwrap();
        assert!(transaction::execute_rename(&f.paths, &rename).is_err());
        let backup = backup.unwrap();
        transaction::restore(&f.paths, &backup, true).unwrap();
        transaction::restore(&f.paths, &backup, false).unwrap();
        assert_eq!(fs::read(&f.paths.selection).unwrap(), plan.before);
        assert_eq!(transaction::backend_state(&f.paths).0, "ready");
    }
}

#[test]
fn activation_rolls_back_write_failure_but_preserves_external_selection_conflict() {
    let (f, id) = fixture();
    let plan = activation::plan(&f.paths, &id).unwrap();
    assert!(
        transaction::activation_fixture(
            &f.paths,
            &plan,
            |point| {
                if point == "after_selection" {
                    bail!("simulated error")
                }
                Ok(())
            },
            true
        )
        .is_err()
    );
    assert_eq!(fs::read(&f.paths.selection).unwrap(), plan.before);
    let (f, id) = fixture();
    let plan = activation::plan(&f.paths, &id).unwrap();
    let later = store("later-user-choice");
    assert!(
        transaction::activation_fixture(
            &f.paths,
            &plan,
            |point| {
                if point == "after_selection" {
                    fs::write(&f.paths.selection, &later)?;
                    bail!("external change")
                }
                Ok(())
            },
            true
        )
        .is_err()
    );
    assert_eq!(fs::read(&f.paths.selection).unwrap(), later);
    let backup = transaction::backend_state(&f.paths).1.unwrap();
    assert!(transaction::restore(&f.paths, &backup, false).is_err());
    assert_eq!(fs::read(&f.paths.selection).unwrap(), later);
}

#[test]
fn activation_cleanup_understands_terminal_journal_without_resource_proof() {
    let (f, id) = fixture();
    let plan = activation::plan(&f.paths, &id).unwrap();
    let backup = transaction::activation_fixture(&f.paths, &plan, |_| Ok(()), false).unwrap();
    assert_eq!(transaction::backend_state(&f.paths).0, "ready");
    assert!(
        transaction::validated_resources(&f.paths, &backup)
            .unwrap()
            .is_empty()
    );
    assert!(!crate::macos_live_lockscreen::cleanup::finish_transaction(&f.paths, &backup).pending);
    assert!(!f.paths.state.join("latest").exists());
}

#[test]
fn activation_recovery_rejects_tampered_scope_snapshots() {
    let (f, id) = fixture();
    let plan = activation::plan(&f.paths, &id).unwrap();
    let backup = transaction::activation_fixture(&f.paths, &plan, |_| Ok(()), false).unwrap();
    let dir = f.paths.state.join("backups").join(&backup);
    fs::write(dir.join("after.json"), store("forged-target")).unwrap();
    let before = snapshot(f._root.path());
    assert!(transaction::restore(&f.paths, &backup, false).is_err());
    assert!(transaction::validated_resources(&f.paths, &backup).is_err());
    assert_eq!(before, snapshot(f._root.path()));
}

#[test]
fn activation_capability_and_shared_fixtures_validate() {
    let (f, _) = fixture();
    assert_eq!(
        api::list_at(&f.paths).unwrap()["capabilities"]["activation_v1"],
        true
    );
    for raw in [
        include_str!("../../tests/fixtures/protocol/activation-planned.json"),
        include_str!("../../tests/fixtures/protocol/activation-unchanged.json"),
        include_str!("../../tests/fixtures/protocol/activation-activated.json"),
    ] {
        let value: Value = serde_json::from_str(raw).unwrap();
        protocol::validate_wire_value(&value).unwrap();
        let mut invalid = value.clone();
        invalid["scope"] = json!("current_display");
        assert!(protocol::validate_wire_value(&invalid).is_err());
    }
}

#[test]
fn activation_known_linked_scope_changes_both_slots_and_preserves_binding() {
    let (f, id) = fixture();
    mutate_store(&f, |value| {
        let root = value.as_dictionary_mut().unwrap();
        for key in ["SystemDefault", "AllSpacesAndDisplays"] {
            let mut linked = aerial_record("apple-asset");
            let content = linked
                .as_dictionary_mut()
                .unwrap()
                .get_mut("Content")
                .unwrap()
                .as_dictionary_mut()
                .unwrap();
            content.insert("Shuffle".into(), plist::Value::String("$null".into()));
            content.insert(
                "EncodedOptionValues".into(),
                plist::Value::Data(vec![1, 2, 3, 4]),
            );
            root.insert(
                key.into(),
                dict(vec![
                    ("Type", plist::Value::String("linked".into())),
                    ("Linked", linked),
                    ("Future", plist::Value::Boolean(true)),
                ]),
            );
        }
        root.insert("Displays".into(), dict(vec![]));
        root.insert("Spaces".into(), dict(vec![]));
    });
    let plan = activation::plan(&f.paths, &id).unwrap();
    assert_eq!(plan.changed_nodes, 2);
    let selection = selection::snapshot_from_bytes(&plan.after).unwrap();
    let contexts = selection.contexts(&id);
    assert!(contexts.iter().any(|c| c.slot == selection::Slot::Desktop));
    assert!(
        contexts
            .iter()
            .any(|c| c.slot == selection::Slot::ScreenSaver)
    );
    assert!(!contexts.iter().any(|c| c.slot == selection::Slot::Unknown));
    let output = plist::Value::from_reader(std::io::Cursor::new(&plan.after)).unwrap();
    assert_eq!(
        output.as_dictionary().unwrap()["SystemDefault"]
            .as_dictionary()
            .unwrap()["Type"]
            .as_string(),
        Some("linked")
    );
    transaction::execute_activation(&f.paths, &plan).unwrap();
    assert_eq!(activation::plan(&f.paths, &id).unwrap().changed_nodes, 0);
}

#[test]
fn activation_rejects_enabled_shuffle_even_with_a_single_aerial_choice() {
    let (f, id) = fixture();
    mutate_store(&f, |value| {
        value
            .as_dictionary_mut()
            .unwrap()
            .get_mut("SystemDefault")
            .unwrap()
            .as_dictionary_mut()
            .unwrap()
            .get_mut("Desktop")
            .unwrap()
            .as_dictionary_mut()
            .unwrap()
            .get_mut("Content")
            .unwrap()
            .as_dictionary_mut()
            .unwrap()
            .insert("Shuffle".into(), plist::Value::Boolean(true));
    });
    let before = snapshot(f._root.path());
    assert!(activation::plan(&f.paths, &id).is_err());
    assert_eq!(before, snapshot(f._root.path()));
}
