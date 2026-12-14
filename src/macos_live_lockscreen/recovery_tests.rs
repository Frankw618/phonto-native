//! Catalog transactions, selection protection and recovery regressions.

use super::*;

#[test]
fn preserves_other_providers_and_unknown_json_exactly_as_values() {
    let f = Fixture::new();
    let before: Value = serde_json::from_slice(&fs::read(&f.paths.manifest).unwrap()).unwrap();
    let plan = f.plan(false);
    let after: Value = serde_json::from_slice(&plan.after).unwrap();
    assert_eq!(after["assets"][0], before["assets"][0]);
    assert_eq!(after["categories"][0], before["categories"][0]);
    assert_eq!(after["future"], before["future"]);
    assert_eq!(after["assets"][1]["includeInShuffle"], false);
    assert_eq!(after["categories"][1]["localizedNameKey"], "Phonto");
}

#[test]
fn multiple_imports_keep_distinct_tiles_and_repair_representative() {
    let f = Fixture::new();
    f.historical_install();
    let second = f._root.path().join("second.mp4");
    fs::write(&second, b"second").unwrap();
    let plan = install::make_plan(&f.paths, &second, None, false).unwrap();
    transaction::execute_retained_fixture(&f.paths, &plan, stage_media).unwrap();
    let catalog: Value = serde_json::from_slice(&fs::read(&f.paths.manifest).unwrap()).unwrap();
    assert_eq!(catalog["assets"].as_array().unwrap().len(), 3);
    let remove = install::make_plan(&f.paths, &second, None, true).unwrap();
    transaction::execute_retained_fixture(&f.paths, &remove, |_| Ok(())).unwrap();
    install::verify_installed(&f.paths, &install::asset_id(&f.source)).unwrap();
}

#[test]
fn dry_run_and_verify_have_no_filesystem_side_effects() {
    let f = Fixture::new();
    let options = |json, remove, dry_run, verify| super::api::ImportOptions {
        video: f.source.clone(),
        name: None,
        remove,
        dry_run,
        verify,
        edit: Default::default(),
        if_exists: super::api::IfExists::Replace,
        source_token: None,
        expected_variant: None,
        json,
    };
    let before = snapshot(f._root.path());
    for json in [false, true] {
        super::api::import_at(
            &f.paths,
            options(json, false, true, false),
            |_| Ok(fake_source_info()),
            false,
        )
        .unwrap();
        assert_eq!(
            snapshot(f._root.path()),
            before,
            "import dry-run, json={json}"
        );
    }
    f.historical_install();
    let before = snapshot(f._root.path());
    for json in [false, true] {
        super::api::import_at(
            &f.paths,
            options(json, false, false, true),
            |_| bail!("verification must not probe the source"),
            false,
        )
        .unwrap();
        assert_eq!(snapshot(f._root.path()), before, "verify, json={json}");
        super::api::import_at(
            &f.paths,
            options(json, true, true, false),
            |_| bail!("removal must not probe the source"),
            false,
        )
        .unwrap();
        assert_eq!(
            snapshot(f._root.path()),
            before,
            "remove dry-run, json={json}"
        );
    }
}

#[test]
fn deletion_of_selected_asset_is_refused_without_changes() {
    let f = Fixture::new();
    f.historical_install();
    fs::write(
        &f.paths.selection,
        selection_bytes(&install::asset_id(&f.source), "Linked"),
    )
    .unwrap();
    let before = snapshot(f._root.path());
    assert!(install::make_plan(&f.paths, &f.source, None, true).is_err());
    assert_eq!(snapshot(f._root.path()), before);
}

#[test]
fn failed_staging_preserves_existing_resources_and_latest_backup() {
    let f = Fixture::new();
    let id = f.historical_install();
    let before = fs::read(&f.paths.manifest).unwrap();
    let resources = f.paths.resources(&install::asset_id(&f.source));
    let video = fs::read(&resources[0]).unwrap();
    let result = transaction::execute_retained_fixture(&f.paths, &f.plan(false), |dir| {
        fs::write(dir.join("new-video.mov"), b"partial")?;
        bail!("simulated encoder failure")
    });
    assert!(result.is_err());
    assert_eq!(fs::read(&f.paths.manifest).unwrap(), before);
    assert_eq!(fs::read(&resources[0]).unwrap(), video);
    assert_eq!(
        fs::read_to_string(f.paths.state.join("latest")).unwrap(),
        id
    );
}

