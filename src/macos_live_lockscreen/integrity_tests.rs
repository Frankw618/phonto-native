//! Concurrent changes are injected at actual transaction checkpoints.
use super::*;
use std::os::unix::fs::MetadataExt;

#[test]
fn ambiguous_catalog_is_inspectable_but_no_writer_can_collapse_foreign_fields() {
    let f = Fixture::new();
    let id = f.plan(false).id;
    f.install();
    let mut catalog: Value = serde_json::from_slice(&fs::read(&f.paths.manifest).unwrap()).unwrap();
    catalog["assets"][0]["outside"] = json!("placeholder");
    let raw = serde_json::to_string(&catalog).unwrap().replace(
        r#""outside":"placeholder""#,
        r#""outside":"first","outside":"last""#,
    );
    assert_eq!(raw.matches("outside").count(), 2);
    fs::write(&f.paths.manifest, raw).unwrap();
    let before = snapshot(f._root.path());
    let list = api::list_at(&f.paths).unwrap();
    assert_eq!(list["items"][0]["id"], id);
    assert_eq!(list["backend_state"], "unavailable");
    assert_eq!(list["items"][0]["can_rename"], false);
    assert_eq!(list["items"][0]["can_delete"], false);
    assert!(install::make_rename_plan(&f.paths, &id, "renamed").is_err());
    assert!(install::make_reorder_plan(&f.paths, std::slice::from_ref(&id)).is_err());
    assert!(install::make_catalog_plan(&f.paths, &id, None, true).is_err());
    assert!(super::super::durable::preview(&f.paths, &[]).is_err());
    assert!(super::super::uninstall::preview(&f.paths).is_err());
    assert_eq!(snapshot(f._root.path()), before);
}

#[test]
fn shared_legacy_media_cannot_be_offered_for_removal_or_activation() {
    for also_owned in [false, true] {
        let f = Fixture::new();
        f.historical_install();
        let id = install::asset_id(&f.source);
        let mut catalog: Value =
            serde_json::from_slice(&fs::read(&f.paths.manifest).unwrap()).unwrap();
        if also_owned {
            catalog["assets"][1]["categories"] = json!([CATEGORY, "apple-category"]);
        } else {
            catalog["assets"][0]["foreignReference"] = json!(id);
        }
        fs::write(&f.paths.manifest, serde_json::to_vec(&catalog).unwrap()).unwrap();
        let list = api::list_at(&f.paths).unwrap();
        assert_eq!(list["items"][0]["can_delete"], false);
        assert_eq!(list["items"][0]["protection_state"], "unsafe");
        assert!(install::make_catalog_plan(&f.paths, &id, None, true).is_err());
        if also_owned {
            assert!(install::make_rename_plan(&f.paths, &id, "new name").is_err());
        }
    }
}

#[test]
fn inflight_journal_reports_busy_instead_of_interrupted_and_list_does_not_create_locks() {
    let f = Fixture::new();
    let before = snapshot(f._root.path());
    api::list_at(&f.paths).unwrap();
    assert_eq!(snapshot(f._root.path()), before);
    f.install();
    let mut visited = 0;
    transaction::deletion_checked_fixture(&f.paths, &f.plan(true), |step| {
        if ["applying", "video", "thumbnail", "manifest"].contains(&step) {
            visited += 1;
            let error = api::list_at(&f.paths).unwrap_err();
            assert_eq!(protocol::code(&error), "busy");
        }
        Ok(())
    })
    .unwrap();
    assert_eq!(visited, 4);
    assert_eq!(api::list_at(&f.paths).unwrap()["backend_state"], "ready");
    let plan = f.plan(false);
    transaction::interrupted_fixture(&f.paths, &plan, "applying").unwrap();
    assert_eq!(
        api::list_at(&f.paths).unwrap()["backend_state"],
        "recovery_required"
    );
}

#[test]
fn recovery_rejects_a_later_identical_file_with_a_new_inode() {
    for interrupted in [true, false] {
        let f = Fixture::new();
        let plan = f.plan(false);
        let id = if interrupted {
            transaction::interrupted_fixture(&f.paths, &plan, "video").unwrap()
        } else {
            transaction::execute_retained_fixture(&f.paths, &plan, stage_media).unwrap()
        };
        let path = &f.paths.resources(&plan.id)[0];
        let new = f._root.path().join("external.mov");
        fs::copy(path, &new).unwrap();
        assert_ne!(
            fs::metadata(path).unwrap().ino(),
            fs::metadata(&new).unwrap().ino()
        );
        fs::rename(new, path).unwrap();
        let before = snapshot(f._root.path());
        for dry in [true, false] {
            assert!(transaction::restore(&f.paths, &id, dry).is_err());
        }
        assert_eq!(snapshot(f._root.path()), before);
    }
}

