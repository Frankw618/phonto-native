use super::super::{cleanup, durable};
use super::*;
use std::os::unix::fs::{MetadataExt, symlink};
use std::panic::{AssertUnwindSafe, catch_unwind};

fn protect(f: &Fixture) -> String {
    let id = install::asset_id(&f.source);
    let report = durable::preview(&f.paths, std::slice::from_ref(&id)).unwrap();
    assert_eq!(report.protect_count, 1);
    let (status, result) =
        durable::apply(&f.paths, std::slice::from_ref(&id), &report.plan_token).unwrap();
    assert_eq!(status, durable::MaintenanceStatus::Completed);
    assert_eq!(result.completed_count, 1);
    id
}
fn master(f: &Fixture, id: &str) -> PathBuf {
    let catalog: Value = serde_json::from_slice(&fs::read(&f.paths.manifest).unwrap()).unwrap();
    let asset = catalog["assets"]
        .as_array()
        .unwrap()
        .iter()
        .find(|a| a["id"] == id)
        .unwrap();
    f.paths
        .state
        .join(durable::ROOT)
        .join(id)
        .join(asset[durable::ASSET_KEY]["generation"].as_str().unwrap())
}
fn repair_plan(f: &Fixture, id: &str) -> install::Plan {
    let bytes = fs::read(&f.paths.manifest).unwrap();
    install::Plan {
        id: id.into(),
        remove: false,
        before: bytes.clone(),
        after: bytes,
        selected_store: None,
        existed: true,
    }
}
fn repair_stage(f: &Fixture, id: &str, stage: &Path) -> Result<()> {
    let dir = master(f, id);
    for (i, name) in ["video.mov", "thumbnail.png"].iter().enumerate() {
        if !f.paths.resources(id)[i].exists() {
            transaction::atomic_copy(&dir.join(name), &stage.join(format!("new-{name}")))?;
        }
    }
    Ok(())
}

#[test]
fn protection_is_explicit_and_list_preview_are_write_free() {
    let f = Fixture::new();
    f.install();
    let before = snapshot(f._root.path());
    let listed = api::list_at(&f.paths).unwrap();
    assert_eq!(listed["items"][0]["protection_state"], "unprotected");
    let report = durable::preview(&f.paths, &[]).unwrap();
    assert_eq!(report.protect_count, 1);
    assert_eq!(snapshot(f._root.path()), before);
    let identity = media_identity(&f.paths, &install::asset_id(&f.source));
    let selection = fs::read(&f.paths.selection).unwrap();
    let id = protect(&f);
    assert_eq!(media_identity(&f.paths, &id), identity);
    assert_eq!(fs::read(&f.paths.selection).unwrap(), selection);
    let listed = api::list_at(&f.paths).unwrap();
    assert_eq!(listed["items"][0]["protection_state"], "protected");
    assert_eq!(
        listed["items"][0]["durable_bytes"].as_u64(),
        Some(mov_fixture().len() as u64 + png_fixture().len() as u64)
    );
    let before = snapshot(f._root.path());
    api::list_at(&f.paths).unwrap();
    durable::preview(&f.paths, &[]).unwrap();
    assert_eq!(snapshot(f._root.path()), before);
}

#[test]
fn missing_video_repairs_without_source_or_touching_thumbnail_catalog_selection() {
    let f = Fixture::new();
    f.install();
    let id = protect(&f);
    let targets = f.paths.resources(&id);
    let thumbnail = fs::metadata(&targets[1]).unwrap();
    let catalog_meta = fs::metadata(&f.paths.manifest).unwrap();
    let catalog = fs::read(&f.paths.manifest).unwrap();
    let selection = fs::read(&f.paths.selection).unwrap();
    fs::remove_file(&targets[0]).unwrap();
    fs::remove_file(&f.source).unwrap();
    let listed = api::list_at(&f.paths).unwrap();
    assert_eq!(listed["items"][0]["can_repair"], true);
    let preview = durable::preview(&f.paths, std::slice::from_ref(&id)).unwrap();
    assert_eq!(preview.repair_count, 1);
    assert_eq!(preview.items[0].bytes, mov_fixture().len() as u64);
    let (status, _) =
        durable::apply(&f.paths, std::slice::from_ref(&id), &preview.plan_token).unwrap();
    assert_eq!(status, durable::MaintenanceStatus::Completed);
    assert_eq!(fs::read(&targets[0]).unwrap(), mov_fixture());
    assert_eq!(fs::metadata(&targets[1]).unwrap().ino(), thumbnail.ino());
    assert_eq!(
        fs::metadata(&targets[1]).unwrap().ctime_nsec(),
        thumbnail.ctime_nsec()
    );
    assert_eq!(fs::read(&f.paths.manifest).unwrap(), catalog);
    assert_eq!(
        fs::metadata(&f.paths.manifest).unwrap().ino(),
        catalog_meta.ino()
    );
    assert_eq!(fs::read(&f.paths.selection).unwrap(), selection);
    assert_eq!(
        api::list_at(&f.paths).unwrap()["items"][0]["resource_state"],
        "ready"
    );
}

#[test]
fn missing_pair_repairs_and_unprotected_missing_pair_is_unavailable() {
    let f = Fixture::new();
    f.install();
    let id = protect(&f);
    for p in f.paths.resources(&id) {
        fs::remove_file(p).unwrap();
    }
    let report = durable::preview(&f.paths, &[]).unwrap();
    assert_eq!(report.repair_count, 1);
    durable::apply(&f.paths, &[], &report.plan_token).unwrap();
    assert_eq!(
        fs::read(f.paths.resources(&id)[0].clone()).unwrap(),
        mov_fixture()
    );
    let g = Fixture::new();
    g.install();
    fs::remove_file(&g.paths.resources(&install::asset_id(&g.source))[0]).unwrap();
    let before = snapshot(g._root.path());
    let report = durable::preview(&g.paths, &[]).unwrap();
    assert_eq!(report.unavailable_count, 1);
    assert_eq!(report.repair_count, 0);
    assert_eq!(snapshot(g._root.path()), before);
}

