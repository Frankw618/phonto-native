use super::super::{cleanup, ownership};
use super::*;
use std::os::unix::fs::{MetadataExt, symlink};

#[test]
fn successful_transactions_remove_only_their_own_recovery_files() {
    let f = Fixture::new();
    let historical = f.historical_install();
    let before_source = fs::read(&f.source).unwrap();
    let imported = transaction::execute(&f.paths, &f.plan(false), stage_media).unwrap();
    assert!(!cleanup::outcome(&f.paths, &imported).pending);
    assert!(f.paths.state.join("backups").join(&historical).is_dir());
    assert_eq!(transaction::backend_state(&f.paths), ("ready", None));
    let renamed =
        install::make_rename_plan(&f.paths, &install::asset_id(&f.source), "New name").unwrap();
    let id = transaction::execute_rename(&f.paths, &renamed).unwrap();
    assert!(!cleanup::outcome(&f.paths, &id).pending);
    let removed = transaction::execute(&f.paths, &f.plan(true), |_| Ok(())).unwrap();
    assert!(!cleanup::outcome(&f.paths, &removed).pending);
    assert!(f.paths.state.join("backups").join(historical).is_dir());
    assert_eq!(fs::read(&f.source).unwrap(), before_source);
    assert!(
        f.paths
            .resources(&install::asset_id(&f.source))
            .iter()
            .all(|p| !p.exists())
    );
}

#[test]
fn cleanup_preview_without_orphans_does_not_depend_on_selection_parsing() {
    let f = Fixture::new();
    let foreign = fs::read(&f.paths.manifest).unwrap();
    f.install();
    let expected = serde_json::to_value(cleanup::preview(&f.paths).unwrap()).unwrap();
    fs::write(&f.paths.selection, b"not a plist").unwrap();
    assert!(selection::load(&f.paths.selection).is_err());
    let before = snapshot(f._root.path());

    let report = cleanup::preview(&f.paths).unwrap();

    assert_eq!(serde_json::to_value(&report).unwrap(), expected);
    assert_eq!(report.orphan_bytes, 0);
    assert!(report.blockers.is_empty());
    assert_eq!(snapshot(f._root.path()), before);

    // The same unreadable store must retain media once it becomes orphaned.
    fs::write(&f.paths.manifest, foreign).unwrap();
    let report = cleanup::preview(&f.paths).unwrap();
    assert_eq!(report.items.len(), 1);
    assert_eq!(report.items[0].disposition, "retain");
    assert!(
        report.items[0]
            .reason
            .as_ref()
            .unwrap()
            .contains("wallpaper selection cannot be read")
    );
}

#[test]
fn cleanup_backup_only_preview_does_not_read_ownership_receipts() {
    let f = Fixture::new();
    let id = f.historical_install();
    let expected = serde_json::to_value(cleanup::preview_backups(&f.paths).unwrap()).unwrap();
    fs::write(f.paths.state.join(ownership::FILE), b"not JSON").unwrap();
    assert!(ownership::read(&f.paths).is_err());
    let before = snapshot(f._root.path());

    let report = cleanup::preview_backups(&f.paths).unwrap();

    assert_eq!(serde_json::to_value(&report).unwrap(), expected);
    assert_eq!(report.items.len(), 1);
    assert_eq!(report.items[0].id, format!("backups/{id}"));
    assert_eq!(report.items[0].disposition, "remove");
    assert!(report.backup_bytes > 0);
    assert_eq!(report.orphan_bytes, 0);
    assert!(report.blockers.is_empty());

    let full = cleanup::preview(&f.paths).unwrap();
    assert_eq!(full.blockers.len(), 1);
    assert!(full.blockers[0].starts_with("Cannot inspect ownership receipts:"));
    assert_eq!(snapshot(f._root.path()), before);
}

#[test]
fn historical_cleanup_is_explicit_token_bound_and_does_not_change_library() {
    let f = Fixture::new();
    f.historical_install();
    f.historical_install();
    let before = snapshot(f._root.path());
    let report = cleanup::preview(&f.paths).unwrap();
    assert!(report.reclaimable_bytes > 0);
    assert_eq!(report.items.len(), 2);
    assert_eq!(snapshot(f._root.path()), before);
    let library = fs::read(&f.paths.manifest).unwrap();
    let target = f.paths.resources(&install::asset_id(&f.source));
    let media = target.map(|p| fs::read(p).unwrap());
    let stale = cleanup::apply(&f.paths, "stale-token").unwrap_err();
    assert_eq!(super::super::protocol::code(&stale), "catalog_changed");
    assert_eq!(snapshot(f._root.path()), before);
    let report = cleanup::apply(&f.paths, &report.plan_token).unwrap();
    assert_eq!(report.reclaimable_bytes, 0);
    assert!(report.blockers.is_empty());
    assert_eq!(fs::read(&f.paths.manifest).unwrap(), library);
    for (path, expected) in f
        .paths
        .resources(&install::asset_id(&f.source))
        .iter()
        .zip(media)
    {
        assert_eq!(fs::read(path).unwrap(), expected);
    }
    assert_eq!(transaction::backend_state(&f.paths), ("ready", None));
}

