//! Ownership receipts can drift (restores, migrations, metadata changes). The
//! library must say so before a deletion attempt, and an explicit confirmation
//! must be the only way to re-authorize the current file identity.
use super::super::{ownership, uninstall};
use super::*;

fn listed(f: &Fixture) -> Value {
    let library = api::list_at(&f.paths).unwrap();
    assert_eq!(library["items"].as_array().unwrap().len(), 1);
    library["items"][0].clone()
}

/// Same bytes under a new inode, as a restore or migration leaves them. The
/// old inode stays alive so its identity cannot be reused by accident.
fn drift(f: &Fixture, id: &str, keep_as: &str) {
    let video = f.paths.resources(id)[0].clone();
    let bytes = fs::read(&video).unwrap();
    fs::rename(&video, f._root.path().join(keep_as)).unwrap();
    fs::write(&video, &bytes).unwrap();
}

#[test]
fn historical_cleanup_retains_a_published_receipt_after_file_restore() {
    use super::super::cleanup;
    for legacy in [false, true] {
        let f = Fixture::new();
        let transaction_id = f.historical_install();
        let asset_id = install::asset_id(&f.source);
        let backup = f.paths.state.join("backups").join(&transaction_id);
        transaction::preserve_ownership(&f.paths, &transaction_id).unwrap();
        if legacy {
            let path = backup.join("journal.json");
            let mut journal: Value = serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
            journal.as_object_mut().unwrap().remove("ownership");
            fs::write(path, serde_json::to_vec(&journal).unwrap()).unwrap();
        }
        let receipt = fs::read(f.paths.state.join(ownership::FILE)).unwrap();
        drift(&f, &asset_id, "saved-managed-copy.mov");
        assert!(ownership::verify_existing(&f.paths, &asset_id).is_err());
        let before = snapshot(f._root.path());
        let preview = cleanup::preview(&f.paths).unwrap();
        let result = cleanup::apply(&f.paths, &preview.plan_token).unwrap();
        assert!(
            result.cleanup_pending,
            "changed ownership must retain its backup"
        );
        assert!(!result.blockers.is_empty());
        assert_eq!(
            fs::read(f.paths.state.join(ownership::FILE)).unwrap(),
            receipt
        );
        assert_eq!(snapshot(f._root.path()), before);
    }
}

#[test]
fn terminal_snapshot_does_not_adopt_a_later_restore_without_a_receipt() {
    let f = Fixture::new();
    let transaction_id = f.historical_install();
    let asset_id = install::asset_id(&f.source);
    assert!(ownership::read(&f.paths).unwrap().is_empty());
    drift(&f, &asset_id, "saved-managed-copy.mov");
    let before = snapshot(f._root.path());
    assert!(
        transaction::preserve_ownership(&f.paths, &transaction_id).is_err(),
        "a terminal snapshot must preserve the identities written by that transaction"
    );
    assert_eq!(snapshot(f._root.path()), before);
}

#[test]
fn orphan_cleanup_retains_terminal_identity_drift_without_a_ledger() {
    use super::super::cleanup;
    for legacy_history in [false, true] {
        let f = Fixture::new();
        let foreign_catalog = fs::read(&f.paths.manifest).unwrap();
        if legacy_history {
            let old = f.historical_install();
            let path = f.paths.state.join("backups").join(old).join("journal.json");
            let mut journal: Value = serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
            journal.as_object_mut().unwrap().remove("ownership");
            fs::write(path, serde_json::to_vec(&journal).unwrap()).unwrap();
        }
        let transaction_id = f.historical_install();
        let asset_id = install::asset_id(&f.source);
        drift(&f, &asset_id, "saved-managed-copy.mov");
        fs::write(&f.paths.manifest, &foreign_catalog).unwrap();
        let before = snapshot(f._root.path());
        let preview = cleanup::preview(&f.paths).unwrap();
        let result = cleanup::apply(&f.paths, &preview.plan_token).unwrap();
        assert!(result.cleanup_pending);
        assert!(!result.blockers.is_empty());
        assert!(cleanup::outcome(&f.paths, &transaction_id).pending);
        assert!(ownership::read(&f.paths).unwrap().is_empty());
        assert_eq!(snapshot(f._root.path()), before);
    }
}