#[test]
fn tampered_master_and_changed_surviving_resource_block_without_overwrite() {
    for tamper_master in [true, false] {
        let f = Fixture::new();
        f.install();
        let id = protect(&f);
        fs::remove_file(&f.paths.resources(&id)[0]).unwrap();
        let path = if tamper_master {
            master(&f, &id).join("video.mov")
        } else {
            f.paths.resources(&id)[1].clone()
        };
        fs::write(path, b"later unrelated data").unwrap();
        let before = snapshot(f._root.path());
        let report = durable::preview(&f.paths, &[]).unwrap();
        assert_eq!(report.blocked_count, 1);
        assert!(
            !api::list_at(&f.paths).unwrap()["items"][0]["can_repair"]
                .as_bool()
                .unwrap_or(false)
        );
        assert!(api::list_at(&f.paths).unwrap()["items"][0]["durable_bytes"].is_null());
        assert!(durable::apply(&f.paths, &[], &report.plan_token).is_err());
        assert_eq!(snapshot(f._root.path()), before);
    }
}

#[test]
fn stale_confirmation_foreign_references_and_symlinks_are_rejected() {
    let f = Fixture::new();
    f.install();
    let report = durable::preview(&f.paths, &[]).unwrap();
    let mut catalog: Value = serde_json::from_slice(&fs::read(&f.paths.manifest).unwrap()).unwrap();
    catalog["future"] = json!({"later":true});
    fs::write(&f.paths.manifest, serde_json::to_vec(&catalog).unwrap()).unwrap();
    let before = snapshot(f._root.path());
    assert_eq!(
        protocol::code(&durable::apply(&f.paths, &[], &report.plan_token).unwrap_err()),
        "catalog_changed"
    );
    assert_eq!(snapshot(f._root.path()), before);
    let id = protect(&f);
    let target = f.paths.resources(&id)[0].clone();
    catalog = serde_json::from_slice(&fs::read(&f.paths.manifest).unwrap()).unwrap();
    catalog["assets"][0]["foreign-resource"] = json!(install::file_url(&target));
    fs::write(&f.paths.manifest, serde_json::to_vec(&catalog).unwrap()).unwrap();
    assert_eq!(durable::preview(&f.paths, &[]).unwrap().blocked_count, 1);
    let g = Fixture::new();
    g.install();
    let id = protect(&g);
    let master_file = master(&g, &id).join("video.mov");
    fs::remove_file(&master_file).unwrap();
    symlink(&g.source, &master_file).unwrap();
    assert_eq!(durable::preview(&g.paths, &[]).unwrap().blocked_count, 1);
}

#[test]
fn repair_publication_before_identity_save_remains_recoverable() {
    for point in [
        "video_publication_prepared",
        "video_published",
        "video_publication_synced",
        "video_identity_saved",
        "thumbnail_publication_prepared",
        "thumbnail_published",
        "thumbnail_publication_synced",
        "thumbnail_identity_saved",
    ] {
        let f = Fixture::new();
        f.install();
        let id = protect(&f);
        for path in f.paths.resources(&id) {
            fs::remove_file(path).unwrap();
        }
        let before_catalog = fs::read(&f.paths.manifest).unwrap();
        let before_selection = fs::read(&f.paths.selection).unwrap();
        let interrupted = catch_unwind(AssertUnwindSafe(|| {
            transaction::resource_checked_fixture(
                &f.paths,
                &repair_plan(&f, &id),
                true,
                |stage| repair_stage(&f, &id, stage),
                |actual| {
                    if actual == point {
                        panic!("process death after file publication before identity save");
                    }
                    Ok(())
                },
            )
        }));
        assert!(interrupted.is_err());
        let backup = transaction::backend_state(&f.paths).1.unwrap();
        transaction::restore(&f.paths, &backup, false).unwrap();
        assert!(f.paths.resources(&id).iter().all(|path| !path.exists()));
        assert_eq!(fs::read(&f.paths.manifest).unwrap(), before_catalog);
        assert_eq!(fs::read(&f.paths.selection).unwrap(), before_selection);
        assert_eq!(transaction::backend_state(&f.paths).0, "ready");
        let report = durable::preview(&f.paths, std::slice::from_ref(&id)).unwrap();
        durable::apply(&f.paths, &[id], &report.plan_token).unwrap();
    }
}

#[test]
fn repair_publication_sync_failure_rolls_back_and_keeps_the_master() {
    for point in ["video_published", "thumbnail_published"] {
        let f = Fixture::new();
        f.install();
        let id = protect(&f);
        let master_before = snapshot(&master(&f, &id));
        for path in f.paths.resources(&id) {
            fs::remove_file(path).unwrap();
        }
        let result = transaction::resource_checked_fixture(
            &f.paths,
            &repair_plan(&f, &id),
            true,
            |stage| repair_stage(&f, &id, stage),
            |actual| {
                if actual == point {
                    return Err(
                        std::io::Error::other("simulated publication parent sync failure").into(),
                    );
                }
                Ok(())
            },
        );
        assert!(result.is_err());
        assert_eq!(transaction::backend_state(&f.paths).0, "ready");
        assert!(f.paths.resources(&id).iter().all(|path| !path.exists()));
        assert_eq!(snapshot(&master(&f, &id)), master_before);
        let preview = cleanup::preview_backups(&f.paths).unwrap();
        assert!(preview.blockers.is_empty(), "{:?}", preview.blockers);
    }
}

#[test]
fn pending_publication_recovery_rejects_replaced_and_modified_files() {
    for scenario in ["replacement", "changed_bytes", "recorded_identity_changed"] {
        let f = Fixture::new();
        f.install();
        let id = protect(&f);
        let target = f.paths.resources(&id)[0].clone();
        fs::remove_file(&target).unwrap();
        let stop = if scenario == "recorded_identity_changed" {
            "video_identity_saved"
        } else {
            "video_published"
        };
        let interrupted = catch_unwind(AssertUnwindSafe(|| {
            transaction::resource_checked_fixture(
                &f.paths,
                &repair_plan(&f, &id),
                true,
                |stage| repair_stage(&f, &id, stage),
                |actual| {
                    if actual == stop {
                        panic!("interrupted publication");
                    }
                    Ok(())
                },
            )
        }));
        assert!(interrupted.is_err());
        if scenario == "replacement" {
            let replacement = f._root.path().join("same-byte-foreign-copy.mov");
            fs::copy(&target, &replacement).unwrap();
            fs::rename(replacement, &target).unwrap();
        } else if scenario == "changed_bytes" {
            fs::write(&target, b"external edit").unwrap();
        } else {
            let bytes = fs::read(&target).unwrap();
            fs::write(&target, bytes).unwrap();
        }
        let before = snapshot(f._root.path());
        let backup = transaction::backend_state(&f.paths).1.unwrap();
        assert!(transaction::restore(&f.paths, &backup, false).is_err());
        assert_eq!(snapshot(f._root.path()), before);
    }
}