#[test]
fn cleanup_removes_older_different_backups_in_one_apply_before_matching_proof() {
    let f = Fixture::new();
    let old = transaction::execute_retained_fixture(&f.paths, &f.plan(false), |dir| {
        stage_media(dir)?;
        fs::write(dir.join("new-video.mov"), b"historical first version")?;
        Ok(())
    })
    .unwrap();
    let new = transaction::execute_retained_fixture(&f.paths, &f.plan(false), |dir| {
        stage_media(dir)?;
        fs::write(dir.join("new-video.mov"), b"current second version")?;
        Ok(())
    })
    .unwrap();
    for (generated, ordered) in [(old, "txn-a"), (new, "txn-z")] {
        let directory = f.paths.state.join("backups").join(ordered);
        fs::rename(f.paths.state.join("backups").join(generated), &directory).unwrap();
        let mut journal: Value =
            serde_json::from_slice(&fs::read(directory.join("journal.json")).unwrap()).unwrap();
        journal["id"] = json!(ordered);
        fs::write(
            directory.join("journal.json"),
            serde_json::to_vec(&journal).unwrap(),
        )
        .unwrap();
    }
    fs::write(f.paths.state.join("latest"), b"txn-z").unwrap();
    assert!(ownership::read(&f.paths).unwrap().is_empty());
    let asset = install::asset_id(&f.source);
    let expected_receipt = ownership::current(&f.paths, &asset).unwrap();
    let expected_media = f
        .paths
        .resources(&asset)
        .map(|path| fs::read(path).unwrap());
    let expected_catalog = fs::read(&f.paths.manifest).unwrap();
    let before = snapshot(f._root.path());
    let report = cleanup::preview(&f.paths).unwrap();
    assert_eq!(snapshot(f._root.path()), before);
    assert_eq!(report.items[0].id, "backups/txn-a");
    assert_eq!(report.items[1].id, "backups/txn-z");
    let result = cleanup::apply(&f.paths, &report.plan_token).unwrap();
    assert!(result.blockers.is_empty(), "{:?}", result.blockers);
    assert!(!result.cleanup_pending);
    assert_eq!(result.reclaimable_bytes, 0);
    assert!(result.items.is_empty());
    for id in ["txn-a", "txn-z"] {
        assert!(!cleanup::outcome(&f.paths, id).pending);
    }
    let receipts = ownership::read(&f.paths).unwrap();
    assert_eq!(receipts.len(), 1);
    assert!(
        receipts
            .get(&asset)
            .is_some_and(|receipt| receipt.same_identity(&expected_receipt))
    );
    assert_eq!(fs::read(&f.paths.manifest).unwrap(), expected_catalog);
    for (path, expected) in f.paths.resources(&asset).iter().zip(expected_media) {
        assert_eq!(fs::read(path).unwrap(), expected);
    }
    assert_eq!(transaction::backend_state(&f.paths), ("ready", None));
}

#[test]
fn cleanup_retains_transaction_proof_when_ownership_receipt_cannot_be_saved() {
    let f = Fixture::new();
    let id = f.historical_install();
    let backup = f.paths.state.join("backups").join(&id);
    fs::create_dir(f.paths.state.join("ownership.json")).unwrap();
    let before = snapshot(f._root.path());
    let report = cleanup::preview(&f.paths).unwrap();
    let result = cleanup::apply(&f.paths, &report.plan_token).unwrap();
    assert!(result.cleanup_pending);
    assert!(
        result
            .blockers
            .iter()
            .any(|reason| reason.contains("ownership"))
    );
    assert!(backup.join("journal.json").is_file());
    assert!(!backup.join("cleanup.json").exists());
    assert_eq!(snapshot(f._root.path()), before);
}

#[test]
fn cleanup_failure_does_not_undo_committed_import() {
    let f = Fixture::new();
    let plan = f.plan(false);
    let id = transaction::execute(&f.paths, &plan, |dir| {
        stage_media(dir)?;
        fs::write(dir.join("unknown-user-file.txt"), b"preserve this")?;
        Ok(())
    })
    .unwrap();
    assert!(cleanup::outcome(&f.paths, &id).pending);
    assert_eq!(fs::read(&f.paths.manifest).unwrap(), plan.after);
    assert!(f.paths.resources(&plan.id).iter().all(|p| p.exists()));
    let before = snapshot(f._root.path());
    let report = cleanup::preview(&f.paths).unwrap();
    assert_eq!(report.reclaimable_bytes, 0);
    assert!(!report.blockers.is_empty());
    cleanup::apply(&f.paths, &report.plan_token).unwrap();
    assert_eq!(snapshot(f._root.path()), before);
}

#[test]
fn cleanup_preserves_pending_malformed_and_foreign_snapshot_changes() {
    let f = Fixture::new();
    let id = f.historical_install();
    let dir = f.paths.state.join("backups").join(&id);
    let mut after: Value =
        serde_json::from_slice(&fs::read(dir.join("after.json")).unwrap()).unwrap();
    after["future"]["data"] = json!("unrelated change");
    fs::write(dir.join("after.json"), serde_json::to_vec(&after).unwrap()).unwrap();
    let before = snapshot(f._root.path());
    let report = cleanup::preview(&f.paths).unwrap();
    assert_eq!(report.reclaimable_bytes, 0);
    assert!(!report.blockers.is_empty());
    cleanup::apply(&f.paths, &report.plan_token).unwrap();
    assert_eq!(snapshot(f._root.path()), before);

    let f = Fixture::new();
    let plan = f.plan(false);
    let id = transaction::interrupted_fixture(&f.paths, &plan, "video").unwrap();
    let before = snapshot(f._root.path());
    let report = cleanup::preview(&f.paths).unwrap();
    assert_eq!(report.reclaimable_bytes, 0);
    cleanup::apply(&f.paths, &report.plan_token).unwrap();
    assert_eq!(snapshot(f._root.path()), before);
    transaction::restore(&f.paths, &id, false).unwrap();
    assert!(!cleanup::outcome(&f.paths, &id).pending);
}