#[test]
fn own_replacement_and_restore_can_publish_their_new_resource_identities() {
    use super::super::cleanup;
    for restore in [false, true] {
        let f = Fixture::new();
        f.install();
        let asset_id = install::asset_id(&f.source);
        let initial_receipt = ownership::read(&f.paths).unwrap()[&asset_id].clone();
        let transaction_id = f.historical_install();
        if restore {
            transaction::restore(&f.paths, &transaction_id, false).unwrap();
        } else {
            let result = cleanup::finish_transaction(&f.paths, &transaction_id);
            assert!(!result.pending, "{:?}", result.detail);
        }
        assert!(!cleanup::outcome(&f.paths, &transaction_id).pending);
        let receipt = ownership::read(&f.paths).unwrap()[&asset_id].clone();
        assert!(!receipt.same_identity(&initial_receipt));
        assert!(receipt.same_identity(&ownership::current(&f.paths, &asset_id).unwrap()));
        ownership::verify_existing(&f.paths, &asset_id).unwrap();
    }
}

#[test]
fn list_marks_changed_ownership_identity_and_blocks_deletion_with_an_explanation() {
    let f = Fixture::new();
    f.install();
    let id = install::asset_id(&f.source);
    assert!(ownership::read(&f.paths).unwrap().contains_key(&id));
    assert_eq!(listed(&f)["ownership_changed"], false);
    drift(&f, &id, "restored-copy.mov");
    let before = snapshot(f._root.path());
    let item = listed(&f);
    assert_eq!(item["ownership_changed"], true);
    assert_eq!(item["can_delete"], false);
    assert_eq!(item["delete_block_reason"], "unsafe_entry");
    assert_eq!(item["can_rename"], true);
    assert_eq!(item["resource_state"], "ready");
    let error = install::make_catalog_plan(&f.paths, &id, None, true)
        .err()
        .expect("deletion must be refused");
    assert_eq!(protocol::code(&error), "unsafe_entry");
    assert!(
        protocol::detail(&error).is_some_and(|detail| detail.contains("ownership")),
        "{error:#}"
    );
    assert_eq!(snapshot(f._root.path()), before);
}

#[test]
fn adopt_ownership_reauthorizes_the_current_identity_only_with_its_preview_token() {
    let f = Fixture::new();
    f.install();
    let id = install::asset_id(&f.source);
    drift(&f, &id, "restored-copy.mov");
    let before = snapshot(f._root.path());
    let planned = api::adopt_at(&f.paths, &id, true, None).unwrap();
    assert_eq!(planned["command"], "adopt");
    assert_eq!(planned["status"], "planned");
    assert_eq!(planned["asset_id"], id);
    assert_eq!(planned["changed"], true);
    assert_eq!(planned["recorded"]["video_bytes"], mov_fixture().len());
    assert_eq!(planned["current"]["video_bytes"], mov_fixture().len());
    assert_eq!(planned["current"]["thumbnail_bytes"], png_fixture().len());
    let token = planned["plan_token"].as_str().unwrap().to_owned();
    assert!(!token.is_empty());
    assert_eq!(snapshot(f._root.path()), before);
    assert!(api::adopt_at(&f.paths, &id, false, Some("stale-token")).is_err());
    assert!(api::adopt_at(&f.paths, &id, false, None).is_err());
    assert_eq!(snapshot(f._root.path()), before);
    let adopted = api::adopt_at(&f.paths, &id, false, Some(&token)).unwrap();
    assert_eq!(adopted["status"], "adopted");
    assert_eq!(adopted["plan_token"], Value::Null);
    ownership::verify_existing(&f.paths, &id).unwrap();
    let item = listed(&f);
    assert_eq!(item["ownership_changed"], false);
    assert_eq!(item["can_delete"], true);
    // A file that changes after the preview invalidates its token.
    drift(&f, &id, "second-restore.mov");
    let planned = api::adopt_at(&f.paths, &id, true, None).unwrap();
    let token = planned["plan_token"].as_str().unwrap().to_owned();
    drift(&f, &id, "third-restore.mov");
    let receipts = fs::read(f.paths.state.join(ownership::FILE)).unwrap();
    assert!(api::adopt_at(&f.paths, &id, false, Some(&token)).is_err());
    assert_eq!(
        fs::read(f.paths.state.join(ownership::FILE)).unwrap(),
        receipts
    );
    assert_eq!(listed(&f)["ownership_changed"], true);
}