#[test]
fn replaced_publication_witness_is_retained_during_failed_repair_cleanup() {
    let f = Fixture::new();
    f.install();
    let id = protect(&f);
    fs::remove_file(&f.paths.resources(&id)[0]).unwrap();
    let mut retained = None;
    let result = transaction::resource_checked_fixture(
        &f.paths,
        &repair_plan(&f, &id),
        true,
        |stage| repair_stage(&f, &id, stage),
        |point| {
            if point == "video_publication_prepared" {
                let backup = transaction::backend_state(&f.paths).1.unwrap();
                let witness = f
                    .paths
                    .state
                    .join("backups")
                    .join(backup)
                    .join("publish-video.mov");
                let external = f._root.path().join("external-witness");
                fs::copy(&witness, &external)?;
                fs::rename(external, &witness)?;
                retained = Some(witness);
            }
            Ok(())
        },
    );
    assert!(result.is_err());
    let witness = retained.unwrap();
    assert!(witness.exists());
    let before = fs::read(&witness).unwrap();
    let report = cleanup::preview_backups(&f.paths).unwrap();
    assert!(!report.blockers.is_empty());
    cleanup::apply(&f.paths, &report.plan_token).unwrap();
    assert_eq!(fs::read(&witness).unwrap(), before);
    assert!(!f.paths.resources(&id)[0].exists());
}

#[test]
fn publication_claim_never_authorizes_an_existing_target() {
    let f = Fixture::new();
    f.install();
    let id = protect(&f);
    let target = f.paths.resources(&id)[0].clone();
    fs::remove_file(&target).unwrap();
    let result = transaction::resource_checked_fixture(
        &f.paths,
        &repair_plan(&f, &id),
        true,
        |stage| repair_stage(&f, &id, stage),
        |point| {
            if point == "video_publication_prepared" {
                fs::write(&target, mov_fixture())?;
            }
            Ok(())
        },
    );
    assert!(result.is_err());
    assert_eq!(fs::read(&target).unwrap(), mov_fixture());
    assert_eq!(transaction::backend_state(&f.paths).0, "recovery_required");
}

#[test]
fn legacy_repair_journals_without_publication_claims_remain_recoverable() {
    for stop in ["applying", "video_identity_saved"] {
        let f = Fixture::new();
        f.install();
        let id = protect(&f);
        fs::remove_file(&f.paths.resources(&id)[0]).unwrap();
        let interrupted = catch_unwind(AssertUnwindSafe(|| {
            transaction::resource_checked_fixture(
                &f.paths,
                &repair_plan(&f, &id),
                true,
                |stage| repair_stage(&f, &id, stage),
                |point| {
                    if point == stop {
                        panic!("legacy interruption");
                    }
                    Ok(())
                },
            )
        }));
        assert!(interrupted.is_err());
        let backup = transaction::backend_state(&f.paths).1.unwrap();
        let path = f
            .paths
            .state
            .join("backups")
            .join(&backup)
            .join("journal.json");
        let mut journal: Value = serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
        assert_eq!(journal["version"], 12);
        // v6/v8 retained both copies of present resources.
        for prefix in ["old", "new"] {
            fs::copy(
                &f.paths.resources(&id)[1],
                path.parent()
                    .unwrap()
                    .join(format!("{prefix}-thumbnail.png")),
            )
            .unwrap();
        }
        journal["version"] = json!(6);
        journal["repair_identity"]
            .as_object_mut()
            .unwrap()
            .remove("publication");
        fs::write(path, serde_json::to_vec(&journal).unwrap()).unwrap();
        transaction::restore(&f.paths, &backup, false).unwrap();
        assert!(!f.paths.resources(&id)[0].exists());
    }
}

#[test]
fn repair_interruptions_roll_back_only_new_files_and_can_be_retried() {
    for stop in ["applying", "video", "thumbnail", "manifest"] {
        let f = Fixture::new();
        f.install();
        let id = protect(&f);
        fs::remove_file(&f.paths.resources(&id)[0]).unwrap();
        let thumbnail = fs::metadata(&f.paths.resources(&id)[1]).unwrap().ino();
        let plan = repair_plan(&f, &id);
        let interrupted = catch_unwind(AssertUnwindSafe(|| {
            transaction::resource_checked_fixture(
                &f.paths,
                &plan,
                true,
                |stage| repair_stage(&f, &id, stage),
                |point| {
                    if point == stop {
                        panic!("simulated process death")
                    }
                    Ok(())
                },
            )
        }));
        assert!(interrupted.is_err());
        let (state, backup) = transaction::backend_state(&f.paths);
        assert_eq!(state, "recovery_required");
        transaction::restore(&f.paths, &backup.unwrap(), false).unwrap();
        assert!(!f.paths.resources(&id)[0].exists());
        assert_eq!(
            fs::metadata(&f.paths.resources(&id)[1]).unwrap().ino(),
            thumbnail
        );
        let report = durable::preview(&f.paths, &[]).unwrap();
        durable::apply(&f.paths, &[], &report.plan_token).unwrap();
        assert_eq!(
            api::list_at(&f.paths).unwrap()["items"][0]["resource_state"],
            "ready"
        );
    }
}

#[test]
fn repair_never_clobbers_a_file_appearing_after_preflight() {
    let f = Fixture::new();
    f.install();
    let id = protect(&f);
    let target = f.paths.resources(&id)[0].clone();
    fs::remove_file(&target).unwrap();
    let result = transaction::resource_checked_fixture(
        &f.paths,
        &repair_plan(&f, &id),
        true,
        |stage| repair_stage(&f, &id, stage),
        |point| {
            if point == "applying" {
                fs::write(&target, b"other writer")?;
            }
            Ok(())
        },
    );
    assert!(result.is_err());
    assert_eq!(fs::read(target).unwrap(), b"other writer");
}