#[test]
fn cleanup_preserves_unknown_journals_and_incomplete_terminal_snapshots() {
    for damage in [
        "unknown-version",
        "bad-json",
        "missing-new",
        "missing-old",
        "wrong-id",
    ] {
        let f = Fixture::new();
        let old = f.historical_install();
        let id = f.historical_install();
        fs::remove_dir_all(f.paths.state.join("backups").join(old)).unwrap();
        let directory = f.paths.state.join("backups").join(&id);
        match damage {
            "bad-json" => fs::write(directory.join("journal.json"), b"not JSON").unwrap(),
            "missing-new" => fs::remove_file(directory.join("new-video.mov")).unwrap(),
            "missing-old" => fs::remove_file(directory.join("old-thumbnail.png")).unwrap(),
            _ => {
                let mut journal: Value =
                    serde_json::from_slice(&fs::read(directory.join("journal.json")).unwrap())
                        .unwrap();
                if damage == "unknown-version" {
                    journal["version"] = json!(999);
                } else {
                    journal["id"] = json!("txn-another");
                }
                fs::write(
                    directory.join("journal.json"),
                    serde_json::to_vec(&journal).unwrap(),
                )
                .unwrap();
            }
        }
        let before = snapshot(f._root.path());
        let report = cleanup::preview(&f.paths).unwrap();
        assert_eq!(report.reclaimable_bytes, 0, "{damage}");
        assert_eq!(report.items[0].disposition, "retain", "{damage}");
        cleanup::apply(&f.paths, &report.plan_token).unwrap();
        assert_eq!(snapshot(f._root.path()), before, "{damage}");
    }
}

fn prepare_cleanup_record(f: &Fixture, id: &str, move_to_cleanup: bool) -> PathBuf {
    let _lock = transaction::Lock::acquire(&f.paths).unwrap();
    let source = f.paths.state.join("backups").join(id);
    let gc = f.paths.state.join("cleanup");
    fs::create_dir(&gc).unwrap();
    let target = gc.join(id);
    // A destination conflict stops the production writer after it persists the
    // ownership record. Do not construct a duplicate test implementation of it.
    fs::create_dir(&target).unwrap();
    assert!(cleanup::finish_transaction(&f.paths, id).pending);
    let record: Value =
        serde_json::from_slice(&fs::read(source.join("cleanup.json")).unwrap()).unwrap();
    assert_eq!(record["version"], 2);
    fs::remove_dir(&target).unwrap();
    if move_to_cleanup {
        fs::rename(source, &target).unwrap();
        target
    } else {
        source
    }
}

fn remove_completed_cleanup_prefix(target: &Path) {
    // Match the actual lexicographic unlink order before either media file.
    for name in ["after.json", "before.json", "journal.json"] {
        fs::remove_file(target.join(name)).unwrap();
    }
}

#[test]
fn cleanup_retries_after_media_and_journal_were_already_removed() {
    let f = Fixture::new();
    let id = f.historical_install();
    let target = prepare_cleanup_record(&f, &id, true);
    remove_completed_cleanup_prefix(&target);
    fs::remove_file(target.join("new-thumbnail.png")).unwrap();
    let before = fs::read(&f.paths.manifest).unwrap();
    let report = cleanup::preview(&f.paths).unwrap();
    assert!(report.cleanup_pending);
    let report = cleanup::apply(&f.paths, &report.plan_token).unwrap();
    assert!(!report.cleanup_pending);
    assert!(!target.exists());
    assert_eq!(fs::read(&f.paths.manifest).unwrap(), before);
    let empty = f.paths.state.join("cleanup/txn-empty");
    fs::create_dir(&empty).unwrap();
    let report = cleanup::preview(&f.paths).unwrap();
    cleanup::apply(&f.paths, &report.plan_token).unwrap();
    assert!(!empty.exists());
}

#[test]
fn cleanup_preserves_same_name_replacements_after_a_restart() {
    for moved in [false, true] {
        let f = Fixture::new();
        let id = f.historical_install();
        let target = prepare_cleanup_record(&f, &id, moved);
        if moved {
            remove_completed_cleanup_prefix(&target);
        }
        let media = target.join("new-video.mov");
        // Keep the old inode alive so a replacement cannot reuse its identity.
        fs::rename(&media, f._root.path().join("original-backup.mov")).unwrap();
        fs::write(&media, b"unrelated replacement, not the original backup").unwrap();
        let before = snapshot(f._root.path());
        let report = cleanup::preview(&f.paths).unwrap();
        assert_eq!(report.reclaimable_bytes, 0, "moved={moved}");
        assert_eq!(report.items[0].disposition, "retain", "moved={moved}");
        assert!(
            report.items[0]
                .reason
                .as_ref()
                .unwrap()
                .contains("changed after cleanup")
        );
        cleanup::apply(&f.paths, &report.plan_token).unwrap();
        assert_eq!(snapshot(f._root.path()), before, "moved={moved}");
    }
}