#[test]
fn external_manifest_change_during_staging_is_not_overwritten() {
    let f = Fixture::new();
    let plan = f.plan(false);
    let mut external: Value = serde_json::from_slice(&plan.before).unwrap();
    external["added-by-apple"] = json!(true);
    let bytes = serde_json::to_vec(&external).unwrap();
    let result = transaction::execute_retained_fixture(&f.paths, &plan, |dir| {
        stage_media(dir)?;
        fs::write(&f.paths.manifest, &bytes)?;
        Ok(())
    });
    assert!(result.is_err());
    assert_eq!(fs::read(&f.paths.manifest).unwrap(), bytes);
    assert!(!f.paths.resources(&plan.id)[0].exists());
}

#[test]
fn commit_failures_restore_both_resources_and_manifest() {
    for stop in ["video", "thumbnail", "manifest"] {
        let f = Fixture::new();
        f.historical_install();
        let before = fs::read(&f.paths.manifest).unwrap();
        let targets = f.paths.resources(&install::asset_id(&f.source));
        let old = [
            fs::read(&targets[0]).unwrap(),
            fs::read(&targets[1]).unwrap(),
        ];
        assert!(transaction::failing_fixture(&f.paths, &f.plan(false), stop).is_err());
        assert_eq!(fs::read(&f.paths.manifest).unwrap(), before);
        for (i, p) in targets.iter().enumerate() {
            assert_eq!(fs::read(p).unwrap(), old[i]);
        }
    }
}

#[test]
fn failed_stderr_preserves_transaction_rollback_commit_and_cleanup_outcomes() {
    const CHILD_ROOT: &str = "PHONTO_TEST_FAILED_STDERR_ROOT";
    const CHILD_SOURCE: &str = "PHONTO_TEST_FAILED_STDERR_SOURCE";
    if let Some(root) = std::env::var_os(CHILD_ROOT) {
        let root = PathBuf::from(root);
        let paths = Paths::new(root.clone());
        let source = PathBuf::from(std::env::var_os(CHILD_SOURCE).unwrap());
        let before = fs::read(&paths.manifest).unwrap();
        let selection = fs::read(&paths.selection).unwrap();
        let targets = paths.resources(&install::asset_id(&source));
        let original = targets.each_ref().map(|path| fs::read(path).unwrap());

        for stop in ["video", "thumbnail", "manifest"] {
            let plan = install::make_plan(&paths, &source, None, false).unwrap();
            let error = transaction::failing_fixture(&paths, &plan, stop).unwrap_err();
            let message = format!("{error:#}");
            assert!(message.contains("injected commit failure"), "{message}");
            assert!(message.contains("was rolled back"), "{message}");
            assert_eq!(fs::read(&paths.manifest).unwrap(), before);
            assert_eq!(fs::read(&paths.selection).unwrap(), selection);
            assert_eq!(targets.each_ref().map(|p| fs::read(p).unwrap()), original);
            assert_eq!(transaction::backend_state(&paths), ("ready", None));
        }

        // The API's probe timing also must preserve its successful zero-write result.
        let before_skip = snapshot(&root);
        api::import_at(
            &paths,
            skip_options(source.clone()),
            |_| Ok(fake_source_info()),
            false,
        )
        .unwrap();
        assert_eq!(snapshot(&root), before_skip);

        let plan = install::make_plan(&paths, &source, None, false).unwrap();
        transaction::execute(&paths, &plan, stage_media).unwrap();
        assert_eq!(transaction::backend_state(&paths), ("ready", None));

        // A terminal cleanup diagnostic must retain the committed outcome as well.
        let id = transaction::execute_retained_fixture(&paths, &plan, stage_media).unwrap();
        fs::write(
            paths.state.join("backups").join(&id).join("unexpected"),
            b"retain",
        )
        .unwrap();
        let before_cleanup = snapshot(&root);
        assert!(super::super::cleanup::finish_transaction(&paths, &id).pending);
        assert_eq!(snapshot(&root), before_cleanup);
        assert_eq!(fs::read(&paths.manifest).unwrap(), plan.after);
        assert_eq!(transaction::backend_state(&paths).0, "ready");
        return;
    }

    let fixture = Fixture::new();
    fixture.install();
    // Only this test subprocess gets a disconnected stderr. Other parallel tests
    // keep their descriptors; no wallpaper processes or real library are involved.
    let (stderr, reader) = std::os::unix::net::UnixStream::pair().unwrap();
    drop(reader);
    let test_name = std::thread::current().name().unwrap().to_owned();
    let output = std::process::Command::new(std::env::current_exe().unwrap())
        .args(["--exact", &test_name, "--nocapture"])
        .env(CHILD_ROOT, fixture._root.path())
        .env(CHILD_SOURCE, &fixture.source)
        .stderr(std::process::Stdio::from(std::os::fd::OwnedFd::from(
            stderr,
        )))
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "transaction fixture failed with disconnected stderr: {}; backend state: {:?}\n{}",
        output.status,
        transaction::backend_state(&fixture.paths),
        String::from_utf8_lossy(&output.stdout)
    );
    assert!(String::from_utf8_lossy(&output.stdout).contains("1 passed; 0 failed"));
}