#[test]
fn interrupted_repair_refuses_same_bytes_in_a_replacement_inode() {
    let f = Fixture::new();
    f.install();
    let id = protect(&f);
    let target = f.paths.resources(&id)[0].clone();
    fs::remove_file(&target).unwrap();
    let interrupted = catch_unwind(AssertUnwindSafe(|| {
        transaction::resource_checked_fixture(
            &f.paths,
            &repair_plan(&f, &id),
            true,
            |stage| repair_stage(&f, &id, stage),
            |point| {
                if point == "video" {
                    panic!("simulated interruption")
                }
                Ok(())
            },
        )
    }));
    assert!(interrupted.is_err());
    let backup = transaction::backend_state(&f.paths).1.unwrap();
    let bytes = fs::read(&target).unwrap();
    fs::remove_file(&target).unwrap();
    fs::write(&target, &bytes).unwrap();
    let inode = fs::metadata(&target).unwrap().ino();
    assert!(transaction::restore(&f.paths, &backup, false).is_err());
    assert_eq!(fs::metadata(target).unwrap().ino(), inode);
}

#[test]
fn deleting_wallpaper_removes_durable_copies_and_cannot_resurrect_it() {
    let f = Fixture::new();
    f.install();
    let id = protect(&f);
    let parent = f.paths.state.join(durable::ROOT).join(&id);
    api::remove_at(
        &f.paths,
        &id,
        false,
        &protocol::Reporter::with_writer(true, Box::new(std::io::sink())),
        false,
    )
    .unwrap();
    assert!(!parent.exists());
    assert!(f.paths.state.join(durable::ROOT).is_dir());
    assert!(
        api::list_at(&f.paths).unwrap()["items"]
            .as_array()
            .unwrap()
            .is_empty()
    );
    assert!(durable::preview(&f.paths, &[id]).is_err());
}

#[test]
fn terminal_replacement_cleanup_retires_old_generation_but_cleanup_keeps_active_master() {
    let f = Fixture::new();
    f.install();
    let id = protect(&f);
    let old = master(&f, &id);
    let mut plan = f.plan(false);
    let reference = durable::prepare_import(&mut plan).unwrap();
    transaction::execute(&f.paths, &plan, |stage| {
        stage_media(stage)?;
        durable::publish(
            &f.paths,
            &id,
            &reference,
            &[stage.join("new-video.mov"), stage.join("new-thumbnail.png")],
        )
    })
    .unwrap();
    assert!(!old.exists());
    let active = master(&f, &id);
    assert!(active.is_dir());
    let before = snapshot(&active);
    let report = cleanup::preview_backups(&f.paths).unwrap();
    cleanup::apply(&f.paths, &report.plan_token).unwrap();
    assert_eq!(snapshot(&active), before);
}

#[test]
fn partial_durable_cleanup_resumes_and_refuses_replaced_survivors() {
    for replace in [false, true] {
        let f = Fixture::new();
        f.install();
        let id = protect(&f);
        let saved = durable::snapshot(&f.paths, &id).unwrap().unwrap();
        let dir = master(&f, &id);
        fs::remove_file(dir.join("video.mov")).unwrap();
        if replace {
            fs::write(dir.join("thumbnail.png"), b"unrelated replacement").unwrap();
        }
        let result = durable::retire(&f.paths, &id, &saved, None);
        if replace {
            assert!(result.is_err());
            assert_eq!(
                fs::read(dir.join("thumbnail.png")).unwrap(),
                b"unrelated replacement"
            );
        } else {
            result.unwrap();
            assert!(!dir.exists());
        }
    }
}

#[test]
fn invalid_and_duplicate_resource_scopes_do_not_write() {
    let f = Fixture::new();
    f.install();
    let id = install::asset_id(&f.source);
    let before = snapshot(f._root.path());
    for ids in [vec!["../../outside".into()], vec![id.clone(), id]] {
        assert!(durable::preview(&f.paths, &ids).is_err());
    }
    assert_eq!(snapshot(f._root.path()), before);
}

#[test]
fn partial_batch_reports_prior_commits_and_never_adopts_later_source_changes() {
    let f = Fixture::new();
    f.install();
    let second = f._root.path().join("second.mp4");
    fs::write(&second, b"synthetic source").unwrap();
    let plan = install::make_plan(&f.paths, &second, Some("Second"), false).unwrap();
    transaction::execute(&f.paths, &plan, stage_media).unwrap();
    let first_id = install::asset_id(&f.source);
    let second_id = install::asset_id(&second);
    let ids = vec![first_id.clone(), second_id.clone()];
    let report = durable::preview(&f.paths, &ids).unwrap();
    let (status, result) = durable::apply_checked(&f.paths, &ids, &report.plan_token, |id| {
        if id == first_id {
            fs::write(
                &f.paths.resources(&second_id)[0],
                b"changed after confirmation",
            )?;
        }
        Ok(())
    })
    .unwrap();
    assert_eq!(status, durable::MaintenanceStatus::Partial);
    assert_eq!(result.completed_count, 1);
    assert!(result.failure.is_some());
    assert!(master(&f, &first_id).is_dir());
    assert_eq!(
        fs::read(&f.paths.resources(&second_id)[0]).unwrap(),
        b"changed after confirmation"
    );
}

#[test]
fn complete_uninstall_counts_and_removes_both_deployed_and_durable_resources() {
    use super::super::uninstall;
    let f = Fixture::new();
    f.install();
    protect(&f);
    let bytes = (mov_fixture().len() + png_fixture().len()) as u64;
    let report = uninstall::preview(&f.paths).unwrap();
    assert!(report.blockers.is_empty(), "{:?}", report.blockers);
    assert_eq!(report.managed_bytes, bytes * 2);
    let result = uninstall::execute(&f.paths, &report.plan_token).unwrap();
    assert!(!result.cleanup_pending, "{:?}", result.blockers);
    assert!(
        fs::read_dir(f.paths.state.join(durable::ROOT))
            .unwrap()
            .next()
            .is_none()
    );
    let finalization = uninstall::finalize_state(&f.paths, true, None).unwrap();
    assert!(
        finalization.blockers.is_empty(),
        "{:?}",
        finalization.blockers
    );
    uninstall::finalize_state(&f.paths, false, Some(&finalization.plan_token)).unwrap();
    assert!(!f.paths.state.exists());
}