#[test]
fn cleanup_preserves_in_place_media_edits_with_restored_mtime_after_a_restart() {
    let f = Fixture::new();
    let id = f.historical_install();
    let target = prepare_cleanup_record(&f, &id, true);
    remove_completed_cleanup_prefix(&target);
    let media = target.join("new-video.mov");
    let original = fs::metadata(&media).unwrap();
    let mut changed = fs::read(&media).unwrap();
    changed[0] ^= 0xff;
    let mut file = fs::OpenOptions::new().write(true).open(&media).unwrap();
    std::io::Write::write_all(&mut file, &changed).unwrap();
    file.set_times(fs::FileTimes::new().set_modified(original.modified().unwrap()))
        .unwrap();
    let replaced = fs::metadata(&media).unwrap();
    assert_eq!(replaced.ino(), original.ino());
    assert_eq!(replaced.len(), original.len());
    assert_eq!(replaced.modified().unwrap(), original.modified().unwrap());
    assert_ne!(
        (replaced.ctime(), replaced.ctime_nsec()),
        (original.ctime(), original.ctime_nsec())
    );
    let before = snapshot(f._root.path());
    let report = cleanup::preview(&f.paths).unwrap();
    assert_eq!(report.reclaimable_bytes, 0);
    assert_eq!(report.items[0].disposition, "retain");
    assert!(
        report.items[0]
            .reason
            .as_ref()
            .unwrap()
            .contains("changed after cleanup")
    );
    cleanup::apply(&f.paths, &report.plan_token).unwrap();
    assert_eq!(snapshot(f._root.path()), before);
}

#[test]
fn cleanup_preserves_replaced_root_identity_after_a_restart() {
    for moved in [false, true] {
        let f = Fixture::new();
        let id = f.historical_install();
        let target = prepare_cleanup_record(&f, &id, moved);
        if moved {
            remove_completed_cleanup_prefix(&target);
        }
        let original = f._root.path().join("original-cleanup-directory");
        fs::rename(&target, &original).unwrap();
        fs::create_dir(&target).unwrap();
        // Every child is still the recorded inode; only the root was replaced.
        for entry in fs::read_dir(&original).unwrap() {
            let entry = entry.unwrap();
            fs::hard_link(entry.path(), target.join(entry.file_name())).unwrap();
        }
        let before = snapshot(f._root.path());
        let report = cleanup::preview(&f.paths).unwrap();
        assert_eq!(report.reclaimable_bytes, 0, "moved={moved}");
        assert_eq!(report.items[0].disposition, "retain", "moved={moved}");
        assert!(
            report.items[0]
                .reason
                .as_ref()
                .unwrap()
                .contains("directory was replaced")
        );
        cleanup::apply(&f.paths, &report.plan_token).unwrap();
        assert_eq!(snapshot(f._root.path()), before, "moved={moved}");
    }
}

#[test]
fn cleanup_preserves_v1_records_without_reauthorizing_current_files() {
    for moved in [false, true] {
        let f = Fixture::new();
        let id = f.historical_install();
        let target = prepare_cleanup_record(&f, &id, moved);
        fs::write(
            target.join("cleanup.json"),
            serde_json::to_vec(&json!({
                "version":1,"id":id,"kind":"transaction",
                "files":["before.json","after.json","journal.json","new-video.mov","new-thumbnail.png"]
            })).unwrap(),
        ).unwrap();
        let before = snapshot(f._root.path());
        let report = cleanup::preview(&f.paths).unwrap();
        assert_eq!(report.reclaimable_bytes, 0, "moved={moved}");
        assert_eq!(report.items[0].disposition, "retain", "moved={moved}");
        assert!(
            report.items[0]
                .reason
                .as_ref()
                .unwrap()
                .contains("version 1 has no original file identities")
        );
        cleanup::apply(&f.paths, &report.plan_token).unwrap();
        assert_eq!(snapshot(f._root.path()), before, "moved={moved}");
    }
}

#[test]
fn cleanup_preserves_unknown_atomic_write_residue_and_its_completed_backup() {
    let f = Fixture::new();
    let id = f.historical_install();
    let source = f.paths.state.join("backups").join(&id);
    let mut orphan = tempfile::NamedTempFile::new_in(&source).unwrap();
    std::io::Write::write_all(&mut orphan, b"{\"version\":2").unwrap();
    // A killed writer cannot run NamedTempFile's Drop. A temporary-looking name
    // alone cannot prove that the leftover belongs to Phonto.
    let (_file, temp_path) = orphan.keep().unwrap();
    let before = snapshot(f._root.path());
    let report = cleanup::preview(&f.paths).unwrap();
    assert_eq!(report.items[0].disposition, "retain");
    assert_eq!(report.reclaimable_bytes, 0);
    cleanup::apply(&f.paths, &report.plan_token).unwrap();
    assert!(temp_path.exists());
    assert_eq!(snapshot(f._root.path()), before);
}

#[test]
fn cleanup_refuses_symlinks_unknown_children_and_replaced_directory_identity() {
    for mode in ["child", "ancestor", "unknown", "replaced"] {
        let f = Fixture::new();
        let id = f.historical_install();
        let path = f.paths.state.join("backups").join(&id);
        let outside = f._root.path().join("other-app-data");
        fs::create_dir(&outside).unwrap();
        fs::write(outside.join("important.txt"), b"other application").unwrap();
        let report = cleanup::preview(&f.paths).unwrap();
        match mode {
            "child" => {
                symlink(&outside, path.join("foreign-link")).unwrap();
            }
            "ancestor" => {
                let original = f.paths.state.join("original-backups");
                fs::rename(f.paths.state.join("backups"), &original).unwrap();
                symlink(original, f.paths.state.join("backups")).unwrap();
            }
            "unknown" => {
                fs::write(path.join("other-app.txt"), b"keep").unwrap();
            }
            _ => {
                let moved = f.paths.state.join("moved-backup");
                fs::rename(&path, &moved).unwrap();
                fs::create_dir(&path).unwrap();
                for entry in fs::read_dir(&moved).unwrap() {
                    let entry = entry.unwrap();
                    fs::hard_link(entry.path(), path.join(entry.file_name())).unwrap();
                }
            }
        }
        assert!(
            cleanup::apply(&f.paths, &report.plan_token).is_err(),
            "{mode}"
        );
        assert_eq!(
            fs::read(outside.join("important.txt")).unwrap(),
            b"other application"
        );
    }
}