#[test]
fn interrupted_steps_can_be_recovered_after_process_restart() {
    for stop in ["video", "thumbnail", "manifest"] {
        let f = Fixture::new();
        let before = fs::read(&f.paths.manifest).unwrap();
        let plan = f.plan(false);
        let id = transaction::interrupted_fixture(&f.paths, &plan, stop).unwrap();
        assert!(transaction::execute_retained_fixture(&f.paths, &plan, stage_media).is_err());
        transaction::restore(&f.paths, &id, false).unwrap();
        assert_eq!(fs::read(&f.paths.manifest).unwrap(), before);
        for p in f.paths.resources(&plan.id) {
            assert!(!p.exists());
        }
    }
}

#[test]
fn restore_is_latest_only_and_refuses_later_catalog_or_resource_changes() {
    let f = Fixture::new();
    let first = f.historical_install();
    let second = f.historical_install();
    assert!(transaction::restore(&f.paths, &first, true).is_err());
    let before = snapshot(f._root.path());
    transaction::restore(&f.paths, &second, true).unwrap();
    assert_eq!(snapshot(f._root.path()), before);
    fs::write(
        &f.paths.resources(&install::asset_id(&f.source))[0],
        b"external edit",
    )
    .unwrap();
    assert!(transaction::restore(&f.paths, &second, false).is_err());
    let f = Fixture::new();
    let id = f.historical_install();
    let mut bytes = fs::read(&f.paths.manifest).unwrap();
    bytes.push(b' ');
    fs::write(&f.paths.manifest, &bytes).unwrap();
    assert!(transaction::restore(&f.paths, &id, false).is_err());
    assert_eq!(fs::read(&f.paths.manifest).unwrap(), bytes);
}

#[test]
fn restore_fresh_install_refuses_a_now_selected_wallpaper() {
    let f = Fixture::new();
    let id = f.historical_install();
    fs::write(
        &f.paths.selection,
        selection_bytes(&install::asset_id(&f.source), "Desktop"),
    )
    .unwrap();
    let before = snapshot(f._root.path());
    assert!(transaction::restore(&f.paths, &id, false).is_err());
    assert_eq!(snapshot(f._root.path()), before);
}

#[test]
fn collisions_and_symlink_targets_are_rejected() {
    let f = Fixture::new();
    let id = install::asset_id(&f.source);
    let mut value: Value = serde_json::from_slice(&fs::read(&f.paths.manifest).unwrap()).unwrap();
    value["assets"][0]["id"] = json!(id);
    fs::write(&f.paths.manifest, serde_json::to_vec(&value).unwrap()).unwrap();
    assert!(install::make_plan(&f.paths, &f.source, None, false).is_err());
    let f = Fixture::new();
    fs::create_dir_all(&f.paths.videos).unwrap();
    std::os::unix::fs::symlink(
        &f.source,
        &f.paths.resources(&install::asset_id(&f.source))[0],
    )
    .unwrap();
    assert!(install::make_plan(&f.paths, &f.source, None, false).is_err());
}