#[test]
fn interrupted_uninstall_retains_master_proof_and_resumes_cleanup() {
    use super::super::uninstall;
    let f = Fixture::new();
    f.install();
    let id = protect(&f);
    let saved = master(&f, &id);
    let report = uninstall::preview(&f.paths).unwrap();
    let interrupted = catch_unwind(AssertUnwindSafe(|| {
        uninstall::resource_checked_fixture(&f.paths, &report.plan_token, |point| {
            if point == "finalizing" {
                panic!("simulated uninstall interruption");
            }
            Ok(())
        })
    }));
    assert!(interrupted.is_err());
    assert!(saved.exists());
    let review = uninstall::preview(&f.paths).unwrap();
    let result = uninstall::execute(&f.paths, &review.plan_token).unwrap();
    assert!(!result.cleanup_pending, "{:?}", result.blockers);
    assert!(!saved.exists());
}

#[test]
fn pending_delete_cleanup_estimate_includes_durable_copies() {
    let f = Fixture::new();
    f.install();
    let id = protect(&f);
    let durable_bytes = (mov_fixture().len() + png_fixture().len()) as u64;
    let backup =
        transaction::execute_retained_fixture(&f.paths, &f.plan(true), |_| Ok(())).unwrap();
    let dir = f.paths.state.join("backups").join(&backup);
    let transaction_bytes: u64 = fs::read_dir(dir)
        .unwrap()
        .map(|e| e.unwrap().metadata().unwrap().len())
        .sum();
    let report = cleanup::preview_backups(&f.paths).unwrap();
    assert_eq!(report.reclaimable_bytes, transaction_bytes + durable_bytes);
    cleanup::apply(&f.paths, &report.plan_token).unwrap();
    assert!(!f.paths.state.join(durable::ROOT).join(id).exists());
}

#[test]
fn changed_master_after_delete_commit_is_retained_and_reports_cleanup_pending() {
    let f = Fixture::new();
    f.install();
    let id = protect(&f);
    let dir = master(&f, &id);
    let backup = transaction::deletion_checked_fixture(&f.paths, &f.plan(true), |point| {
        if point == "manifest" {
            fs::write(dir.join("video.mov"), b"later unrelated content")?;
        }
        Ok(())
    })
    .unwrap();
    assert!(cleanup::outcome(&f.paths, &backup).pending);
    assert_eq!(
        fs::read(dir.join("video.mov")).unwrap(),
        b"later unrelated content"
    );
    assert!(
        api::list_at(&f.paths).unwrap()["items"]
            .as_array()
            .unwrap()
            .is_empty()
    );
    assert!(durable::preview(&f.paths, &[id]).is_err());
}

#[test]
fn resource_wire_contract_rejects_false_completion_and_invalid_availability() {
    let completed: Value = serde_json::from_str(include_str!(
        "../../tests/fixtures/protocol/resources-completed.json"
    ))
    .unwrap();
    for change in ["count", "failure", "missing"] {
        let mut value = completed.clone();
        match change {
            "count" => value["report"]["completed_count"] = json!(1),
            "failure" => value["report"]["failure"] = json!("failure hidden by completed"),
            _ => {
                value["report"]
                    .as_object_mut()
                    .unwrap()
                    .remove("completed_count");
            }
        }
        assert!(protocol::validate_wire_value(&value).is_err());
    }
    let mut listed: Value = serde_json::from_str(include_str!(
        "../../tests/fixtures/protocol/list-protection.json"
    ))
    .unwrap();
    listed["items"][0]["protection_state"] = json!("unsafe");
    assert!(protocol::validate_wire_value(&listed).is_err());
}

fn interrupt_master_copy(f: &Fixture) -> PathBuf {
    let id = install::asset_id(&f.source);
    interrupt_master_copy_for(f, &id)
}
fn interrupt_master_copy_for(f: &Fixture, id: &str) -> PathBuf {
    let candidate = f._root.path().join("encoded-candidate.mov");
    let mut bytes = mov_fixture();
    bytes.extend(box_bytes(b"free", &vec![0; 131072]));
    fs::write(&candidate, &bytes).unwrap();
    let mut plan = repair_plan(f, id);
    let reference = durable::prepare_import(&mut plan).unwrap();
    let catalog: Value = serde_json::from_slice(&plan.after).unwrap();
    let generation = catalog["assets"]
        .as_array()
        .unwrap()
        .iter()
        .find(|a| a["id"] == id)
        .unwrap()[durable::ASSET_KEY]["generation"]
        .as_str()
        .unwrap();
    let staged = f
        .paths
        .state
        .join(durable::STAGING_ROOT)
        .join(format!("stage-{generation}"));
    let interrupted = catch_unwind(AssertUnwindSafe(|| {
        durable::publish_checked(
            &f.paths,
            id,
            &reference,
            &[candidate, f.paths.resources(id)[1].clone()],
            |name, copied| {
                if name == "video.mov" && copied >= 65536 {
                    panic!("simulated process death during durable copy");
                }
                Ok(())
            },
        )
    }));
    assert!(interrupted.is_err());
    assert!(fs::metadata(staged.join("video.mov")).unwrap().len() < bytes.len() as u64);
    assert!(staged.join(durable::STAGING_RECORD).exists());
    staged
}

#[test]
fn deleting_asset_cleans_its_owned_staging_and_preserves_another_assets_staging() {
    let f = Fixture::new();
    f.install();
    let id = protect(&f);
    let first_stage = interrupt_master_copy(&f);
    let second = f._root.path().join("second.mp4");
    fs::write(&second, b"source").unwrap();
    let plan = install::make_plan(&f.paths, &second, Some("Other wallpaper"), false).unwrap();
    transaction::execute(&f.paths, &plan, stage_media).unwrap();
    let second_stage = interrupt_master_copy_for(&f, &plan.id);
    let second_before = snapshot(&second_stage);
    let backup = transaction::execute(&f.paths, &f.plan(true), |_| Ok(())).unwrap();
    assert!(!cleanup::outcome(&f.paths, &backup).pending);
    assert!(!first_stage.exists());
    assert_eq!(snapshot(&second_stage), second_before);
    assert!(!f.paths.state.join(durable::ROOT).join(id).exists());
}