#[test]
fn cleanup_unlinks_hardlinked_backups_without_modifying_external_contents() {
    let f = Fixture::new();
    let id = f.historical_install();
    let outside = f._root.path().join("other-app-file.mov");
    fs::hard_link(
        f.paths.state.join("backups").join(id).join("new-video.mov"),
        &outside,
    )
    .unwrap();
    let before = fs::read(&outside).unwrap();
    let report = cleanup::preview(&f.paths).unwrap();
    cleanup::apply(&f.paths, &report.plan_token).unwrap();
    assert_eq!(fs::read(&outside).unwrap(), before);
}

#[test]
fn legacy_setup_cleanup_ignores_path_values_and_only_removes_recognized_files() {
    let f = Fixture::new();
    let external = f._root.path().join("other-program");
    fs::write(&external, b"must remain").unwrap();
    let legacy = f.paths.state.join("setup-backups/20260101T120000Z");
    fs::create_dir_all(legacy.join("wallpaper")).unwrap();
    fs::write(legacy.join("setup.json"), serde_json::to_vec(&json!({
        "created_utc":"2026-01-01T12:00:00Z","stage":"before_app_setting_changes","records":[],"decrypted_sources":[],
        "user_supplied_test_sources":[external],"app_settings":{},"source_change":external
    })).unwrap()).unwrap();
    fs::write(legacy.join("validation.json"), serde_json::to_vec(&json!({
        "original_catalog_preserved":true,"fixture_tests":{},"recorded_utc":"2026-01-01T12:00:00Z"
    })).unwrap()).unwrap();
    fs::write(legacy.join("source-media.json"), b"[]").unwrap();
    fs::write(legacy.join("initial-copy-Example.mov"), b"temporary media").unwrap();
    fs::write(legacy.join("wallpaper/entries.json"), b"{}").unwrap();
    let report = cleanup::preview(&f.paths).unwrap();
    assert_eq!(report.items[0].kind, "legacy_setup");
    cleanup::apply(&f.paths, &report.plan_token).unwrap();
    assert!(!legacy.exists());
    assert_eq!(fs::read(external).unwrap(), b"must remain");
}

#[test]
fn cleanup_preserves_unvalidated_or_unknown_legacy_setup() {
    for (stage, preserved) in [
        ("applying", true),
        ("unknown", true),
        ("before_app_setting_changes", false),
    ] {
        let f = Fixture::new();
        let legacy = f.paths.state.join("setup-backups/20260101T120000Z");
        fs::create_dir_all(&legacy).unwrap();
        fs::write(legacy.join("setup.json"), serde_json::to_vec(&json!({
            "created_utc":"2026-01-01T12:00:00Z","stage":stage,"records":[],"decrypted_sources":[],
            "user_supplied_test_sources":[],"app_settings":{}
        })).unwrap()).unwrap();
        fs::write(legacy.join("validation.json"), serde_json::to_vec(&json!({
            "original_catalog_preserved":preserved,"fixture_tests":{},"recorded_utc":"2026-01-01T12:00:00Z"
        })).unwrap()).unwrap();
        fs::write(legacy.join("source-media.json"), b"[]").unwrap();
        fs::write(legacy.join("initial-copy-Example.mov"), b"temporary media").unwrap();
        // Acquire before the snapshot so applying an all-retained plan is
        // checked for data changes independently of creating operation.lock.
        drop(transaction::Lock::acquire(&f.paths).unwrap());
        let before = snapshot(f._root.path());
        let report = cleanup::preview(&f.paths).unwrap();
        assert_eq!(
            report.reclaimable_bytes, 0,
            "stage={stage}, preserved={preserved}"
        );
        assert_eq!(report.items[0].disposition, "retain");
        assert!(
            report.items[0]
                .reason
                .as_ref()
                .unwrap()
                .contains("no supported completed validation")
        );
        cleanup::apply(&f.paths, &report.plan_token).unwrap();
        assert_eq!(snapshot(f._root.path()), before);
    }
}

/// A helper killed while encoding (memory pressure, power loss, force quit)
/// leaves its staging directory without a journal. Nothing in the shared
/// library was touched before the journal existed, so it is disposable.
fn unpublished_staging_remnant(f: &Fixture, name: &str) -> PathBuf {
    let plan = f.plan(false);
    let remnant = f.paths.state.join("backups").join(name);
    fs::create_dir_all(remnant.join("thumbnail-abc123")).unwrap();
    fs::write(remnant.join("before.json"), &plan.before).unwrap();
    fs::write(remnant.join("after.json"), &plan.after).unwrap();
    fs::write(remnant.join("new-video.mov"), b"partial encode").unwrap();
    fs::write(
        remnant.join("thumbnail-abc123/new-video.mov.png"),
        b"partial thumbnail",
    )
    .unwrap();
    remnant
}