#[test]
fn removing_last_owned_asset_removes_only_phonto_category() {
    let f = Fixture::new();
    f.historical_install();
    let plan = f.plan(true);
    let catalog: Value = serde_json::from_slice(&plan.after).unwrap();
    assert!(
        catalog["categories"]
            .as_array()
            .unwrap()
            .iter()
            .all(|c| c["id"].as_str() != Some(CATEGORY))
    );
    assert_eq!(catalog["categories"][0]["id"], "apple-category");
}

#[test]
fn failed_restore_dry_run_does_not_create_state_directories() {
    let f = Fixture::new();
    let before = snapshot(f._root.path());
    assert!(transaction::restore(&f.paths, "txn-no-such-backup", true).is_err());
    assert_eq!(snapshot(f._root.path()), before);
}

#[test]
fn cooperative_lock_rejects_a_second_writer() {
    let f = Fixture::new();
    fs::create_dir_all(&f.paths.state).unwrap();
    let lock = fs::OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .open(f.paths.state.join("operation.lock"))
        .unwrap();
    lock.try_lock().unwrap();
    assert!(transaction::execute_retained_fixture(&f.paths, &f.plan(false), stage_media).is_err());
    assert!(!f.paths.state.join("latest").exists());
}

#[test]
fn unowned_resource_created_after_planning_is_never_overwritten() {
    let f = Fixture::new();
    let plan = f.plan(false);
    fs::create_dir_all(&f.paths.videos).unwrap();
    let target = f.paths.resources(&plan.id)[0].clone();
    fs::write(&target, b"unrelated bytes").unwrap();
    assert!(transaction::execute_retained_fixture(&f.paths, &plan, stage_media).is_err());
    assert_eq!(fs::read(&target).unwrap(), b"unrelated bytes");
}

#[test]
fn legacy_imports_list_and_delete_by_id_without_the_source_file() {
    let f = Fixture::new();
    f.historical_install();
    let id = install::asset_id(&f.source);
    fs::remove_file(&f.source).unwrap();
    let before = snapshot(f._root.path());
    let library = super::api::list_at(&f.paths).unwrap();
    assert_eq!(snapshot(f._root.path()), before);
    assert_eq!(library["items"][0]["id"], id);
    assert_eq!(library["items"][0]["can_delete"], true);
    let reporter = super::protocol::Reporter::with_writer(true, Box::new(std::io::sink()));
    super::api::remove_at(&f.paths, &id, false, &reporter, false).unwrap();
    assert!(
        super::api::list_at(&f.paths).unwrap()["items"]
            .as_array()
            .unwrap()
            .is_empty()
    );
}

#[test]
fn skip_validates_existing_media_without_creating_a_backup_or_refreshing() {
    let f = Fixture::new();
    f.historical_install();
    let before = snapshot(f._root.path());
    super::api::import_at(
        &f.paths,
        skip_options(f.source.clone()),
        |_| Ok(fake_source_info()),
        false,
    )
    .unwrap();
    assert_eq!(snapshot(f._root.path()), before);
    let target = f.paths.resources(&install::asset_id(&f.source))[0].clone();
    fs::write(target, b"broken movie").unwrap();
    let before = snapshot(f._root.path());
    let error = super::api::import_at(
        &f.paths,
        skip_options(f.source.clone()),
        |_| Ok(fake_source_info()),
        false,
    )
    .unwrap_err();
    assert_eq!(super::protocol::code(&error), "validation_failed");
    assert_eq!(snapshot(f._root.path()), before);
}