#[test]
fn deleting_asset_resumes_its_partly_cleaned_staging_from_cleanup_owner_record() {
    let f = Fixture::new();
    f.install();
    protect(&f);
    let staged = interrupt_master_copy(&f);
    let stage_id = staged.file_name().unwrap().to_string_lossy().into_owned();
    let gc = f.paths.state.join("cleanup").join(stage_id);
    fs::create_dir_all(&gc).unwrap();
    fs::write(gc.join("hold"), b"temporary conflict").unwrap();
    let report = cleanup::preview_backups(&f.paths).unwrap();
    cleanup::apply(&f.paths, &report.plan_token).unwrap();
    assert!(staged.join("cleanup.json").exists());
    fs::remove_file(gc.join("hold")).unwrap();
    fs::remove_dir(&gc).unwrap();
    fs::rename(&staged, &gc).unwrap();
    fs::remove_file(gc.join("video.mov")).unwrap();
    fs::remove_file(gc.join(durable::STAGING_RECORD)).unwrap();
    let backup = transaction::execute(&f.paths, &f.plan(true), |_| Ok(())).unwrap();
    assert!(!cleanup::outcome(&f.paths, &backup).pending);
    assert!(!gc.exists());
}

#[test]
fn unrelated_unknown_staging_does_not_strand_an_owned_wallpaper_deletion() {
    let f = Fixture::new();
    f.install();
    protect(&f);
    let owned_stage = interrupt_master_copy(&f);
    let unknown = f
        .paths
        .state
        .join(durable::STAGING_ROOT)
        .join("stage-00000000-0000-4000-8000-000000000000");
    fs::create_dir(&unknown).unwrap();
    fs::write(unknown.join("personal-note"), b"do not delete").unwrap();
    let backup = transaction::execute(&f.paths, &f.plan(true), |_| Ok(())).unwrap();
    assert!(!cleanup::outcome(&f.paths, &backup).pending);
    assert!(!owned_stage.exists());
    assert_eq!(
        fs::read(unknown.join("personal-note")).unwrap(),
        b"do not delete"
    );
    assert!(
        !cleanup::preview_backups(&f.paths)
            .unwrap()
            .blockers
            .is_empty()
    );
}

#[test]
fn interrupted_owned_staging_is_cleanable_and_does_not_block_asset_retry() {
    let f = Fixture::new();
    f.install();
    let staged = interrupt_master_copy(&f);
    let listed = api::list_at(&f.paths).unwrap();
    assert_eq!(listed["items"][0]["protection_state"], "unprotected");
    assert_eq!(listed["items"][0]["can_delete"], true);
    let id = protect(&f);
    let active = master(&f, &id);
    let before = snapshot(&active);
    let report = cleanup::preview_backups(&f.paths).unwrap();
    assert!(report.blockers.is_empty(), "{:?}", report.blockers);
    assert!(
        report
            .items
            .iter()
            .any(|item| item.kind == "durable_staging" && item.bytes > 65536)
    );
    cleanup::apply(&f.paths, &report.plan_token).unwrap();
    assert!(!staged.exists());
    assert_eq!(snapshot(&active), before);
}

#[test]
fn staging_cleanup_resumes_after_owned_files_were_partly_removed() {
    let f = Fixture::new();
    f.install();
    let staged = interrupt_master_copy(&f);
    let id = staged.file_name().unwrap().to_string_lossy().into_owned();
    let gc = f.paths.state.join("cleanup").join(&id);
    fs::create_dir_all(&gc).unwrap();
    fs::write(gc.join("hold"), b"simulate destination conflict").unwrap();
    let report = cleanup::preview_backups(&f.paths).unwrap();
    cleanup::apply(&f.paths, &report.plan_token).unwrap();
    assert!(staged.join("cleanup.json").exists());
    fs::remove_file(gc.join("hold")).unwrap();
    fs::remove_dir(&gc).unwrap();
    fs::rename(&staged, &gc).unwrap();
    fs::remove_file(gc.join("video.mov")).unwrap();
    fs::remove_file(gc.join(durable::STAGING_RECORD)).unwrap();
    let report = cleanup::preview_backups(&f.paths).unwrap();
    assert!(report.blockers.is_empty(), "{:?}", report.blockers);
    cleanup::apply(&f.paths, &report.plan_token).unwrap();
    assert!(!gc.exists());
}

#[test]
fn replaced_staging_files_and_unmarked_directories_are_retained_without_blocking_library() {
    for marked in [true, false] {
        let f = Fixture::new();
        f.install();
        let staged = interrupt_master_copy(&f);
        if marked {
            let replacement = f._root.path().join("replacement");
            fs::write(&replacement, b"unrelated data").unwrap();
            fs::rename(replacement, staged.join("video.mov")).unwrap();
        } else {
            fs::remove_file(staged.join(durable::STAGING_RECORD)).unwrap();
        }
        let listed = api::list_at(&f.paths).unwrap();
        assert_eq!(listed["items"][0]["can_delete"], true);
        assert_eq!(listed["items"][0]["protection_state"], "unprotected");
        let report = cleanup::preview_backups(&f.paths).unwrap();
        assert!(!report.blockers.is_empty());
        let before = snapshot(&staged);
        cleanup::apply(&f.paths, &report.plan_token).unwrap();
        assert_eq!(snapshot(&staged), before);
    }
}

#[test]
fn complete_uninstall_includes_interrupted_owned_staging() {
    use super::super::uninstall;
    let f = Fixture::new();
    f.install();
    let staged = interrupt_master_copy(&f);
    protect(&f);
    let report = uninstall::preview(&f.paths).unwrap();
    assert!(report.blockers.is_empty(), "{:?}", report.blockers);
    let result = uninstall::execute(&f.paths, &report.plan_token).unwrap();
    assert!(!result.cleanup_pending, "{:?}", result.blockers);
    assert!(!staged.exists());
    let finalization = uninstall::finalize_state(&f.paths, true, None).unwrap();
    uninstall::finalize_state(&f.paths, false, Some(&finalization.plan_token)).unwrap();
    assert!(!f.paths.state.exists());
}