#[test]
fn adopt_ownership_refuses_unlisted_shared_unsafe_and_maintenance_states() {
    let f = Fixture::new();
    f.install();
    let id = install::asset_id(&f.source);
    drift(&f, &id, "restored-copy.mov");
    let receipts = fs::read(f.paths.state.join(ownership::FILE)).unwrap();
    let catalog: Value = serde_json::from_slice(&fs::read(&f.paths.manifest).unwrap()).unwrap();
    let mut shared = catalog.clone();
    shared["assets"][1]["categories"]
        .as_array_mut()
        .unwrap()
        .push(json!("apple-category"));
    let mut unlisted = catalog.clone();
    unlisted["assets"].as_array_mut().unwrap().truncate(1);
    unlisted["categories"].as_array_mut().unwrap().truncate(1);
    for (case, code) in [("shared", "unsafe_entry"), ("unlisted", "not_found")] {
        fs::write(
            &f.paths.manifest,
            serde_json::to_vec(if case == "shared" { &shared } else { &unlisted }).unwrap(),
        )
        .unwrap();
        let error = api::adopt_at(&f.paths, &id, true, None).unwrap_err();
        assert_eq!(protocol::code(&error), code, "{case}: {error:#}");
    }
    fs::write(&f.paths.manifest, serde_json::to_vec(&catalog).unwrap()).unwrap();
    let thumbnail = f.paths.resources(&id)[1].clone();
    fs::rename(&thumbnail, f._root.path().join("real-thumbnail.png")).unwrap();
    std::os::unix::fs::symlink(f._root.path().join("real-thumbnail.png"), &thumbnail).unwrap();
    let error = api::adopt_at(&f.paths, &id, true, None).unwrap_err();
    assert_eq!(protocol::code(&error), "unsafe_entry", "{error:#}");
    fs::remove_file(&thumbnail).unwrap();
    fs::rename(f._root.path().join("real-thumbnail.png"), &thumbnail).unwrap();
    fs::write(f.paths.state.join("maintenance.json"), b"{}").unwrap();
    let error = api::adopt_at(&f.paths, &id, true, None).unwrap_err();
    assert_eq!(protocol::code(&error), "maintenance_required", "{error:#}");
    fs::remove_file(f.paths.state.join("maintenance.json")).unwrap();
    assert_eq!(
        fs::read(f.paths.state.join(ownership::FILE)).unwrap(),
        receipts
    );
    uninstall::require_ready(&f.paths).unwrap();
}