#[test]
fn selected_wallpaper_renames_after_source_deletion_without_touching_media_or_selection() {
    let f = Fixture::new();
    f.historical_install();
    let id = install::asset_id(&f.source);
    fs::remove_file(&f.source).unwrap();
    let selected = selection_bytes(&id, "Linked");
    fs::write(&f.paths.selection, &selected).unwrap();
    let mut before: Value = serde_json::from_slice(&fs::read(&f.paths.manifest).unwrap()).unwrap();
    before["assets"][1]["pointsOfInterest"] = json!({"1":"keep this native metadata"});
    before["assets"][1]["includeInShuffle"] = json!(true);
    before["assets"].as_array_mut().unwrap().reverse();
    fs::write(&f.paths.manifest, serde_json::to_vec(&before).unwrap()).unwrap();
    let media = media_identity(&f.paths, &id);
    let library = super::api::list_at(&f.paths).unwrap();
    assert_eq!(library["items"][0]["can_delete"], false);
    assert_eq!(library["items"][0]["can_rename"], true);
    let name = "  -- 星光 \"壁纸\" — 甲  ";
    let plan = install::make_rename_plan(&f.paths, &id, name).unwrap();
    let backup = transaction::execute_rename_retained_fixture(&f.paths, &plan).unwrap();
    let after: Value = serde_json::from_slice(&fs::read(&f.paths.manifest).unwrap()).unwrap();
    assert_eq!(after["assets"][0]["accessibilityLabel"], name.trim());
    assert_eq!(after["assets"][0]["localizedNameKey"], name.trim());
    assert_eq!(
        without_names(before.clone(), &id),
        without_names(after, &id)
    );
    assert_eq!(media_identity(&f.paths, &id), media);
    assert_eq!(fs::read(&f.paths.selection).unwrap(), selected);
    let directory = f.paths.state.join("backups").join(&backup);
    let mut files: Vec<_> = fs::read_dir(&directory)
        .unwrap()
        .map(|entry| entry.unwrap().file_name())
        .collect();
    files.sort();
    assert_eq!(files, ["after.json", "before.json", "journal.json"]);
    let journal: Value =
        serde_json::from_slice(&fs::read(directory.join("journal.json")).unwrap()).unwrap();
    assert_eq!(journal["version"], 2);
    assert_eq!(journal["operation"], "rename");
    transaction::restore(&f.paths, &backup, false).unwrap();
    assert_eq!(
        serde_json::from_slice::<Value>(&fs::read(&f.paths.manifest).unwrap()).unwrap(),
        before
    );
    assert_eq!(media_identity(&f.paths, &id), media);
    assert_eq!(fs::read(&f.paths.selection).unwrap(), selected);
}

#[test]
fn rename_noop_dry_run_and_blank_names_never_mutate_state() {
    let f = Fixture::new();
    f.historical_install();
    let id = install::asset_id(&f.source);
    let name = f.source.file_stem().unwrap().to_string_lossy().to_string();
    let before = snapshot(f._root.path());
    let reporter = super::protocol::Reporter::with_writer(true, Box::new(std::io::sink()));
    super::api::rename_at(
        &f.paths,
        &id,
        &format!("  {name}  "),
        false,
        &reporter,
        false,
    )
    .unwrap();
    assert_eq!(snapshot(f._root.path()), before);
    let reporter = super::protocol::Reporter::with_writer(true, Box::new(std::io::sink()));
    super::api::rename_at(&f.paths, &id, "另一个名字", true, &reporter, false).unwrap();
    assert_eq!(snapshot(f._root.path()), before);
    for name in ["", " \t\n "] {
        let error = install::make_rename_plan(&f.paths, &id, name)
            .err()
            .unwrap();
        assert_eq!(super::protocol::code(&error), "invalid_name");
    }
    assert_eq!(snapshot(f._root.path()), before);
    fs::write(&f.paths.selection, b"unreadable selection format").unwrap();
    let library = super::api::list_at(&f.paths).unwrap();
    assert_eq!(library["items"][0]["can_rename"], true);
    assert_eq!(library["items"][0]["can_delete"], false);
    assert!(install::make_rename_plan(&f.paths, &id, "仍可改名").is_ok());
}

#[test]
fn rename_conflicts_preserve_external_catalog_updates() {
    let f = Fixture::new();
    f.historical_install();
    let id = install::asset_id(&f.source);
    let plan = install::make_rename_plan(&f.paths, &id, "新名字").unwrap();
    let mut external: Value = serde_json::from_slice(&plan.before).unwrap();
    external["other-app-update"] = json!("must survive");
    let bytes = serde_json::to_vec(&external).unwrap();
    let error = transaction::rename_checked_fixture(&f.paths, &plan, |point| {
        if point == "applying" {
            fs::write(&f.paths.manifest, &bytes)?;
        }
        Ok(())
    })
    .unwrap_err();
    assert_eq!(super::protocol::code(&error), "catalog_changed");
    assert_eq!(fs::read(&f.paths.manifest).unwrap(), bytes);
    assert_eq!(transaction::backend_state(&f.paths).0, "ready");
    assert!(transaction::execute_rename_retained_fixture(&f.paths, &plan).is_err());
    assert_eq!(fs::read(&f.paths.manifest).unwrap(), bytes);
}