#[test]
fn ordinary_publish_and_remove_preserve_intervening_files() {
    for remove in [false, true] {
        for (index, step) in [
            (0, "applying"),
            (1, "video"),
            (0, "video_publication_prepared"),
            (1, "thumbnail_displaced"),
        ] {
            if remove && step.contains('_') {
                continue;
            }
            let f = Fixture::new();
            if remove {
                f.install();
            }
            let plan = f.plan(remove);
            let target = &f.paths.resources(&plan.id)[index];
            fs::create_dir_all(target.parent().unwrap()).unwrap();
            let before = fs::read(&f.paths.manifest).unwrap();
            let mut reached = false;
            let mut hook = |current: &str| -> Result<()> {
                if current == step {
                    let later = f._root.path().join("later");
                    fs::write(&later, b"restored externally")?;
                    fs::rename(later, target)?;
                    reached = true;
                }
                Ok(())
            };
            let result = if remove {
                transaction::deletion_checked_fixture(&f.paths, &plan, &mut hook)
            } else {
                transaction::import_checked_fixture(&f.paths, &plan, stage_media, &mut hook)
            };
            assert!(reached && result.is_err(), "{remove}/{step}");
            assert_eq!(fs::read(target).unwrap(), b"restored externally");
            assert_eq!(fs::read(&f.paths.manifest).unwrap(), before);
        }
    }
}

#[test]
fn replacement_interruptions_restore_the_same_originals() {
    for stop in [
        "video_publication_prepared",
        "video_displaced",
        "video_published",
        "video_identity_saved",
        "thumbnail_displaced",
        "thumbnail_published",
        "manifest",
    ] {
        let f = Fixture::new();
        f.install();
        let plan = f.plan(false);
        let before = f
            .paths
            .resources(&plan.id)
            .map(|p| fs::metadata(p).unwrap().ino());
        let id = transaction::interrupted_fixture(&f.paths, &plan, stop).unwrap();
        transaction::restore(&f.paths, &id, true).unwrap();
        transaction::restore(&f.paths, &id, false).unwrap();
        assert_eq!(
            before,
            f.paths
                .resources(&plan.id)
                .map(|p| fs::metadata(p).unwrap().ino()),
            "{stop}"
        );
        assert_eq!(fs::read(&f.paths.manifest).unwrap(), plan.before);
        assert_eq!(
            api::list_at(&f.paths).unwrap()["items"][0]["ownership_changed"],
            false
        );
    }
}