// macOS numbers `st_dev` per boot from the mount order, so an OS update or a
// different mount sequence renumbers every recorded device without touching a
// file. Receipts, journals, and cleanup records must not read that as drift.
#[test]
fn ledger_receipts_recorded_on_another_device_are_not_ownership_drift() {
    let f = Fixture::new();
    f.install();
    let id = install::asset_id(&f.source);
    let ledger = f.paths.state.join(ownership::FILE);
    shift_recorded_devices(&ledger);
    let shifted = fs::read(&ledger).unwrap();
    let before = snapshot(f._root.path());
    let item = listed(&f);
    assert_eq!(item["ownership_changed"], false);
    assert_eq!(item["can_delete"], true);
    assert_eq!(item["delete_block_reason"], Value::Null);
    assert_eq!(item["resource_state"], "ready");
    ownership::verify_existing(&f.paths, &id).unwrap();
    let planned = api::adopt_at(&f.paths, &id, true, None).unwrap();
    assert_eq!(planned["changed"], false);
    install::make_catalog_plan(&f.paths, &id, None, true).unwrap();
    install::make_catalog_plan(&f.paths, &id, Some("Replaced name"), false).unwrap();
    let preview = uninstall::preview(&f.paths).unwrap();
    assert!(
        preview
            .blockers
            .iter()
            .all(|blocker| !blocker.contains(&id)),
        "{:?}",
        preview.blockers
    );
    // A proven re-record of the same files keeps the receipt as recorded.
    let current = ownership::current(&f.paths, &id).unwrap();
    ownership::record_proven(&f.paths, &id, current, false).unwrap();
    assert_eq!(fs::read(&ledger).unwrap(), shifted);
    assert_eq!(snapshot(f._root.path()), before);
    // The renumbered ledger still detects a real replacement.
    drift(&f, &id, "restored-copy.mov");
    assert_eq!(listed(&f)["ownership_changed"], true);
    assert!(ownership::verify_existing(&f.paths, &id).is_err());
}

#[test]
fn orphan_cleanup_accepts_a_receipt_recorded_on_another_device() {
    use super::super::cleanup;
    let f = Fixture::new();
    let foreign = fs::read(&f.paths.manifest).unwrap();
    f.install();
    let id = install::asset_id(&f.source);
    fs::write(&f.paths.manifest, &foreign).unwrap();
    shift_recorded_devices(&f.paths.state.join(ownership::FILE));
    let resources = f.paths.resources(&id);
    let report = cleanup::preview(&f.paths).unwrap();
    assert!(report.blockers.is_empty(), "{:?}", report.blockers);
    assert_eq!(report.items.len(), 1);
    assert_eq!(report.items[0].kind, "orphan_media");
    assert_eq!(report.items[0].disposition, "remove");
    let result = cleanup::apply(&f.paths, &report.plan_token).unwrap();
    assert!(result.blockers.is_empty(), "{:?}", result.blockers);
    assert!(!result.cleanup_pending);
    assert!(resources.iter().all(|path| !path.exists()));
    assert!(!ownership::read(&f.paths).unwrap().contains_key(&id));
    assert_eq!(fs::read(&f.paths.manifest).unwrap(), foreign);
}

#[test]
fn historical_cleanup_publishes_receipts_recorded_on_another_device() {
    use super::super::cleanup;
    for in_ledger in [false, true] {
        let f = Fixture::new();
        let transaction_id = f.historical_install();
        let asset_id = install::asset_id(&f.source);
        let ledger = f.paths.state.join(ownership::FILE);
        if in_ledger {
            transaction::preserve_ownership(&f.paths, &transaction_id).unwrap();
            shift_recorded_devices(&ledger);
        }
        let journal = f
            .paths
            .state
            .join("backups")
            .join(&transaction_id)
            .join("journal.json");
        shift_recorded_devices(&journal);
        let shifted = in_ledger.then(|| fs::read(&ledger).unwrap());
        let report = cleanup::preview(&f.paths).unwrap();
        assert_eq!(report.items.len(), 1, "in_ledger={in_ledger}");
        assert_eq!(
            report.items[0].disposition, "remove",
            "in_ledger={in_ledger}"
        );
        let result = cleanup::apply(&f.paths, &report.plan_token).unwrap();
        assert!(
            result.blockers.is_empty(),
            "in_ledger={in_ledger}: {:?}",
            result.blockers
        );
        assert!(!result.cleanup_pending, "in_ledger={in_ledger}");
        assert!(!cleanup::outcome(&f.paths, &transaction_id).pending);
        let receipt = ownership::read(&f.paths).unwrap()[&asset_id].clone();
        let current = ownership::current(&f.paths, &asset_id).unwrap();
        assert!(!ownership::identity_changed(&receipt, &current));
        ownership::verify_existing(&f.paths, &asset_id).unwrap();
        if let Some(shifted) = shifted {
            assert_eq!(fs::read(&ledger).unwrap(), shifted);
        }
    }
}