#[test]
fn rename_failure_and_interruption_restore_only_names() {
    for stop in ["prepared", "applying", "manifest"] {
        let f = Fixture::new();
        f.historical_install();
        let id = install::asset_id(&f.source);
        fs::write(&f.paths.selection, selection_bytes(&id, "Desktop")).unwrap();
        let plan = install::make_rename_plan(&f.paths, &id, "恢复测试").unwrap();
        let media = media_identity(&f.paths, &id);
        let backup = transaction::interrupted_rename_fixture(&f.paths, &plan, stop).unwrap();
        assert_eq!(transaction::backend_state(&f.paths).0, "recovery_required");
        assert!(transaction::execute_rename_retained_fixture(&f.paths, &plan).is_err());
        transaction::restore(&f.paths, &backup, false).unwrap();
        assert_eq!(fs::read(&f.paths.manifest).unwrap(), plan.before);
        assert_eq!(media_identity(&f.paths, &id), media);
    }
    let f = Fixture::new();
    f.historical_install();
    let id = install::asset_id(&f.source);
    let plan = install::make_rename_plan(&f.paths, &id, "回滚测试").unwrap();
    let media = media_identity(&f.paths, &id);
    assert!(
        transaction::rename_checked_fixture(&f.paths, &plan, |point| {
            if point == "manifest" {
                bail!("injected failure after name commit");
            }
            Ok(())
        })
        .is_err()
    );
    assert_eq!(fs::read(&f.paths.manifest).unwrap(), plan.before);
    assert_eq!(media_identity(&f.paths, &id), media);
}

#[test]
fn rename_restore_ignores_media_changes_but_rejects_later_manifest_changes() {
    let f = Fixture::new();
    f.historical_install();
    let id = install::asset_id(&f.source);
    let plan = install::make_rename_plan(&f.paths, &id, "改名").unwrap();
    let backup = transaction::execute_rename_retained_fixture(&f.paths, &plan).unwrap();
    let video = &f.paths.resources(&id)[0];
    fs::write(video, b"external media update").unwrap();
    transaction::restore(&f.paths, &backup, false).unwrap();
    assert_eq!(fs::read(video).unwrap(), b"external media update");
    let plan = install::make_rename_plan(&f.paths, &id, "再改名").unwrap();
    let backup = transaction::execute_rename_retained_fixture(&f.paths, &plan).unwrap();
    let mut bytes = fs::read(&f.paths.manifest).unwrap();
    bytes.push(b' ');
    fs::write(&f.paths.manifest, &bytes).unwrap();
    assert!(transaction::restore(&f.paths, &backup, false).is_err());
    assert_eq!(fs::read(&f.paths.manifest).unwrap(), bytes);
}

#[test]
fn version_one_resource_backups_still_restore() {
    let f = Fixture::new();
    let before = fs::read(&f.paths.manifest).unwrap();
    let backup = f.historical_install();
    let path = f
        .paths
        .state
        .join("backups")
        .join(&backup)
        .join("journal.json");
    let mut journal: Value = serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
    assert_eq!(journal["version"], 11);
    journal["version"] = json!(1);
    journal.as_object_mut().unwrap().remove("repair_identity");
    journal.as_object_mut().unwrap().remove("ownership");
    fs::write(&path, serde_json::to_vec(&journal).unwrap()).unwrap();
    let journal: Value = serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
    assert_eq!(journal["version"], 1);
    assert!(journal.get("operation").is_none());
    transaction::restore(&f.paths, &backup, false).unwrap();
    assert_eq!(fs::read(&f.paths.manifest).unwrap(), before);
}

#[test]
fn rename_cli_preserves_dash_unicode_and_quote_names() {
    use clap::Parser;
    let id = "EA714DFC-D75A-588E-AAC4-F79086C50A4E";
    let name = "-- 星光 \"壁纸\" — 新名称";
    let args = crate::Args::try_parse_from([
        "phonto",
        "rename-lockscreen-wallpaper",
        id,
        "--name",
        name,
        "--json",
        "--dry-run",
    ])
    .unwrap();
    assert!(args.json);
    match args.command.unwrap() {
        crate::Command::RenameLockscreenWallpaper {
            id: actual,
            name: actual_name,
            dry_run,
        } => {
            assert_eq!(actual, id);
            assert_eq!(actual_name, name);
            assert!(dry_run);
        }
        _ => panic!("parsed the wrong command"),
    }
}