#[test]
fn cleanup_removes_unpublished_staging_remnants_without_a_journal() {
    let f = Fixture::new();
    let remnant = unpublished_staging_remnant(&f, "txn-killed");
    let trial = remnant.join("layer-trial-ab12CD");
    fs::create_dir(&trial).unwrap();
    fs::write(trial.join("trial.mov"), b"incomplete synthetic trial").unwrap();
    let library = fs::read(&f.paths.manifest).unwrap();
    let uninstall = super::super::uninstall::preview(&f.paths).unwrap();
    assert!(uninstall.blockers.is_empty(), "{:?}", uninstall.blockers);
    let report = cleanup::preview(&f.paths).unwrap();
    assert_eq!(report.items.len(), 1);
    assert_eq!(report.items[0].kind, "unpublished_staging");
    assert_eq!(report.items[0].disposition, "remove");
    assert!(report.blockers.is_empty(), "{:?}", report.blockers);
    assert!(report.reclaimable_bytes > 0);
    assert_eq!(report.retained_bytes, 0);
    let result = cleanup::apply(&f.paths, &report.plan_token).unwrap();
    assert!(result.blockers.is_empty(), "{:?}", result.blockers);
    assert!(!result.cleanup_pending);
    assert!(!remnant.exists());
    assert_eq!(fs::read(&f.paths.manifest).unwrap(), library);
    assert_eq!(transaction::backend_state(&f.paths), ("ready", None));
}

#[test]
fn cleanup_retains_journal_less_directories_that_may_hold_recovery_media() {
    for mode in ["old-media", "latest", "unknown-file", "unknown-directory"] {
        let f = Fixture::new();
        let remnant = unpublished_staging_remnant(&f, "txn-killed");
        match mode {
            "old-media" => fs::write(remnant.join("old-video.mov"), b"replaced original").unwrap(),
            "latest" => fs::write(f.paths.state.join("latest"), b"txn-killed").unwrap(),
            "unknown-file" => fs::write(remnant.join("notes.txt"), b"keep").unwrap(),
            _ => fs::write(remnant.join("thumbnail-abc123/other.txt"), b"keep").unwrap(),
        }
        // Acquire before the snapshot so applying an all-retained plan is
        // checked for data changes independently of creating operation.lock.
        drop(transaction::Lock::acquire(&f.paths).unwrap());
        let before = snapshot(f._root.path());
        let report = cleanup::preview(&f.paths).unwrap();
        assert_eq!(report.items.len(), 1, "{mode}");
        assert_eq!(report.items[0].disposition, "retain", "{mode}");
        assert_eq!(report.reclaimable_bytes, 0, "{mode}");
        assert!(report.retained_bytes > 0, "{mode}");
        cleanup::apply(&f.paths, &report.plan_token).unwrap();
        assert_eq!(snapshot(f._root.path()), before, "{mode}");
        assert!(remnant.exists(), "{mode}");
    }
}

/// Apple can rebuild its catalog without Phonto's entries. The managed media
/// then survives with receipts or historical proof only, and Storage & Cleanup
/// must be able to show and remove it without a full uninstall.
#[test]
fn cleanup_lists_and_removes_orphan_media_after_the_catalog_forgets_phonto_entries() {
    let f = Fixture::new();
    let foreign = fs::read(&f.paths.manifest).unwrap();
    f.install();
    let id = install::asset_id(&f.source);
    assert!(cleanup::preview(&f.paths).unwrap().items.is_empty());
    fs::write(&f.paths.manifest, &foreign).unwrap();
    let resources = f.paths.resources(&id);
    let media = (mov_fixture().len() + png_fixture().len()) as u64;
    let before = snapshot(f._root.path());
    let report = cleanup::preview(&f.paths).unwrap();
    assert_eq!(snapshot(f._root.path()), before);
    assert_eq!(report.items.len(), 1);
    let item = &report.items[0];
    assert_eq!(item.id, id);
    assert_eq!(item.kind, "orphan_media");
    assert_eq!(item.disposition, "remove");
    assert_eq!(item.bytes, media);
    assert_eq!(report.orphan_bytes, media);
    assert_eq!(report.reclaimable_bytes, media);
    assert_eq!(report.managed_count, 0);
    assert!(report.blockers.is_empty(), "{:?}", report.blockers);
    let stale = cleanup::apply(&f.paths, "stale-token").unwrap_err();
    assert_eq!(super::super::protocol::code(&stale), "catalog_changed");
    assert!(resources.iter().all(|path| path.exists()));
    let result = cleanup::apply(&f.paths, &report.plan_token).unwrap();
    assert!(result.blockers.is_empty(), "{:?}", result.blockers);
    assert!(!result.cleanup_pending);
    assert_eq!(result.orphan_bytes, 0);
    assert!(result.items.is_empty());
    assert!(resources.iter().all(|path| !path.exists()));
    assert!(!ownership::read(&f.paths).unwrap().contains_key(&id));
    assert_eq!(fs::read(&f.paths.manifest).unwrap(), foreign);
    assert_eq!(fs::read(&f.source).unwrap(), b"source bytes");
}