#[test]
fn another_assets_commit_cannot_discard_unfinished_durable_retirement_proof() {
    for partly_removed in [false, true] {
        let f = Fixture::new();
        f.install();
        let id = protect(&f);
        let old = master(&f, &id);
        let mut plan = f.plan(false);
        let reference = durable::prepare_import(&mut plan).unwrap();
        let backup = transaction::execute_retained_fixture(&f.paths, &plan, |stage| {
            stage_media(stage)?;
            durable::publish(
                &f.paths,
                &id,
                &reference,
                &[stage.join("new-video.mov"), stage.join("new-thumbnail.png")],
            )
        })
        .unwrap();
        let active = master(&f, &id);
        if partly_removed {
            fs::remove_file(old.join("video.mov")).unwrap();
        }
        fs::write(old.join("later-blocker"), b"retain until reviewed").unwrap();
        assert!(cleanup::finish_transaction(&f.paths, &backup).pending);
        let second = f._root.path().join("second-asset.mp4");
        fs::write(&second, b"source").unwrap();
        let second_plan =
            install::make_plan(&f.paths, &second, Some("Second asset"), false).unwrap();
        transaction::execute(&f.paths, &second_plan, stage_media).unwrap();
        fs::remove_file(old.join("later-blocker")).unwrap();
        let report = cleanup::preview_backups(&f.paths).unwrap();
        assert!(report.blockers.is_empty(), "{:?}", report.blockers);
        assert!(report.reclaimable_bytes > 0);
        cleanup::apply(&f.paths, &report.plan_token).unwrap();
        assert!(!old.exists());
        assert!(active.exists());
        assert!(!f.paths.state.join("backups").join(&backup).exists());
        assert_eq!(
            api::list_at(&f.paths).unwrap()["items"]
                .as_array()
                .unwrap()
                .len(),
            2
        );
        assert_eq!(
            api::list_at(&f.paths).unwrap()["items"][0]["protection_state"],
            "protected"
        );
    }
}

#[test]
fn unchanged_maintenance_preview_counts_unreferenced_complete_generations() {
    let f = Fixture::new();
    f.install();
    let id = protect(&f);
    let mut plan = f.plan(false);
    let reference = durable::prepare_import(&mut plan).unwrap();
    durable::publish(&f.paths, &id, &reference, &f.paths.resources(&id)).unwrap();
    let report = durable::preview(&f.paths, &[]).unwrap();
    assert_eq!(report.items[0].action, "none");
    assert_eq!(
        report.durable_bytes,
        (mov_fixture().len() + png_fixture().len()) as u64 * 2
    );
    assert_eq!(
        api::list_at(&f.paths).unwrap()["items"][0]["durable_bytes"].as_u64(),
        Some(report.durable_bytes)
    );
}

#[test]
fn streamed_protection_rejects_source_and_destination_changes_during_copy() {
    use std::io::{Seek, Write};
    for mutation in ["source-write", "source-replace", "destination-write"] {
        let f = Fixture::new();
        f.install();
        let id = install::asset_id(&f.source);
        let resources = f.paths.resources(&id);
        let catalog = fs::read(&f.paths.manifest).unwrap();
        let source_bytes = fs::read(&resources[0]).unwrap();
        let mut plan = f.plan(false);
        let reference = durable::prepare_import(&mut plan).unwrap();
        let after: Value = serde_json::from_slice(&plan.after).unwrap();
        let generation = after["assets"]
            .as_array()
            .unwrap()
            .iter()
            .find(|a| a["id"] == id)
            .unwrap()[durable::ASSET_KEY]["generation"]
            .as_str()
            .unwrap();
        let mut changed = false;
        let result =
            durable::publish_checked(&f.paths, &id, &reference, &resources, |name, count| {
                if name == "video.mov" && count > 0 && !changed {
                    changed = true;
                    if mutation == "source-replace" {
                        let replacement = f._root.path().join("replacement.mov");
                        fs::write(&replacement, &source_bytes)?;
                        fs::rename(replacement, &resources[0])?;
                    } else {
                        let target = if mutation == "source-write" {
                            resources[0].clone()
                        } else {
                            fs::read_dir(f.paths.state.join(durable::STAGING_ROOT))?
                                .next()
                                .unwrap()?
                                .path()
                                .join("video.mov")
                        };
                        let mut file = fs::OpenOptions::new().write(true).open(target)?;
                        file.seek(std::io::SeekFrom::Start(0))?;
                        file.write_all(&[0xff])?;
                        file.sync_all()?;
                    }
                }
                Ok(())
            });
        assert!(changed);
        assert!(
            result.is_err(),
            "{mutation} must not publish mixed evidence"
        );
        assert!(
            !f.paths
                .state
                .join(durable::ROOT)
                .join(&id)
                .join(generation)
                .exists()
        );
        assert_eq!(fs::read(&f.paths.manifest).unwrap(), catalog);
    }
}

#[test]
fn completed_generation_before_journal_is_explicitly_cleanable_for_new_and_existing_assets() {
    for existing in [false, true] {
        let f = Fixture::new();
        if existing {
            f.install();
            protect(&f);
        }
        let id = install::asset_id(&f.source);
        let active = if existing {
            Some(master(&f, &id))
        } else {
            None
        };
        let mut plan = f.plan(false);
        let reference = durable::prepare_import(&mut plan).unwrap();
        let staged_source = f._root.path().join("encoded");
        fs::create_dir(&staged_source).unwrap();
        stage_media(&staged_source).unwrap();
        durable::publish(
            &f.paths,
            &id,
            &reference,
            &[
                staged_source.join("new-video.mov"),
                staged_source.join("new-thumbnail.png"),
            ],
        )
        .unwrap();
        // Simulates death after generation publication and before journal or
        // catalog publication: no active writer or recovery record owns it.
        let before_catalog = fs::read(&f.paths.manifest).unwrap();
        let before_selection = fs::read(&f.paths.selection).unwrap();
        let report = cleanup::preview_backups(&f.paths).unwrap();
        assert!(report.blockers.is_empty(), "{:?}", report.blockers);
        assert_eq!(
            report
                .items
                .iter()
                .filter(|item| item.kind == "durable_generation")
                .count(),
            1
        );
        cleanup::apply(&f.paths, &report.plan_token).unwrap();
        assert_eq!(fs::read(&f.paths.manifest).unwrap(), before_catalog);
        assert_eq!(fs::read(&f.paths.selection).unwrap(), before_selection);
        let remaining = fs::read_dir(f.paths.state.join(durable::ROOT).join(&id))
            .unwrap()
            .count();
        assert_eq!(remaining, usize::from(existing));
        if let Some(active) = active {
            assert!(active.exists());
        }
    }
}