#[test]
fn deletion_commit_failures_restore_resources_and_manifest_at_each_checkpoint() {
    for stop in ["applying", "video", "thumbnail", "manifest"] {
        let f = Fixture::new();
        f.historical_install();
        let plan = f.plan(true);
        let before = published_library_bytes(&f.paths, &plan.id);
        let selection = fs::read(&f.paths.selection).unwrap();
        let source = fs::read(&f.source).unwrap();
        let error = transaction::deletion_checked_fixture(&f.paths, &plan, |point| {
            if point == stop {
                bail!("injected delete failure at {stop}");
            }
            Ok(())
        })
        .unwrap_err();
        assert!(format!("{error:#}").contains("injected delete failure"));
        assert_eq!(
            published_library_bytes(&f.paths, &plan.id),
            before,
            "{stop}"
        );
        assert_eq!(fs::read(&f.paths.selection).unwrap(), selection, "{stop}");
        assert_eq!(fs::read(&f.source).unwrap(), source, "{stop}");
        assert_eq!(transaction::backend_state(&f.paths).0, "ready", "{stop}");
    }
}

#[test]
fn interrupted_deletions_restore_resources_and_manifest_at_each_checkpoint() {
    for stop in ["applying", "video", "thumbnail", "manifest"] {
        let f = Fixture::new();
        f.historical_install();
        let plan = f.plan(true);
        let before = published_library_bytes(&f.paths, &plan.id);
        let selection = fs::read(&f.paths.selection).unwrap();
        let source = fs::read(&f.source).unwrap();
        // This leaves an on-disk journal in the interrupted state; it does not
        // claim to simulate process termination or filesystem power loss.
        let backup = transaction::interrupted_fixture(&f.paths, &plan, stop).unwrap();
        let targets = f.paths.resources(&plan.id);
        assert_eq!(targets[0].exists(), stop == "applying", "{stop}");
        assert_eq!(
            targets[1].exists(),
            matches!(stop, "applying" | "video"),
            "{stop}"
        );
        assert_eq!(
            fs::read(&f.paths.manifest).unwrap(),
            if stop == "manifest" {
                &plan.after
            } else {
                &plan.before
            }
            .clone(),
            "{stop}"
        );
        assert_eq!(
            transaction::backend_state(&f.paths).0,
            "recovery_required",
            "{stop}"
        );
        assert!(transaction::execute_retained_fixture(&f.paths, &plan, |_| Ok(())).is_err());
        let interrupted = snapshot(f._root.path());
        transaction::restore(&f.paths, &backup, true).unwrap();
        assert_eq!(
            snapshot(f._root.path()),
            interrupted,
            "restore dry-run at {stop}"
        );
        transaction::restore(&f.paths, &backup, false).unwrap();
        assert_eq!(
            published_library_bytes(&f.paths, &plan.id),
            before,
            "{stop}"
        );
        assert_eq!(fs::read(&f.paths.selection).unwrap(), selection, "{stop}");
        assert_eq!(fs::read(&f.source).unwrap(), source, "{stop}");
        assert_eq!(transaction::backend_state(&f.paths).0, "ready", "{stop}");
    }
}

#[test]
fn deletion_refuses_selection_changes_during_staging_without_removing_media() {
    for case in 0..3 {
        let f = Fixture::new();
        f.historical_install();
        let plan = f.plan(true);
        let before = published_library_bytes(&f.paths, &plan.id);
        let (label, changed) = changed_selection_cases(&plan.id)[case].clone();
        let error = transaction::execute_retained_fixture(&f.paths, &plan, |_| {
            fs::write(&f.paths.selection, &changed)?;
            Ok(())
        })
        .unwrap_err();
        assert!(
            format!("{error:#}").contains("selection") || super::protocol::code(&error) == "in_use"
        );
        assert_eq!(
            published_library_bytes(&f.paths, &plan.id),
            before,
            "{label}"
        );
        assert_eq!(fs::read(&f.paths.selection).unwrap(), changed, "{label}");
        assert_eq!(transaction::backend_state(&f.paths).0, "ready", "{label}");
    }
}