#[test]
fn brief_writer_contention_waits_without_discarding_a_verified_import() {
    use std::io::{self, Write};
    use std::sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    };
    struct Observer(Paths, Arc<AtomicUsize>);
    impl Write for Observer {
        fn write(&mut self, data: &[u8]) -> io::Result<usize> {
            let event: Value = serde_json::from_slice(data).unwrap();
            if event["stage"] == "committing" {
                self.1.fetch_add(1, Ordering::SeqCst);
                let lock = transaction::Lock::acquire(&self.0).unwrap();
                std::thread::spawn(move || {
                    std::thread::sleep(std::time::Duration::from_millis(80));
                    drop(lock);
                });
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
    let request = |dry_run| api::ImportOptions {
        dry_run,
        edit: edit::EditInput {
            end: Some(0.5),
            ..Default::default()
        },
        ..skip_options(f.source.clone())
    };
    api::import_inspected_at(&f.paths, request(true), false).unwrap();
    let commits = Arc::new(AtomicUsize::new(0));
    let reporter =
        protocol::Reporter::with_writer(true, Box::new(Observer(f.paths.clone(), commits.clone())));
    api::import_with_probe(
        &f.paths,
        reporter,
        request(false),
        |path| {
            let inspected = source::inspect(path)?;
            Ok((inspected.info.clone(), Some(inspected)))
        },
        false,
    )
    .unwrap();
    assert_eq!(commits.load(Ordering::SeqCst), 1);
    assert_eq!(
        api::list_at(&f.paths).unwrap()["items"]
            .as_array()
            .unwrap()
            .len(),
        1
    );
    assert_eq!(
        fs::read_dir(f.paths.state.join("backups")).unwrap().count(),
        0
    );
}

#[test]
fn prepared_catalog_tampering_cannot_publish_unreviewed_fields() {
    let f = Fixture::new();
    let plan = f.plan(false);
    let mut reached = false;
    let result = transaction::import_checked_fixture(&f.paths, &plan, stage_media, |step| {
        if step == "thumbnail" {
            let id = transaction::backend_state(&f.paths).1.unwrap();
            let path = f.paths.state.join("backups").join(id).join("after.json");
            let mut json: Value = serde_json::from_slice(&fs::read(&path)?)?;
            json["assets"][0]["foreign"] = json!(true);
            fs::write(path, serde_json::to_vec(&json)?)?;
            reached = true;
        }
        Ok(())
    });
    assert!(reached && result.is_err());
    assert_eq!(fs::read(&f.paths.manifest).unwrap(), plan.before);
    assert_eq!(transaction::backend_state(&f.paths).0, "recovery_required");
}

#[test]
fn newly_created_transaction_directories_are_private() {
    let f = Fixture::new();
    let id = f.historical_install();
    let backups = f.paths.state.join("backups");
    for dir in [&f.paths.state, &backups, &backups.join(id)] {
        assert_eq!(fs::metadata(dir).unwrap().mode() & 0o077, 0);
    }
}

#[test]
fn latest_gui_removal_can_be_restored_without_overwriting_a_later_change() {
    let f = Fixture::new();
    f.install();
    let plan = f.plan(true);
    let before = fs::read(&f.paths.manifest).unwrap();
    let files = f.paths.resources(&plan.id);
    let data = files.clone().map(|p| fs::read(p).unwrap());
    let id = transaction::remove_with_undo(&f.paths, &plan).unwrap();
    assert!(id.starts_with("txn-undo-"));
    assert_eq!(
        transaction::backend_state(&f.paths),
        ("ready", Some(id.clone()))
    );
    let after = snapshot(f._root.path());
    transaction::restore(&f.paths, &id, true).unwrap();
    assert_eq!(snapshot(f._root.path()), after);
    fs::write(&files[1], b"other writer").unwrap();
    assert!(transaction::restore(&f.paths, &id, false).is_err());
    assert_eq!(fs::read(&files[1]).unwrap(), b"other writer");
    fs::remove_file(&files[1]).unwrap();
    transaction::restore(&f.paths, &id, false).unwrap();
    assert_eq!(fs::read(&f.paths.manifest).unwrap(), before);
    assert_eq!(files.map(|p| fs::read(p).unwrap()), data);
    assert!(transaction::restore(&f.paths, &id, false).is_err());
}

#[test]
fn new_publication_consumes_only_the_previous_opt_in_deletion_undo() {
    let f = Fixture::new();
    f.install();
    let id = transaction::remove_with_undo(&f.paths, &f.plan(true)).unwrap();
    f.install();
    assert!(!f.paths.state.join("backups").join(&id).exists());
    assert!(transaction::restore(&f.paths, &id, true).is_err());
    assert!(
        f.paths
            .resources(&f.plan(false).id)
            .iter()
            .all(|p| p.exists())
    );
}

#[test]
fn comparison_result_requires_a_complete_self_consistent_ledger() {
    let fixture: Value = serde_json::from_str(include_str!(
        "../../tests/fixtures/protocol/check-preview.json"
    ))
    .unwrap();
    for (field, replacement) in [
        ("preview_id", json!(null)),
        ("preview_id", json!("00000000-0000-0000-0000-000000000000")),
        ("preview_times", json!([0.0, 0.25, 0.25, 0.75])),
        ("preview_times", json!([0.0, 0.25, 0.5, 1.0])),
        ("frames", json!(3)),
        ("output_duration_seconds", json!(5.5)),
    ] {
        let mut changed = fixture.clone();
        changed[field] = replacement;
        assert!(protocol::validate_wire_value(&changed).is_err(), "{field}");
    }
}

#[test]
fn unrelated_transaction_cannot_be_relabelled_as_an_undoable_removal() {
    let f = Fixture::new();
    f.install();
    let id = transaction::remove_with_undo(&f.paths, &f.plan(true)).unwrap();
    let path = f.paths.state.join("backups").join(&id).join("journal.json");
    let mut value: Value = serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
    value["remove"] = json!(false);
    fs::write(&path, serde_json::to_vec(&value).unwrap()).unwrap();
    let before = snapshot(f._root.path());
    assert_eq!(transaction::backend_state(&f.paths).0, "unavailable");
    assert!(transaction::restore(&f.paths, &id, false).is_err());
    assert_eq!(snapshot(f._root.path()), before);
}