#[test]
fn cleanup_retains_orphans_referenced_by_the_unchanged_category() {
    for remaining_wallpaper in [false, true] {
        let f = Fixture::new();
        f.install();
        let id = install::asset_id(&f.source);
        if remaining_wallpaper {
            let second = f._root.path().join("second-source.mp4");
            fs::write(&second, b"second source").unwrap();
            let plan = install::make_plan(&f.paths, &second, None, false).unwrap();
            transaction::execute(&f.paths, &plan, stage_media).unwrap();
        }
        let mut catalog: Value =
            serde_json::from_slice(&fs::read(&f.paths.manifest).unwrap()).unwrap();
        catalog["assets"]
            .as_array_mut()
            .unwrap()
            .retain(|asset| asset["id"] != id);
        let category = catalog["categories"]
            .as_array()
            .unwrap()
            .iter()
            .find(|category| category["id"] == CATEGORY)
            .unwrap();
        assert_eq!(category["representativeAssetID"], id);
        fs::write(&f.paths.manifest, serde_json::to_vec(&catalog).unwrap()).unwrap();
        let before = snapshot(f._root.path());
        let preview = cleanup::preview(&f.paths).unwrap();
        let orphan = preview
            .items
            .iter()
            .find(|item| item.kind == "orphan_media" && item.id == id)
            .unwrap();
        assert_eq!(
            orphan.disposition, "retain",
            "the on-disk category still references this media"
        );
        assert!(orphan.reason.is_some());
        let result = cleanup::apply(&f.paths, &preview.plan_token).unwrap();
        assert!(!result.blockers.is_empty());
        assert_eq!(snapshot(f._root.path()), before);
        assert!(f.paths.resources(&id).iter().all(|path| path.is_file()));
        assert!(ownership::read(&f.paths).unwrap().contains_key(&id));
    }
}

#[test]
fn cleanup_retains_orphan_media_that_is_selected_changed_or_unproven() {
    for mode in ["selected", "changed", "unproven", "selection-unknown"] {
        let f = Fixture::new();
        let foreign = fs::read(&f.paths.manifest).unwrap();
        let id = install::asset_id(&f.source);
        if mode == "unproven" {
            f.historical_install();
        } else {
            f.install();
        }
        fs::write(&f.paths.manifest, &foreign).unwrap();
        let video = f.paths.resources(&id)[0].clone();
        match mode {
            "selected" => fs::write(&f.paths.selection, selection_bytes(&id, "Idle")).unwrap(),
            "selection-unknown" => fs::write(&f.paths.selection, b"not a plist").unwrap(),
            "changed" => {
                fs::rename(&video, f._root.path().join("restored-copy.mov")).unwrap();
                fs::write(&video, mov_fixture()).unwrap();
            }
            _ => fs::write(&video, b"edited after the backup was taken").unwrap(),
        }
        let media = f.paths.resources(&id).map(|path| fs::read(path).unwrap());
        drop(transaction::Lock::acquire(&f.paths).unwrap());
        let report = cleanup::preview(&f.paths).unwrap();
        let item = report
            .items
            .iter()
            .find(|item| item.kind == "orphan_media")
            .unwrap_or_else(|| panic!("{mode}: {:?}", report.items));
        assert_eq!(item.disposition, "retain", "{mode}");
        assert!(item.reason.is_some(), "{mode}");
        assert!(report.orphan_bytes > 0, "{mode}");
        assert!(report.retained_bytes >= item.bytes, "{mode}");
        assert!(!report.blockers.is_empty(), "{mode}");
        cleanup::apply(&f.paths, &report.plan_token).unwrap();
        for (path, expected) in f.paths.resources(&id).iter().zip(media) {
            assert_eq!(fs::read(path).unwrap(), expected, "{mode}");
        }
        assert_eq!(fs::read(&f.paths.manifest).unwrap(), foreign, "{mode}");
    }
}

#[test]
fn reimport_over_orphan_or_unowned_media_explains_the_next_step() {
    let f = Fixture::new();
    let foreign = fs::read(&f.paths.manifest).unwrap();
    f.install();
    let id = install::asset_id(&f.source);
    fs::write(&f.paths.manifest, &foreign).unwrap();
    let before = snapshot(f._root.path());
    let orphan = install::make_catalog_plan(&f.paths, &id, Some("Again"), false)
        .err()
        .expect("import over orphaned media must be refused");
    assert_eq!(protocol::code(&orphan), "unsafe_entry");
    let orphan_detail = protocol::detail(&orphan).unwrap();
    assert!(
        orphan_detail.contains("Storage and Cleanup"),
        "{orphan_detail}"
    );
    fs::remove_file(f.paths.state.join(ownership::FILE)).unwrap();
    let unowned = install::make_catalog_plan(&f.paths, &id, Some("Again"), false)
        .err()
        .expect("import over an unowned file must be refused");
    assert_eq!(protocol::code(&unowned), "unsafe_entry");
    let unowned_detail = protocol::detail(&unowned).unwrap();
    assert_ne!(unowned_detail, orphan_detail);
    assert!(!unowned_detail.is_empty());
    let mut after = snapshot(f._root.path());
    let mut expected = before;
    for state in [&mut after, &mut expected] {
        state.remove(Path::new(
            "Library/Application Support/Phonto/ownership.json",
        ));
    }
    assert_eq!(after, expected);
}