#[test]
fn deletion_rolls_back_when_selection_changes_before_manifest_commit() {
    for point in ["applying", "video", "thumbnail"] {
        for case in 0..3 {
            let f = Fixture::new();
            f.historical_install();
            let plan = f.plan(true);
            let before = published_library_bytes(&f.paths, &plan.id);
            let (label, changed) = changed_selection_cases(&plan.id)[case].clone();
            let mut reached = false;
            let error = transaction::deletion_checked_fixture(&f.paths, &plan, |current| {
                if current == point {
                    reached = true;
                    fs::write(&f.paths.selection, &changed)?;
                }
                Ok(())
            })
            .unwrap_err();
            assert!(reached, "{point}: {label}");
            assert!(format!("{error:#}").contains("rolled back"), "{error:#}");
            assert_eq!(
                published_library_bytes(&f.paths, &plan.id),
                before,
                "{point}: {label}"
            );
            assert_eq!(
                fs::read(&f.paths.selection).unwrap(),
                changed,
                "{point}: {label}"
            );
            assert_eq!(
                transaction::backend_state(&f.paths).0,
                "ready",
                "{point}: {label}"
            );
        }
    }
}

#[test]
fn prepared_before_publication_is_abandoned_without_restoring_or_forgetting_previous() {
    for has_previous in [false, true] {
        let f = Fixture::new();
        let old = if has_previous {
            Some(f.historical_install())
        } else {
            f.install();
            None
        };
        let target = install::asset_id(&f.source);
        let plan = install::make_rename_plan(&f.paths, &target, "Later").unwrap();
        let id = transaction::interrupted_rename_fixture(&f.paths, &plan, "prepared").unwrap();
        let latest = f.paths.state.join("latest");
        if let Some(prev) = &old {
            fs::write(&latest, prev).unwrap()
        } else {
            fs::remove_file(&latest).unwrap()
        }
        let before = snapshot(f._root.path());
        assert_eq!(
            transaction::backend_state(&f.paths),
            ("recovery_required", Some(id.clone()))
        );
        assert!(transaction::preview_ready(&f.paths).is_err());
        assert!(!transaction::restore(&f.paths, &id, true).unwrap());
        assert_eq!(before, snapshot(f._root.path()));
        fs::write(&f.paths.manifest, &plan.after).unwrap();
        assert!(transaction::restore(&f.paths, &id, false).is_err());
        assert_eq!(fs::read(&f.paths.manifest).unwrap(), plan.after);
        fs::write(&f.paths.manifest, &plan.before).unwrap();
        assert!(!transaction::restore(&f.paths, &id, false).unwrap());
        assert_eq!(transaction::backend_state(&f.paths), ("ready", old));
        assert_eq!(fs::read(&f.paths.manifest).unwrap(), plan.before);
        assert!(!f.paths.state.join("backups").join(id).exists());
    }
}

#[test]
fn simultaneous_published_and_unpublished_preparations_are_ambiguous() {
    let f = Fixture::new();
    f.install();
    let target = install::asset_id(&f.source);
    let plan = install::make_rename_plan(&f.paths, &target, "Later").unwrap();
    let first = transaction::interrupted_rename_fixture(&f.paths, &plan, "prepared").unwrap();
    let backup = f.paths.state.join("backups");
    let other = backup.join("txn-unpublished");
    fs::create_dir(&other).unwrap();
    let mut journal: Value =
        serde_json::from_slice(&fs::read(backup.join(&first).join("journal.json")).unwrap())
            .unwrap();
    journal["id"] = json!("txn-unpublished");
    fs::write(
        other.join("journal.json"),
        serde_json::to_vec(&journal).unwrap(),
    )
    .unwrap();
    let before = snapshot(f._root.path());
    assert_eq!(transaction::backend_state(&f.paths).0, "unavailable");
    for id in [&first[..], "txn-unpublished"] {
        assert!(transaction::restore(&f.paths, id, true).is_err());
        assert!(transaction::restore(&f.paths, id, false).is_err());
    }
    assert_eq!(before, snapshot(f._root.path()));
}