#[test]
fn recovery_referenced_generation_is_not_standalone_cleanup_and_confirmation_rechecks_new_references()
 {
    let f = Fixture::new();
    f.install();
    let id = protect(&f);
    let old = master(&f, &id);
    let mut plan = f.plan(false);
    let reference = durable::prepare_import(&mut plan).unwrap();
    let backup = transaction::execute_retained_fixture(&f.paths, &plan, |stage| {
        stage_media(stage)?;
        durable::publish(
            &f.paths,
            &id,
            &reference,
            &[stage.join("new-video.mov"), stage.join("new-thumbnail.png")],
        )
    })
    .unwrap();
    let report = cleanup::preview_backups(&f.paths).unwrap();
    assert!(
        !report
            .items
            .iter()
            .any(|item| item.kind == "durable_generation")
    );
    assert!(old.exists());
    assert!(f.paths.state.join("backups").join(backup).exists());

    let g = Fixture::new();
    g.install();
    let id = protect(&g);
    let mut plan = g.plan(false);
    let reference = durable::prepare_import(&mut plan).unwrap();
    durable::publish(&g.paths, &id, &reference, &g.paths.resources(&id)).unwrap();
    let preview = cleanup::preview_backups(&g.paths).unwrap();
    fs::write(&g.paths.manifest, &plan.after).unwrap();
    let before = snapshot(g._root.path());
    assert!(cleanup::apply(&g.paths, &preview.plan_token).is_err());
    assert_eq!(snapshot(g._root.path()), before);
}

#[test]
fn complete_uninstall_counts_unreferenced_generations_once() {
    use super::super::uninstall;
    let f = Fixture::new();
    f.install();
    let id = protect(&f);
    let mut plan = f.plan(false);
    let reference = durable::prepare_import(&mut plan).unwrap();
    durable::publish(&f.paths, &id, &reference, &f.paths.resources(&id)).unwrap();
    let report = uninstall::preview(&f.paths).unwrap();
    assert!(report.blockers.is_empty(), "{:?}", report.blockers);
    assert_eq!(
        report.managed_bytes,
        (mov_fixture().len() + png_fixture().len()) as u64 * 3
    );
    assert_eq!(report.reclaimable_bytes, report.managed_bytes);
    assert_eq!(report.backup_bytes, 0);
    let result = uninstall::execute(&f.paths, &report.plan_token).unwrap();
    assert!(!result.cleanup_pending, "{:?}", result.blockers);
}

#[test]
fn maintenance_never_adopts_catalog_drift_after_hashing() {
    let f = Fixture::new();
    f.install();
    let report = durable::preview(&f.paths, &[]).unwrap();
    let mut later: Value = serde_json::from_slice(&fs::read(&f.paths.manifest).unwrap()).unwrap();
    later["future"]["test"] = json!(true);
    let bytes = serde_json::to_vec(&later).unwrap();
    let result = durable::apply_after_inspection_fixture(&f.paths, &report.plan_token, || {
        fs::write(&f.paths.manifest, &bytes).unwrap();
    });
    assert!(result.is_err());
    assert_eq!(fs::read(&f.paths.manifest).unwrap(), bytes);
    assert!(!f.paths.state.join(durable::ROOT).exists());
}

#[test]
fn finalizing_uninstall_resumes_after_each_partial_generation_unlink() {
    use super::super::uninstall;
    for step in 1..=4 {
        let f = Fixture::new();
        f.install();
        let id = protect(&f);
        let dir = master(&f, &id);
        let report = uninstall::preview(&f.paths).unwrap();
        let stopped = catch_unwind(AssertUnwindSafe(|| {
            uninstall::resource_checked_fixture(&f.paths, &report.plan_token, |point| {
                if point == "finalizing" {
                    panic!("simulated interruption");
                }
                Ok(())
            })
        }));
        assert!(stopped.is_err());
        fs::remove_file(dir.join("video.mov")).unwrap();
        if step == 4 {
            fs::write(dir.join("thumbnail.png"), b"external replacement").unwrap();
            assert!(uninstall::preview(&f.paths).is_err());
            assert_eq!(
                fs::read(dir.join("thumbnail.png")).unwrap(),
                b"external replacement"
            );
            continue;
        }
        if step >= 2 {
            fs::remove_file(dir.join("thumbnail.png")).unwrap();
        }
        if step >= 3 {
            let _ = fs::remove_file(dir.join(durable::STAGING_RECORD));
            fs::remove_file(dir.join("record.json")).unwrap();
        }
        let review = uninstall::preview(&f.paths).unwrap();
        assert!(review.blockers.is_empty(), "{:?}", review.blockers);
        let result = uninstall::execute(&f.paths, &review.plan_token).unwrap();
        assert!(!result.cleanup_pending, "{:?}", result.blockers);
        assert!(!dir.exists());
    }
}

#[test]
fn thumbnail_repair_never_copies_live_movies_or_rehashes_unchanged_verified_content() {
    let f = Fixture::new();
    f.install();
    let id = protect(&f);
    let targets = f.paths.resources(&id);
    let before = media_identity(&f.paths, &id);
    fs::remove_file(&targets[1]).unwrap();
    durable::VIDEO_DIGEST_COUNT.set(0);
    let preview = durable::preview(&f.paths, &[]).unwrap();
    assert_eq!(preview.repair_count, 1);
    assert_eq!(preview.items[0].bytes, png_fixture().len() as u64);
    let result = durable::apply(&f.paths, &[], &preview.plan_token).unwrap();
    assert_eq!(result.0, durable::MaintenanceStatus::Completed);
    assert_eq!(durable::VIDEO_DIGEST_COUNT.get(), 4); // master + deployment, independently on review and confirmation
    assert_eq!(before[0], media_identity(&f.paths, &id)[0]);
    assert_eq!(fs::read(&targets[1]).unwrap(), png_fixture());
    fs::remove_file(&targets[1]).unwrap();
    let mut inspected = false;
    transaction::resource_checked_fixture(
        &f.paths,
        &repair_plan(&f, &id),
        true,
        |stage| repair_stage(&f, &id, stage),
        |point| {
            if point == "applying" {
                let backup = transaction::backend_state(&f.paths).1.unwrap();
                let root = f.paths.state.join("backups").join(backup);
                for name in ["old-video.mov", "new-video.mov", "publish-video.mov"] {
                    assert!(!root.join(name).exists());
                }
                inspected = true;
            }
            Ok(())
        },
    )
    .unwrap();
    assert!(inspected);
}