#[test]
fn cleanup_reports_uninspectable_orphan_media_as_a_blocker_and_still_cleans_backups() {
    let f = Fixture::new();
    let foreign = fs::read(&f.paths.manifest).unwrap();
    f.install();
    let id = install::asset_id(&f.source);
    fs::write(&f.paths.manifest, &foreign).unwrap();
    // A symlink at the managed path cannot be inspected as Phonto media.
    let video = f.paths.resources(&id)[0].clone();
    fs::rename(&video, f._root.path().join("moved-video.mov")).unwrap();
    symlink(f._root.path().join("moved-video.mov"), &video).unwrap();
    let legacy = f.paths.state.join("setup-backups/20260101T120000Z");
    fs::create_dir_all(&legacy).unwrap();
    fs::write(legacy.join("setup.json"), serde_json::to_vec(&json!({
        "created_utc":"2026-01-01T12:00:00Z","stage":"before_app_setting_changes","records":[],"decrypted_sources":[],
        "user_supplied_test_sources":[],"app_settings":{}
    })).unwrap()).unwrap();
    fs::write(legacy.join("validation.json"), serde_json::to_vec(&json!({
        "original_catalog_preserved":true,"fixture_tests":{},"recorded_utc":"2026-01-01T12:00:00Z"
    })).unwrap()).unwrap();
    fs::write(legacy.join("source-media.json"), b"[]").unwrap();
    let report = cleanup::preview(&f.paths).unwrap();
    assert!(
        report
            .blockers
            .iter()
            .any(|blocker| blocker.contains("orphan")),
        "{:?}",
        report.blockers
    );
    assert!(report.items.iter().any(|item| item.kind == "legacy_setup"));
    assert!(!report.items.iter().any(|item| item.kind == "orphan_media"));
    let result = cleanup::apply(&f.paths, &report.plan_token).unwrap();
    assert!(!legacy.exists());
    assert!(
        fs::symlink_metadata(&video)
            .unwrap()
            .file_type()
            .is_symlink()
    );
    assert!(f._root.path().join("moved-video.mov").exists());
    assert!(ownership::read(&f.paths).unwrap().contains_key(&id));
    assert!(
        result
            .blockers
            .iter()
            .any(|blocker| blocker.contains("orphan"))
    );
}

#[test]
fn cleanup_retry_accepts_records_written_on_another_device() {
    for moved in [false, true] {
        let f = Fixture::new();
        let id = f.historical_install();
        let target = prepare_cleanup_record(&f, &id, moved);
        if moved {
            remove_completed_cleanup_prefix(&target);
        }
        // The next boot may number the volume differently; the record's
        // inode and timestamp identities are what still hold.
        shift_recorded_devices(&target.join("cleanup.json"));
        let catalog = fs::read(&f.paths.manifest).unwrap();
        let report = cleanup::preview(&f.paths).unwrap();
        assert!(
            report.blockers.is_empty(),
            "moved={moved}: {:?}",
            report.blockers
        );
        assert_eq!(report.items[0].disposition, "remove", "moved={moved}");
        assert!(report.reclaimable_bytes > 0, "moved={moved}");
        let result = cleanup::apply(&f.paths, &report.plan_token).unwrap();
        assert!(
            result.blockers.is_empty(),
            "moved={moved}: {:?}",
            result.blockers
        );
        assert!(!result.cleanup_pending, "moved={moved}");
        assert!(!target.exists(), "moved={moved}");
        assert_eq!(fs::read(&f.paths.manifest).unwrap(), catalog);
    }
}

#[test]
fn cleanup_still_retains_edited_files_recorded_on_another_device() {
    let f = Fixture::new();
    let id = f.historical_install();
    let target = prepare_cleanup_record(&f, &id, true);
    remove_completed_cleanup_prefix(&target);
    shift_recorded_devices(&target.join("cleanup.json"));
    let media = target.join("new-video.mov");
    let original = fs::metadata(&media).unwrap();
    let mut changed = fs::read(&media).unwrap();
    changed[0] ^= 0xff;
    let mut file = fs::OpenOptions::new().write(true).open(&media).unwrap();
    std::io::Write::write_all(&mut file, &changed).unwrap();
    file.set_times(fs::FileTimes::new().set_modified(original.modified().unwrap()))
        .unwrap();
    let before = snapshot(f._root.path());
    let report = cleanup::preview(&f.paths).unwrap();
    assert_eq!(report.reclaimable_bytes, 0);
    assert_eq!(report.items[0].disposition, "retain");
    assert!(
        report.items[0]
            .reason
            .as_ref()
            .unwrap()
            .contains("changed after cleanup"),
        "{:?}",
        report.items[0].reason
    );
    cleanup::apply(&f.paths, &report.plan_token).unwrap();
    assert_eq!(snapshot(f._root.path()), before);
}

#[test]
fn active_encoder_is_excluded_until_its_private_staging_lease_is_released() {
    use std::os::unix::fs::PermissionsExt;
    let f = Fixture::new();
    let (dir, lease) = super::super::api::reserve_import_scratch(&f.paths).unwrap();
    let dir = dir.keep();
    assert_eq!(
        fs::metadata(&dir).unwrap().permissions().mode() & 0o777,
        0o700
    );
    fs::write(dir.join("new-video.mov"), b"partial").unwrap();
    let live = cleanup::preview(&f.paths).unwrap();
    assert_eq!(live.reclaimable_bytes, 0);
    assert!(!live.blockers.is_empty());
    cleanup::apply(&f.paths, &live.plan_token).unwrap();
    assert!(dir.join("new-video.mov").exists());
    drop(lease);
    let planned = cleanup::preview(&f.paths).unwrap();
    assert!(planned.blockers.is_empty());
    assert_eq!(planned.reclaimable_bytes, 7);
    cleanup::apply(&f.paths, &planned.plan_token).unwrap();
    assert!(!dir.exists());
}

#[test]
fn cleanup_preserves_any_unknown_trial_file_or_directory() {
    for (dir, name) in [
        ("layer-trial-ab12CD", "outside.mov"),
        ("layer-trial-owned", "trial.mov"),
    ] {
        let f = Fixture::new();
        let staged = unpublished_staging_remnant(&f, "txn-encode-interrupted");
        let path = staged.join(dir);
        fs::create_dir(&path).unwrap();
        fs::write(path.join(name), b"unrecognized").unwrap();
        let preview = cleanup::preview(&f.paths).unwrap();
        assert_eq!(preview.reclaimable_bytes, 0);
        assert!(path.join(name).is_file());
    }
}
