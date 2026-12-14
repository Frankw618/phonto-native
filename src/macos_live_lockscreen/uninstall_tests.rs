use super::super::tests::shift_recorded_devices;
use super::*;
use serde_json::json;
use std::panic::{AssertUnwindSafe, catch_unwind};

const FIRST: &str = "11111111-1111-4111-8111-111111111111";
const SECOND: &str = "22222222-2222-4222-8222-222222222222";

struct Fixture {
    _root: tempfile::TempDir,
    paths: Paths,
}
impl Fixture {
    fn new() -> Self {
        let root = tempfile::tempdir().unwrap();
        let paths = Paths::new(root.path().canonicalize().unwrap());
        fs::create_dir_all(paths.manifest.parent().unwrap()).unwrap();
        fs::create_dir_all(paths.selection.parent().unwrap()).unwrap();
        fs::create_dir_all(&paths.videos).unwrap();
        fs::create_dir_all(&paths.thumbnails).unwrap();
        fs::write(&paths.manifest, serde_json::to_vec(&json!({
            "version":2,"future":{"keep":[true,null]},
            "assets":[{"id":"apple","categories":["apple-category"],"unknown":{"keep":true}},{"id":"wallper","categories":["wallper-category"],"keep":"third party"}],
            "categories":[{"id":"apple-category","unknown":[1,2]},{"id":"wallper-category","unknown":false}]
        })).unwrap()).unwrap();
        fs::write(
            &paths.system_manifest,
            br#"{"version":2,"assets":[],"categories":[]}"#,
        )
        .unwrap();
        fs::write(paths.catalog_preferences.as_ref().unwrap(), b"{}").unwrap();
        fs::write(&paths.selection, selected_bytes("apple", "Desktop")).unwrap();
        Self { _root: root, paths }
    }
    fn add(&self, id: &str) {
        let plan = install::make_catalog_plan(&self.paths, id, Some("Synthetic wallpaper"), false)
            .unwrap();
        fs::write(&self.paths.manifest, plan.after).unwrap();
        for (index, path) in self.paths.resources(id).iter().enumerate() {
            fs::write(path, format!("synthetic {id} {index}")).unwrap();
        }
    }
    fn catalog(&self) -> Value {
        serde_json::from_slice(&fs::read(&self.paths.manifest).unwrap()).unwrap()
    }
    fn set_catalog(&self, catalog: Value) {
        fs::write(&self.paths.manifest, serde_json::to_vec(&catalog).unwrap()).unwrap();
    }
    fn shared(&self) -> BTreeMap<PathBuf, Vec<u8>> {
        let mut result = BTreeMap::new();
        for directory in [&self.paths.videos, &self.paths.thumbnails] {
            for entry in fs::read_dir(directory).unwrap() {
                let path = entry.unwrap().path();
                result.insert(path.clone(), fs::read(path).unwrap());
            }
        }
        for path in [&self.paths.manifest, &self.paths.selection] {
            result.insert(path.clone(), fs::read(path).unwrap());
        }
        result
    }
    fn plan(&self) -> MaintenanceReport {
        current_plan(&self.paths, Some(u64::MAX)).unwrap().report
    }
    fn execute(&self) -> MaintenanceReport {
        let report = self.plan();
        execute_checked(&self.paths, &report.plan_token, Some(u64::MAX), |_| Ok(())).unwrap()
    }
    fn retained_history(&self, id: &str) {
        let plan = install::make_catalog_plan(&self.paths, id, Some("Historical synthetic"), false)
            .unwrap();
        transaction::execute_retained_fixture(&self.paths, &plan, |dir| {
            fs::write(dir.join("new-video.mov"), b"historical video")?;
            fs::write(dir.join("new-thumbnail.png"), b"historical thumbnail")?;
            Ok(())
        })
        .unwrap();
    }
}

fn selected_bytes(id: &str, slot: &str) -> Vec<u8> {
    fn dictionary(values: Vec<(&str, plist::Value)>) -> plist::Value {
        plist::Value::Dictionary(values.into_iter().map(|(k, v)| (k.to_owned(), v)).collect())
    }
    let mut config = Vec::new();
    dictionary(vec![("assetID", plist::Value::String(id.to_owned()))])
        .to_writer_binary(&mut config)
        .unwrap();
    let choice = dictionary(vec![
        (
            "Provider",
            plist::Value::String("com.apple.wallpaper.choice.aerials".into()),
        ),
        ("Configuration", plist::Value::Data(config)),
    ]);
    let record = dictionary(vec![(
        "Content",
        dictionary(vec![("Choices", plist::Value::Array(vec![choice]))]),
    )]);
    let root = dictionary(vec![
        ("SystemDefault", dictionary(vec![(slot, record.clone())])),
        (
            "Spaces",
            dictionary(vec![(
                "space",
                dictionary(vec![(
                    "Displays",
                    dictionary(vec![("display", dictionary(vec![(slot, record)]))]),
                )]),
            )]),
        ),
    ]);
    let mut bytes = Vec::new();
    root.to_writer_binary(&mut bytes).unwrap();
    bytes
}

#[test]
fn bulk_removes_all_owned_media_preserves_foreign_catalog_and_selection() {
    let fixture = Fixture::new();
    let foreign = fixture.catalog();
    fixture.add(FIRST);
    fixture.add(SECOND);
    let selection = fs::read(&fixture.paths.selection).unwrap();
    let unrelated = fixture
        .paths
        .videos
        .join("33333333-3333-4333-8333-333333333333.mov");
    fs::write(&unrelated, b"unowned UUID filename").unwrap();
    let report = fixture.execute();
    assert!(!report.cleanup_pending, "{:?}", report.blockers);
    assert_eq!(fixture.catalog(), foreign);
    assert_eq!(fs::read(&fixture.paths.selection).unwrap(), selection);
    assert_eq!(fs::read(unrelated).unwrap(), b"unowned UUID filename");
    for id in [FIRST, SECOND] {
        for path in fixture.paths.resources(id) {
            assert!(!path.exists());
        }
    }
    assert!(require_ready(&fixture.paths).is_err());
    let preview = finalize_state(&fixture.paths, true, None).unwrap();
    assert!(preview.blockers.is_empty(), "{:?}", preview.blockers);
    finalize_state(&fixture.paths, false, Some(&preview.plan_token)).unwrap();
    assert!(!fixture.paths.state.exists());
}

fn automation_files(fixture: &Fixture, enabled: bool, registered: bool) -> PathBuf {
    let root = fixture.paths.state.join("automation");
    fs::create_dir_all(&root).unwrap();
    fs::write(
        root.join("rules.json"),
        serde_json::to_vec(&json!({"version":1,"globalEnabled":enabled,"rules":[]})).unwrap(),
    )
    .unwrap();
    fs::write(
        root.join("runtime.json"),
        serde_json::to_vec(&json!({"version":1,"revision":1})).unwrap(),
    )
    .unwrap();
    fs::write(
        root.join("service-state.json"),
        serde_json::to_vec(&json!({"version":1,"registered":registered})).unwrap(),
    )
    .unwrap();
    for name in ["rules.lock", "runtime.lock", "agent.lock"] {
        fs::write(root.join(name), b"").unwrap();
    }
    root
}

#[test]
fn automation_enabled_registered_locked_or_unknown_state_blocks_uninstall() {
    for mode in [
        "enabled",
        "v2-enabled",
        "v3-enabled",
        "registered",
        "locked",
        "unknown",
        "session",
    ] {
        let f = Fixture::new();
        f.add(FIRST);
        let root = automation_files(&f, mode == "enabled", mode == "registered");
        if mode == "v2-enabled" || mode == "v3-enabled" {
            fs::write(
                root.join("rules.json"),
                serde_json::to_vec(&json!({
                    "version": if mode == "v2-enabled" { 2 } else { 3 },
                    "globalEnabled": true, "presets": []
                }))
                .unwrap(),
            )
            .unwrap();
        }
        let lock = fs::OpenOptions::new()
            .read(true)
            .write(true)
            .open(root.join("agent.lock"))
            .unwrap();
        if mode == "locked" {
            lock.try_lock().unwrap();
        }
        if mode == "unknown" {
            fs::write(root.join("personal.json"), b"keep").unwrap();
        }
        if mode == "session" {
            fs::write(
                root.join("agent-session.json"),
                br#"{"version":1,"instanceID":"session"}"#,
            )
            .unwrap();
        }
        let before = f.shared();
        let report = f.plan();
        assert!(!report.blockers.is_empty(), "{mode}");
        assert!(execute_checked(&f.paths, &report.plan_token, Some(u64::MAX), |_| Ok(())).is_err());
        assert_eq!(before, f.shared());
    }
}

#[test]
fn automation_uninstall_removes_only_stopped_pinned_state() {
    let f = Fixture::new();
    f.add(FIRST);
    let root = automation_files(&f, false, false);
    fs::write(
        root.join("agent-session.json"),
        br#"{"version":1,"instanceID":"session","pid":123}"#,
    )
    .unwrap();
    fs::write(
        root.join("control-stop.json"),
        br#"{"version":1,"requestID":"stop"}"#,
    )
    .unwrap();
    fs::write(
        root.join(".rules.json.11111111-1111-4111-8111-111111111111.tmp"),
        br#"{"version":1,"globalEnabled":true}"#,
    )
    .unwrap();
    assert!(f.plan().blockers.is_empty());
    f.execute();
    let report = finalize_state(&f.paths, true, None).unwrap();
    assert!(report.blockers.is_empty(), "{:?}", report.blockers);
    finalize_state(&f.paths, false, Some(&report.plan_token)).unwrap();
    assert!(!f.paths.state.exists());
}

#[test]
fn automation_uninstall_accepts_stopped_v2_preset_rules_and_exact_temporary_records() {
    let f = Fixture::new();
    f.add(FIRST);
    let root = automation_files(&f, false, false);
    let rules = json!({"version":2,"globalEnabled":false,"activePresetID":FIRST,
        "presets":[{"id":FIRST,"name":"Day","rules":[]},{"id":SECOND,"name":"Night","rules":[]}]});
    fs::write(root.join("rules.json"), serde_json::to_vec(&rules).unwrap()).unwrap();
    fs::write(
        root.join(".rules.json.11111111-1111-4111-8111-111111111111.tmp"),
        serde_json::to_vec(&rules).unwrap(),
    )
    .unwrap();
    assert!(f.plan().blockers.is_empty());
    f.execute();
    let report = finalize_state(&f.paths, true, None).unwrap();
    assert!(report.blockers.is_empty(), "{:?}", report.blockers);
    finalize_state(&f.paths, false, Some(&report.plan_token)).unwrap();
    assert!(!f.paths.state.exists());
}

#[test]
fn automation_uninstall_accepts_stopped_location_and_completed_manual_state() {
    let f = Fixture::new();
    f.add(FIRST);
    let root = automation_files(&f, false, false);
    let rules = json!({"version":3,"globalEnabled":false,"autoUpdateLocation":true,
        "activePresetID":FIRST,"presets":[{"id":FIRST,"name":"Day","rules":[]}]});
    let runtime = json!({"version":2,"revision":1,"locationState":{"status":"ready"},
        "handledManualRequestID":SECOND});
    for (name, value) in [
        ("rules.json", &rules),
        (
            ".rules.json.11111111-1111-4111-8111-111111111111.tmp",
            &rules,
        ),
        ("runtime.json", &runtime),
        (
            ".runtime.json.11111111-1111-4111-8111-111111111111.tmp",
            &runtime,
        ),
    ] {
        fs::write(root.join(name), serde_json::to_vec(value).unwrap()).unwrap();
    }
    for name in [
        "manual-request.json",
        "manual-ready.json",
        "manual-completed.json",
    ] {
        fs::write(
            root.join(name),
            serde_json::to_vec(&json!({"version":1,"requestID":SECOND})).unwrap(),
        )
        .unwrap();
    }
    fs::write(root.join("manual.lock"), b"").unwrap();
    assert!(f.plan().blockers.is_empty());
    f.execute();
    let report = finalize_state(&f.paths, true, None).unwrap();
    assert!(report.blockers.is_empty(), "{:?}", report.blockers);
    finalize_state(&f.paths, false, Some(&report.plan_token)).unwrap();
    assert!(!f.paths.state.exists());
}

#[test]
fn automation_uninstall_accepts_stopped_alignment_state_and_exact_temporary_records() {
    let f = Fixture::new();
    f.add(FIRST);
    let root = automation_files(&f, false, false);
    let rules = json!({"version":4,"globalEnabled":false,"autoUpdateLocation":false,
        "activePresetID":FIRST,"presets":[{"id":FIRST,"name":"Day","rules":[]}],
        "alignmentRequest":{"id":SECOND,"presetID":FIRST,"requestedAt":0}});
    let runtime = json!({"version":3,"revision":1,
        "alignment":{"requestID":SECOND,"presetID":FIRST,"phase":"unchanged","updatedAt":0}});
    for (name, value) in [
        ("rules.json", &rules),
        (
            ".rules.json.11111111-1111-4111-8111-111111111111.tmp",
            &rules,
        ),
        ("runtime.json", &runtime),
        (
            ".runtime.json.11111111-1111-4111-8111-111111111111.tmp",
            &runtime,
        ),
    ] {
        fs::write(root.join(name), serde_json::to_vec(value).unwrap()).unwrap();
    }
    assert!(f.plan().blockers.is_empty());
    f.execute();
    let report = finalize_state(&f.paths, true, None).unwrap();
    assert!(report.blockers.is_empty(), "{:?}", report.blockers);
    finalize_state(&f.paths, false, Some(&report.plan_token)).unwrap();
    assert!(!f.paths.state.exists());
}

#[test]
fn automation_uninstall_accepts_rule_sets_and_known_manual_purposes_without_rules() {
    let rules: Value = serde_json::from_str(include_str!(
        "../../tests/fixtures/protocol/automation/rules-v5.json"
    ))
    .unwrap();
    let request: Value = serde_json::from_str(include_str!(
        "../../tests/fixtures/protocol/automation/manual-request-v2.json"
    ))
    .unwrap();
    for include_rules in [false, true] {
        for purpose in ["locationAuthorization", "libraryMutation"] {
            let f = Fixture::new();
            f.add(FIRST);
            let root = automation_files(&f, false, false);
            if include_rules {
                for name in [
                    "rules.json",
                    ".rules.json.11111111-1111-4111-8111-111111111111.tmp",
                ] {
                    fs::write(root.join(name), serde_json::to_vec(&rules).unwrap()).unwrap();
                }
            } else {
                fs::remove_file(root.join("rules.json")).unwrap();
            }
            let mut manual = request.clone();
            manual["purpose"] = json!(purpose);
            fs::write(
                root.join("manual-request.json"),
                serde_json::to_vec(&manual).unwrap(),
            )
            .unwrap();
            fs::write(root.join("manual.lock"), b"").unwrap();
            let preview = f.plan();
            assert!(
                preview.blockers.is_empty(),
                "{include_rules} {purpose}: {:?}",
                preview.blockers
            );
            f.execute();
            let report = finalize_state(&f.paths, true, None).unwrap();
            assert!(report.blockers.is_empty(), "{:?}", report.blockers);
            finalize_state(&f.paths, false, Some(&report.plan_token)).unwrap();
            assert!(!f.paths.state.exists());
        }
    }
}

#[test]
fn automation_uninstall_accepts_stopped_solar_altitude_rules_and_temporary_records() {
    let rules: Value = serde_json::from_str(include_str!(
        "../../tests/fixtures/protocol/automation/rules-v6-solar-altitude.json"
    ))
    .unwrap();
    let f = Fixture::new();
    f.add(FIRST);
    let root = automation_files(&f, false, false);
    for name in [
        "rules.json",
        ".rules.json.11111111-1111-4111-8111-111111111111.tmp",
    ] {
        fs::write(root.join(name), serde_json::to_vec(&rules).unwrap()).unwrap();
    }
    assert!(f.plan().blockers.is_empty());
    f.execute();
    let report = finalize_state(&f.paths, true, None).unwrap();
    assert!(report.blockers.is_empty(), "{:?}", report.blockers);
    finalize_state(&f.paths, false, Some(&report.plan_token)).unwrap();
    assert!(!f.paths.state.exists());
}

#[test]
fn automation_uninstall_rejects_unknown_manual_purpose_or_control_temporary_name() {
    let request: Value = serde_json::from_str(include_str!(
        "../../tests/fixtures/protocol/automation/manual-request-v2.json"
    ))
    .unwrap();
    let mut missing = request.clone();
    missing.as_object_mut().unwrap().remove("purpose");
    let mut unknown = request.clone();
    unknown["purpose"] = json!("futurePurpose");
    let mut wrong_type = request.clone();
    wrong_type["purpose"] = json!(123);
    for (name, value) in [
        ("manual-request.json", missing),
        ("manual-request.json", unknown),
        ("manual-request.json", wrong_type),
        (
            ".manual-request.json.11111111-1111-4111-8111-111111111111.tmp",
            request,
        ),
    ] {
        let f = Fixture::new();
        f.add(FIRST);
        let root = automation_files(&f, false, false);
        let bytes = serde_json::to_vec(&value).unwrap();
        fs::write(root.join(name), &bytes).unwrap();
        let before = f.shared();
        let preview = f.plan();
        assert!(!preview.blockers.is_empty(), "{name}: {value}");
        assert!(
            execute_checked(&f.paths, &preview.plan_token, Some(u64::MAX), |_| Ok(())).is_err()
        );
        assert_eq!(before, f.shared());
        assert_eq!(fs::read(root.join(name)).unwrap(), bytes);
    }
}

#[test]
fn automation_uninstall_refuses_an_active_manual_selection_lease() {
    let f = Fixture::new();
    f.add(FIRST);
    let root = automation_files(&f, false, false);
    fs::write(root.join("manual.lock"), b"").unwrap();
    let lock = fs::OpenOptions::new()
        .read(true)
        .write(true)
        .open(root.join("manual.lock"))
        .unwrap();
    // A preview made before Apply Now starts cannot authorize deleting a live lease.
    let report = f.plan();
    assert!(report.blockers.is_empty());
    lock.try_lock().unwrap();
    let before = f.shared();
    assert!(!f.plan().blockers.is_empty());
    assert!(execute_checked(&f.paths, &report.plan_token, Some(u64::MAX), |_| Ok(())).is_err());
    assert_eq!(before, f.shared());
    assert!(root.join("manual.lock").exists());
}

#[test]
fn automation_uninstall_rechecks_manual_lease_before_final_state_removal() {
    let f = Fixture::new();
    f.add(FIRST);
    let root = automation_files(&f, false, false);
    fs::write(root.join("manual.lock"), b"").unwrap();
    f.execute();
    let preview = finalize_state(&f.paths, true, None).unwrap();
    assert!(preview.blockers.is_empty());
    let lock = fs::OpenOptions::new()
        .read(true)
        .write(true)
        .open(root.join("manual.lock"))
        .unwrap();
    lock.try_lock().unwrap();
    assert!(
        !finalize_state(&f.paths, true, None)
            .unwrap()
            .blockers
            .is_empty()
    );
    assert!(finalize_state(&f.paths, false, Some(&preview.plan_token)).is_err());
    assert!(root.join("manual.lock").exists());
    assert!(root.join("rules.json").exists());
}

#[test]
fn automation_uninstall_accepts_recorded_device_changes_after_reboot() {
    let f = Fixture::new();
    f.add(FIRST);
    let root = automation_files(&f, false, false);
    fs::write(root.join("manual.lock"), b"").unwrap();
    f.execute();
    let (dir, _) = read_transaction(&f.paths).unwrap().unwrap();
    let journal_path = dir.join("journal.json");
    let mut journal: Value = serde_json::from_slice(&fs::read(&journal_path).unwrap()).unwrap();
    for stamp in journal["automation"]["files"]
        .as_object_mut()
        .unwrap()
        .values_mut()
    {
        stamp[0] = json!(stamp[0].as_u64().unwrap() + 1);
    }
    fs::write(&journal_path, serde_json::to_vec(&journal).unwrap()).unwrap();
    let preview = finalize_state(&f.paths, true, None).unwrap();
    assert!(preview.blockers.is_empty(), "{:?}", preview.blockers);
    finalize_state(&f.paths, false, Some(&preview.plan_token)).unwrap();
    assert!(!f.paths.state.exists());
}

#[test]
fn automation_uninstall_holds_rules_admission_until_maintenance_publication() {
    for existing in [false, true] {
        let f = Fixture::new();
        f.add(FIRST);
        if existing {
            automation_files(&f, false, false);
        }
        let report = f.plan();
        let root = f.paths.state.join("automation");
        if !existing {
            assert!(!root.exists(), "preview must not create automation state");
        }
        let mut admitted = false;
        let mut published = false;
        let result = execute_checked(&f.paths, &report.plan_token, Some(u64::MAX), |point| {
            if point == "staging" || point == "marker_published" {
                let lock = fs::OpenOptions::new()
                    .read(true)
                    .write(true)
                    .open(root.join("rules.lock"))?;
                if point == "staging" {
                    assert!(
                        lock.try_lock().is_err(),
                        "another manager could write rules before maintenance was published"
                    );
                    assert!(!marker_path(&f.paths).exists());
                    admitted = true;
                } else {
                    lock.try_lock()?;
                    assert!(marker_path(&f.paths).exists());
                    published = true;
                }
            }
            Ok(())
        })
        .unwrap();
        assert!(admitted && published);
        assert!(!result.cleanup_pending, "{:?}", result.blockers);
        let report = finalize_state(&f.paths, true, None).unwrap();
        finalize_state(&f.paths, false, Some(&report.plan_token)).unwrap();
        assert!(!f.paths.state.exists());
    }
}

#[test]
fn automation_admission_nodes_are_retryable_after_prepublication_failure() {
    let f = Fixture::new();
    f.add(FIRST);
    let before = f.shared();
    let plan = f.plan();
    assert!(
        execute_checked(&f.paths, &plan.plan_token, Some(u64::MAX), |point| {
            if point == "staging" {
                anyhow::bail!("simulated preparation failure");
            }
            Ok(())
        })
        .is_err()
    );
    assert_eq!(f.shared(), before);
    assert!(!marker_path(&f.paths).exists());
    let lock = fs::OpenOptions::new()
        .read(true)
        .write(true)
        .open(f.paths.state.join("automation/rules.lock"))
        .unwrap();
    lock.try_lock().unwrap();
    drop(lock);
    let report = f.execute();
    assert!(!report.cleanup_pending, "{:?}", report.blockers);
    let report = finalize_state(&f.paths, true, None).unwrap();
    finalize_state(&f.paths, false, Some(&report.plan_token)).unwrap();
    assert!(!f.paths.state.exists());
}

#[test]
fn automation_uninstall_accepts_current_resource_recovery_runtime_and_temporary_records() {
    for paused in [false, true] {
        let f = Fixture::new();
        f.add(FIRST);
        let root = automation_files(&f, false, false);
        let mut runtime: Value = serde_json::from_str(include_str!(
            "../../tests/fixtures/protocol/automation/runtime-v4-resource-paused.json"
        ))
        .unwrap();
        if !paused {
            runtime.as_object_mut().unwrap().remove("resourceRecovery");
        }
        for name in [
            "runtime.json",
            ".runtime.json.11111111-1111-4111-8111-111111111111.tmp",
        ] {
            fs::write(root.join(name), serde_json::to_vec(&runtime).unwrap()).unwrap();
        }
        let report = f.plan();
        assert!(report.blockers.is_empty(), "{:?}", report.blockers);
        let result = f.execute();
        assert!(!result.cleanup_pending, "{:?}", result.blockers);
        let report = finalize_state(&f.paths, true, None).unwrap();
        assert!(report.blockers.is_empty(), "{:?}", report.blockers);
        finalize_state(&f.paths, false, Some(&report.plan_token)).unwrap();
        assert!(!f.paths.state.exists());
    }
}

#[test]
fn automation_versions_match_shared_model_and_installer_matrix() {
    let matrix: Value = serde_json::from_str(include_str!(
        "../../tests/fixtures/protocol/automation/compatibility-matrix.json"
    ))
    .unwrap();
    assert_eq!(matrix["format_version"], 1);
    for record in matrix["records"].as_array().unwrap() {
        let accepted = record["accepted_versions"].as_array().unwrap();
        let rejected = record["rejected_versions"].as_array().unwrap();
        for version in accepted.iter().chain(rejected) {
            for name in record["filenames"].as_array().unwrap() {
                let name = name.as_str().unwrap();
                let fixture = Fixture::new();
                let root = fixture.paths.state.join("automation");
                fs::create_dir_all(&root).unwrap();
                fs::write(
                    root.join("service-state.json"),
                    br#"{"version":1,"registered":false}"#,
                )
                .unwrap();
                let mut value = record["template"].clone();
                value["version"] = version.clone();
                let original = serde_json::to_vec(&value).unwrap();
                fs::write(root.join(name), &original).unwrap();
                let result = automation_snapshot(&fixture.paths);
                assert_eq!(
                    result.is_ok(),
                    accepted.contains(version),
                    "{name} v{version}: {:?}",
                    result.err()
                );
                assert_eq!(fs::read(root.join(name)).unwrap(), original);
                assert_eq!(fs::read_dir(&root).unwrap().count(), 2);
            }
        }
    }
}

#[test]
fn automation_uninstall_keeps_other_record_versions_strict() {
    for (name, version) in [
        ("agent-session.json", 2),
        ("service-state.json", 2),
        ("control-stop.json", 2),
        ("manual-ready.json", 2),
        ("manual-completed.json", 2),
        (".rules.json.unknown.tmp", 2),
        (".runtime.json.unknown.tmp", 2),
        (
            ".manual-request.json.11111111-1111-4111-8111-111111111111.tmp",
            1,
        ),
    ] {
        let f = Fixture::new();
        f.add(FIRST);
        let root = automation_files(&f, false, false);
        fs::write(
            root.join(name),
            serde_json::to_vec(
                &json!({"version":version,"globalEnabled":false,"registered":false}),
            )
            .unwrap(),
        )
        .unwrap();
        let before = f.shared();
        let report = f.plan();
        assert!(!report.blockers.is_empty(), "{name} v{version}");
        assert!(execute_checked(&f.paths, &report.plan_token, Some(u64::MAX), |_| Ok(())).is_err());
        assert_eq!(before, f.shared());
        assert!(root.join(name).exists());
    }
}

#[test]
fn automation_uninstall_limits_large_preset_records_without_widening_runtime_limits() {
    for (name, length, accepted) in [
        ("rules.json", 1024 * 1024 + 1, true),
        (
            ".rules.json.11111111-1111-4111-8111-111111111111.tmp",
            1024 * 1024 + 1,
            true,
        ),
        ("rules.json", 4 * 1024 * 1024, false),
        ("runtime.json", 1024 * 1024 + 1, false),
        (
            ".runtime.json.11111111-1111-4111-8111-111111111111.tmp",
            1024 * 1024 + 1,
            false,
        ),
        ("manual-request.json", 1024 * 1024 + 1, false),
    ] {
        let f = Fixture::new();
        f.add(FIRST);
        let root = automation_files(&f, false, false);
        let version = if automation_rules_record(name) {
            3
        } else if automation_runtime_record(name) {
            2
        } else {
            1
        };
        fs::write(
            root.join(name),
            serde_json::to_vec(&json!({"version":version,"globalEnabled":false,"presets":[],"padding":"x".repeat(length)})).unwrap(),
        )
        .unwrap();
        assert_eq!(f.plan().blockers.is_empty(), accepted, "{name}, {length}");
    }
}

#[test]
fn automation_replacement_after_uninstall_commit_is_preserved() {
    let f = Fixture::new();
    f.add(FIRST);
    let root = automation_files(&f, false, false);
    f.execute();
    fs::write(
        root.join("rules.json"),
        br#"{"version":1,"globalEnabled":false,"rules":["new user work"]}"#,
    )
    .unwrap();
    let report = finalize_state(&f.paths, true, None).unwrap();
    assert!(!report.blockers.is_empty());
    assert!(finalize_state(&f.paths, false, Some(&report.plan_token)).is_err());
    assert!(
        fs::read_to_string(root.join("rules.json"))
            .unwrap()
            .contains("new user work")
    );
}

#[test]
fn preview_is_read_only_and_capacity_failure_never_changes_shared_data() {
    let fixture = Fixture::new();
    fixture.add(FIRST);
    let before = fixture.shared();
    let report = fixture.plan();
    assert!(!fixture.paths.state.exists());
    assert_eq!(before, fixture.shared());
    assert!(execute_checked(&fixture.paths, &report.plan_token, Some(0), |_| Ok(())).is_err());
    assert_eq!(before, fixture.shared());
    assert!(!maintenance_state(&fixture.paths).unwrap());
}

#[test]
fn desktop_idle_and_nested_display_selections_block_the_entire_uninstall() {
    for slot in ["Desktop", "Idle"] {
        let fixture = Fixture::new();
        fixture.add(FIRST);
        fixture.add(SECOND);
        fs::write(&fixture.paths.selection, selected_bytes(SECOND, slot)).unwrap();
        let before = fixture.shared();
        let report = fixture.plan();
        assert!(!report.blockers.is_empty());
        assert!(
            execute_checked(&fixture.paths, &report.plan_token, Some(u64::MAX), |_| Ok(
                ()
            ))
            .is_err()
        );
        assert_eq!(before, fixture.shared());
    }
}

#[test]
fn unknown_selection_symlinks_and_foreign_subcategories_refuse_without_writes() {
    let fixture = Fixture::new();
    fixture.add(FIRST);
    fs::write(&fixture.paths.selection, b"unrecognized format").unwrap();
    assert!(preview(&fixture.paths).is_err());
    fs::write(&fixture.paths.selection, selected_bytes("apple", "Desktop")).unwrap();
    let target = fixture.paths.resources(FIRST)[0].clone();
    fs::remove_file(&target).unwrap();
    std::os::unix::fs::symlink(&fixture.paths.selection, &target).unwrap();
    assert!(preview(&fixture.paths).is_err());
    fs::remove_file(target).unwrap();
    let mut catalog = fixture.catalog();
    catalog["categories"]
        .as_array_mut()
        .unwrap()
        .last_mut()
        .unwrap()["subcategories"]
        .as_array_mut()
        .unwrap()
        .push(json!({"id":"third-party-child","localizedNameKey":"External"}));
    fixture.set_catalog(catalog);
    assert!(preview(&fixture.paths).is_err());
    assert!(install::make_catalog_plan(&fixture.paths, FIRST, None, true).is_err());
}

#[test]
fn foreign_resource_references_include_equivalent_encoded_urls() {
    for variant in 0..3 {
        let fixture = Fixture::new();
        fixture.add(FIRST);
        let canonical = install::file_url(&fixture.paths.resources(FIRST)[0]);
        let reference = match variant {
            0 => canonical,
            1 => canonical
                .replace("file:///", "file://localhost/")
                .replace("11111111", "%31%31%31%31%31%31%31%31"),
            _ => canonical.replace("/videos/", "/videos/../videos/"),
        };
        let mut catalog = fixture.catalog();
        catalog["assets"][0]["foreignVideo"] = json!(reference);
        fixture.set_catalog(catalog);
        let before = fixture.shared();
        assert!(preview(&fixture.paths).is_err());
        assert!(install::make_catalog_plan(&fixture.paths, FIRST, None, true).is_err());
        assert_eq!(before, fixture.shared());
    }
}

#[test]
fn a_changed_preview_token_cannot_delete_newly_changed_media() {
    let fixture = Fixture::new();
    fixture.add(FIRST);
    let report = fixture.plan();
    fs::write(
        &fixture.paths.resources(FIRST)[0],
        b"changed after confirmation",
    )
    .unwrap();
    let before = fixture.shared();
    assert!(
        execute_checked(&fixture.paths, &report.plan_token, Some(u64::MAX), |_| Ok(
            ()
        ))
        .is_err()
    );
    assert_eq!(before, fixture.shared());
}

#[test]
fn every_precommit_crash_can_explicitly_restore_without_touching_selection() {
    for stop in ["prepared", "resource", "manifest"] {
        let fixture = Fixture::new();
        fixture.add(FIRST);
        fixture.add(SECOND);
        let before = fixture.shared();
        let report = fixture.plan();
        let crashed = catch_unwind(AssertUnwindSafe(|| {
            let _ = execute_checked(
                &fixture.paths,
                &report.plan_token,
                Some(u64::MAX),
                |point| {
                    if point == stop {
                        panic!("simulated process loss");
                    }
                    Ok(())
                },
            );
        }));
        assert!(crashed.is_err());
        assert!(require_ready(&fixture.paths).is_err());
        let report = recover(&fixture.paths, true, None).unwrap();
        recover(&fixture.paths, false, Some(&report.plan_token)).unwrap();
        assert_eq!(before, fixture.shared(), "checkpoint {stop}");
        assert!(!maintenance_state(&fixture.paths).unwrap());
    }
}

#[test]
fn postcommit_cleanup_failure_is_partial_and_resume_does_not_restore_media() {
    for stop in ["finalizing", "purge"] {
        let fixture = Fixture::new();
        fixture.add(FIRST);
        let planned = fixture.plan();
        let report = execute_checked(
            &fixture.paths,
            &planned.plan_token,
            Some(u64::MAX),
            |point| {
                if point == stop {
                    anyhow::bail!("injected cleanup failure");
                }
                Ok(())
            },
        )
        .unwrap();
        assert!(report.cleanup_pending);
        assert!(!fixture.paths.resources(FIRST)[0].exists());
        assert!(recover(&fixture.paths, true, None).is_err());
        let report = execute(&fixture.paths, &preview(&fixture.paths).unwrap().plan_token).unwrap();
        assert!(!report.cleanup_pending, "{:?}", report.blockers);
    }
}

#[test]
fn concurrent_foreign_catalog_changes_are_never_overwritten_by_rollback() {
    let fixture = Fixture::new();
    fixture.add(FIRST);
    let planned = fixture.plan();
    let mut injected = false;
    let result = execute_checked(
        &fixture.paths,
        &planned.plan_token,
        Some(u64::MAX),
        |point| {
            if point == "resource" && !injected {
                injected = true;
                let mut catalog = fixture.catalog();
                catalog["foreignLater"] = json!("preserve");
                fixture.set_catalog(catalog);
            }
            Ok(())
        },
    );
    assert!(result.is_err());
    assert_eq!(fixture.catalog()["foreignLater"], "preserve");
    assert!(recover(&fixture.paths, true, None).is_err());
}

#[test]
fn finalization_is_retryable_after_its_journal_is_partly_removed() {
    let fixture = Fixture::new();
    fixture.add(FIRST);
    fixture.execute();
    let (dir, journal) = read_transaction(&fixture.paths).unwrap().unwrap();
    let marker = resolved_marker(&fixture.paths, &dir, &journal, true).unwrap();
    transaction::atomic_bytes(
        &marker_path(&fixture.paths),
        &serde_json::to_vec(&marker).unwrap(),
    )
    .unwrap();
    fs::remove_file(dir.join("before.json")).unwrap();
    fs::remove_file(dir.join("journal.json")).unwrap();
    let resumed = execute(&fixture.paths, &preview(&fixture.paths).unwrap().plan_token).unwrap();
    assert!(!resumed.cleanup_pending, "{:?}", resumed.blockers);
    let planned = finalize_state(&fixture.paths, true, None).unwrap();
    finalize_state(&fixture.paths, false, Some(&planned.plan_token)).unwrap();
    assert!(!fixture.paths.state.exists());
}

#[test]
fn finalization_never_removes_an_unknown_file_in_phonto_state() {
    let fixture = Fixture::new();
    fixture.add(FIRST);
    fixture.execute();
    let foreign = fixture.paths.state.join("user-document.txt");
    fs::write(&foreign, b"keep").unwrap();
    let report = finalize_state(&fixture.paths, true, None).unwrap();
    assert!(!report.blockers.is_empty());
    assert!(finalize_state(&fixture.paths, false, Some(&report.plan_token)).is_err());
    assert_eq!(fs::read(foreign).unwrap(), b"keep");
}

#[test]
fn historical_snapshots_prove_orphans_but_changed_orphans_block_complete_uninstall() {
    for changed in [false, true] {
        let fixture = Fixture::new();
        let foreign = fixture.catalog();
        fixture.retained_history(FIRST);
        fixture.set_catalog(foreign.clone());
        if changed {
            fs::write(&fixture.paths.resources(FIRST)[0], b"unknown replacement").unwrap();
        }
        let report = fixture.plan();
        if changed {
            assert!(!report.blockers.is_empty());
            let before = fixture.shared();
            assert!(
                execute_checked(&fixture.paths, &report.plan_token, Some(u64::MAX), |_| Ok(
                    ()
                ))
                .is_err()
            );
            assert_eq!(before, fixture.shared());
        } else {
            assert!(report.items.iter().any(|item| item.kind == "orphan_media"));
            let report =
                execute_checked(&fixture.paths, &report.plan_token, Some(u64::MAX), |_| {
                    Ok(())
                })
                .unwrap();
            assert!(!report.cleanup_pending, "{:?}", report.blockers);
            assert_eq!(fixture.catalog(), foreign);
            for path in fixture.paths.resources(FIRST) {
                assert!(!path.exists());
            }
        }
    }
}

#[test]
fn a_media_replacement_during_staging_is_never_deleted() {
    let fixture = Fixture::new();
    fixture.add(FIRST);
    let report = fixture.plan();
    let before = fixture.catalog();
    let path = fixture.paths.resources(FIRST)[0].clone();
    let result = execute_checked(
        &fixture.paths,
        &report.plan_token,
        Some(u64::MAX),
        |point| {
            if point == "staging" {
                fs::remove_file(&path)?;
                fs::write(&path, b"external replacement after the preview")?;
            }
            Ok(())
        },
    );
    assert!(result.is_err());
    assert_eq!(
        fs::read(path).unwrap(),
        b"external replacement after the preview"
    );
    assert_eq!(fixture.catalog(), before);
    assert!(!maintenance_state(&fixture.paths).unwrap());
}

#[test]
fn the_operation_lock_and_maintenance_marker_block_other_writers() {
    let fixture = Fixture::new();
    fixture.add(FIRST);
    let preview = fixture.plan();
    {
        let _lock = transaction::Lock::acquire(&fixture.paths).unwrap();
        assert!(
            execute_checked(&fixture.paths, &preview.plan_token, Some(u64::MAX), |_| Ok(
                ()
            ))
            .is_err()
        );
    }
    let result = catch_unwind(AssertUnwindSafe(|| {
        let _ = execute_checked(
            &fixture.paths,
            &preview.plan_token,
            Some(u64::MAX),
            |point| {
                if point == "prepared" {
                    panic!("crash");
                }
                Ok(())
            },
        );
    }));
    assert!(result.is_err());
    let plan =
        install::make_catalog_plan(&fixture.paths, SECOND, Some("Other instance"), false).unwrap();
    assert!(
        transaction::execute(&fixture.paths, &plan, |_| panic!("staging must never run")).is_err()
    );
    assert!(!fixture.paths.resources(SECOND)[0].exists());
}

#[test]
fn restored_cleanup_record_survives_interrupted_journal_cleanup() {
    let fixture = Fixture::new();
    fixture.add(FIRST);
    let report = fixture.plan();
    let _ = catch_unwind(AssertUnwindSafe(|| {
        let _ = execute_checked(
            &fixture.paths,
            &report.plan_token,
            Some(u64::MAX),
            |point| {
                if point == "prepared" {
                    panic!("crash");
                }
                Ok(())
            },
        );
    }));
    let before = fixture.shared();
    let (dir, journal) = read_transaction(&fixture.paths).unwrap().unwrap();
    let marker = resolved_marker(&fixture.paths, &dir, &journal, false).unwrap();
    transaction::atomic_bytes(
        &marker_path(&fixture.paths),
        &serde_json::to_vec(&marker).unwrap(),
    )
    .unwrap();
    fs::remove_file(dir.join("before.json")).unwrap();
    fs::remove_file(dir.join("journal.json")).unwrap();
    let preview = recover(&fixture.paths, true, None).unwrap();
    recover(&fixture.paths, false, Some(&preview.plan_token)).unwrap();
    assert_eq!(fixture.shared(), before);
    assert!(!maintenance_state(&fixture.paths).unwrap());
}

#[test]
fn shared_category_membership_and_unknown_root_references_block_both_delete_paths() {
    for case in ["category", "subcategory", "root"] {
        let fixture = Fixture::new();
        fixture.add(FIRST);
        let mut catalog = fixture.catalog();
        let asset = catalog["assets"]
            .as_array_mut()
            .unwrap()
            .last_mut()
            .unwrap();
        match case {
            "category" => asset["categories"]
                .as_array_mut()
                .unwrap()
                .push(json!("wallper-category")),
            "subcategory" => asset["subcategories"]
                .as_array_mut()
                .unwrap()
                .push(json!("foreign-subcategory")),
            _ => {
                catalog["future"]["externalVideo"] =
                    json!([{"resource":install::file_url(&fixture.paths.resources(FIRST)[0])}])
            }
        }
        fixture.set_catalog(catalog);
        let before = fixture.shared();
        assert!(preview(&fixture.paths).is_err(), "case {case}");
        assert!(
            install::make_catalog_plan(&fixture.paths, FIRST, None, true).is_err(),
            "case {case}"
        );
        assert_eq!(fixture.shared(), before);
    }
}

#[test]
fn publication_failure_after_marker_persist_keeps_the_referenced_journal() {
    let fixture = Fixture::new();
    fixture.add(FIRST);
    let before = fixture.shared();
    let report = fixture.plan();
    let result = execute_checked(
        &fixture.paths,
        &report.plan_token,
        Some(u64::MAX),
        |point| {
            if point == "marker_published" {
                anyhow::bail!("injected publication acknowledgement failure");
            }
            Ok(())
        },
    );
    assert!(result.is_err());
    let (dir, _) = read_transaction(&fixture.paths).unwrap().unwrap();
    assert!(dir.join("journal.json").exists());
    let report = recover(&fixture.paths, true, None).unwrap();
    recover(&fixture.paths, false, Some(&report.plan_token)).unwrap();
    assert_eq!(fixture.shared(), before);
}

#[test]
fn postcommit_cleanup_refuses_a_symlink_replacing_the_transaction_directory() {
    let fixture = Fixture::new();
    fixture.add(FIRST);
    let foreign = fixture.paths.home.join("other-application-data");
    fs::create_dir(&foreign).unwrap();
    let names = [
        format!("{FIRST}-video.mov"),
        format!("{FIRST}-thumbnail.png"),
        "journal.json".to_owned(),
    ];
    for name in &names {
        fs::write(foreign.join(name), b"foreign sentinel").unwrap();
    }
    let report = fixture.plan();
    let result = execute_checked(
        &fixture.paths,
        &report.plan_token,
        Some(u64::MAX),
        |point| {
            if point == "finalizing" {
                let (dir, _) = read_transaction(&fixture.paths)?.unwrap();
                fs::rename(&dir, dir.with_extension("saved"))?;
                std::os::unix::fs::symlink(&foreign, &dir)?;
            }
            Ok(())
        },
    );
    assert!(result.is_err());
    for name in names {
        assert_eq!(fs::read(foreign.join(name)).unwrap(), b"foreign sentinel");
    }
}

#[test]
fn postcommit_cleanup_refuses_replaced_directories_and_same_named_backup_files() {
    for replace_directory in [false, true] {
        let fixture = Fixture::new();
        fixture.add(FIRST);
        let report = fixture.plan();
        let mut replaced_path = None;
        let result = execute_checked(
            &fixture.paths,
            &report.plan_token,
            Some(u64::MAX),
            |point| {
                if point == "finalizing" {
                    let (dir, _) = read_transaction(&fixture.paths)?.unwrap();
                    if replace_directory {
                        fs::rename(&dir, dir.with_extension("saved"))?;
                        fs::create_dir(&dir)?;
                    }
                    let target = dir.join(format!("{FIRST}-video.mov"));
                    if target.exists() {
                        fs::remove_file(&target)?;
                    }
                    fs::write(&target, b"foreign replacement")?;
                    replaced_path = Some(target);
                }
                Ok(())
            },
        );
        assert!(result.is_err() || result.as_ref().unwrap().cleanup_pending);
        assert_eq!(
            fs::read(replaced_path.unwrap()).unwrap(),
            b"foreign replacement"
        );
    }
}

#[test]
fn final_state_cleanup_does_not_reapprove_a_replaced_same_named_file() {
    let fixture = Fixture::new();
    fixture.add(FIRST);
    fixture.execute();
    let (dir, journal) = read_transaction(&fixture.paths).unwrap().unwrap();
    let marker = resolved_marker(&fixture.paths, &dir, &journal, true).unwrap();
    transaction::atomic_bytes(
        &marker_path(&fixture.paths),
        &serde_json::to_vec(&marker).unwrap(),
    )
    .unwrap();
    let target = dir.join("after.json");
    fs::remove_file(&target).unwrap();
    fs::write(&target, b"foreign file placed at same name").unwrap();
    let report = finalize_state(&fixture.paths, true, None).unwrap();
    assert!(finalize_state(&fixture.paths, false, Some(&report.plan_token)).is_err());
    assert_eq!(
        fs::read(target).unwrap(),
        b"foreign file placed at same name"
    );
}

#[test]
fn already_absent_state_finalization_is_read_only_idempotent_and_rejects_owned_entries() {
    let fixture = Fixture::new();
    let before = fixture.shared();
    let report = finalize_state(&fixture.paths, true, None).unwrap();
    finalize_state(&fixture.paths, false, Some(&report.plan_token)).unwrap();
    assert!(!fixture.paths.state.exists());
    assert_eq!(fixture.shared(), before);
    fixture.add(FIRST);
    assert!(finalize_state(&fixture.paths, true, None).is_err());
    assert!(!fixture.paths.state.exists());
}

fn import_normally(fixture: &Fixture, id: &str, round: u32) {
    let plan = install::make_catalog_plan(&fixture.paths, id, Some("Synthetic"), false).unwrap();
    let transaction_id = transaction::execute(&fixture.paths, &plan, |dir| {
        fs::write(
            dir.join("new-video.mov"),
            format!("synthetic video {round}"),
        )?;
        fs::write(
            dir.join("new-thumbnail.png"),
            format!("synthetic thumbnail {round}"),
        )?;
        Ok(())
    })
    .unwrap();
    assert!(!cleanup::outcome(&fixture.paths, &transaction_id).pending);
}

#[test]
fn complete_lifecycle_preserves_later_foreign_changes_and_removes_receipts() {
    let fixture = Fixture::new();
    let original = fixture.catalog();
    for round in 0..2 {
        import_normally(&fixture, FIRST, round);
    }
    let rename = install::make_rename_plan(&fixture.paths, FIRST, "Renamed").unwrap();
    transaction::execute_rename(&fixture.paths, &rename).unwrap();
    let mut expected = original;
    expected["future"]["addedAfterPhontoInstall"] = json!({"new":[1,2,3]});
    expected["assets"][1]["keep"] = json!("third party changed later");
    expected["categories"][1]["newSetting"] = json!([false, 23]);
    let mut current = fixture.catalog();
    current["future"] = expected["future"].clone();
    current["assets"][1] = expected["assets"][1].clone();
    current["categories"][1] = expected["categories"][1].clone();
    fixture.set_catalog(current);
    let selected = selected_bytes("wallper", "Idle");
    fs::write(&fixture.paths.selection, &selected).unwrap();
    let receipts = fs::read_to_string(fixture.paths.state.join(ownership::FILE)).unwrap();
    assert!(!receipts.contains(fixture.paths.home.to_str().unwrap()));
    let report = fixture.execute();
    assert!(!report.cleanup_pending, "{:?}", report.blockers);
    assert_eq!(fixture.catalog(), expected);
    assert_eq!(fs::read(&fixture.paths.selection).unwrap(), selected);
    for path in fixture.paths.resources(FIRST) {
        assert!(!path.exists());
    }
    let finalization = finalize_state(&fixture.paths, true, None).unwrap();
    finalize_state(&fixture.paths, false, Some(&finalization.plan_token)).unwrap();
    assert!(!fixture.paths.state.exists());
    assert_eq!(fixture.catalog(), expected);
}

#[test]
fn foreign_uuid_references_block_deletion_and_last_collection_removal() {
    for case in ["representative", "subcategory", "category", "unknown"] {
        let fixture = Fixture::new();
        fixture.add(FIRST);
        let mut current = fixture.catalog();
        match case {
            "representative" => current["categories"][1]["representativeAssetID"] = json!(FIRST),
            "subcategory" => current["assets"][1]["subcategories"] = json!([install::SUBCATEGORY]),
            "category" => current["future"]["currentCategory"] = json!(install::CATEGORY),
            _ => {
                current["future"]["references"] =
                    json!([format!("prefix:{}:suffix", FIRST.to_ascii_lowercase())])
            }
        }
        fixture.set_catalog(current);
        let before = fixture.shared();
        assert!(preview(&fixture.paths).is_err(), "case {case}");
        assert!(
            install::make_catalog_plan(&fixture.paths, FIRST, None, true).is_err(),
            "case {case}"
        );
        assert_eq!(before, fixture.shared());
        if matches!(case, "subcategory" | "category") {
            fixture.add(SECOND);
            assert!(install::make_catalog_plan(&fixture.paths, FIRST, None, true).is_ok());
        }
    }
}

#[test]
fn receipts_identify_orphans_after_normal_import_backups_are_gone() {
    for missing_video in [false, true] {
        let fixture = Fixture::new();
        let foreign = fixture.catalog();
        import_normally(&fixture, FIRST, 0);
        assert!(
            cleanup::historical_resources(&fixture.paths)
                .unwrap()
                .is_empty()
        );
        fixture.set_catalog(foreign.clone());
        if missing_video {
            fs::remove_file(&fixture.paths.resources(FIRST)[0]).unwrap();
        }
        let preview = fixture.plan();
        assert!(
            preview
                .items
                .iter()
                .any(|item| item.id == FIRST && item.kind == "orphan_media")
        );
        let report = fixture.execute();
        assert!(!report.cleanup_pending, "{:?}", report.blockers);
        assert_eq!(fixture.catalog(), foreign);
        for path in fixture.paths.resources(FIRST) {
            assert!(!path.exists());
        }
        let finalization = finalize_state(&fixture.paths, true, None).unwrap();
        finalize_state(&fixture.paths, false, Some(&finalization.plan_token)).unwrap();
        assert!(!fixture.paths.state.exists());
    }
}

#[test]
fn replaced_owned_files_are_not_readopted_for_remove_replace_or_uninstall() {
    for orphan in [false, true] {
        let fixture = Fixture::new();
        let foreign = fixture.catalog();
        import_normally(&fixture, FIRST, 0);
        let target = fixture.paths.resources(FIRST)[0].clone();
        fs::rename(&target, fixture.paths.home.join("external-saved-original")).unwrap();
        fs::write(&target, b"synthetic video 0").unwrap();
        let before = fixture.shared();
        assert!(install::make_catalog_plan(&fixture.paths, FIRST, None, true).is_err());
        assert!(install::make_catalog_plan(&fixture.paths, FIRST, Some("Replace"), false).is_err());
        assert_eq!(before, fixture.shared());
        if orphan {
            fixture.set_catalog(foreign);
        }
        let before = fixture.shared();
        // Drift is reported as a blocker naming the asset, never as a bare
        // error, and the blocked plan cannot execute.
        let report = preview(&fixture.paths).unwrap();
        assert!(
            report
                .blockers
                .iter()
                .any(|blocker| blocker.contains(FIRST)),
            "orphan={orphan}: {:?}",
            report.blockers
        );
        assert!(execute(&fixture.paths, &report.plan_token).is_err());
        assert_eq!(before, fixture.shared());
    }
}

#[test]
fn committed_cleanup_resumes_without_overwriting_later_foreign_changes() {
    let fixture = Fixture::new();
    import_normally(&fixture, FIRST, 0);
    let plan = fixture.plan();
    let report = execute_checked(&fixture.paths, &plan.plan_token, Some(u64::MAX), |point| {
        if point == "finalizing" {
            anyhow::bail!("simulated interrupted cleanup");
        }
        Ok(())
    })
    .unwrap();
    assert!(report.cleanup_pending);
    let mut current = fixture.catalog();
    current["future"]["foreignChangeAfterCommit"] = json!(true);
    fixture.set_catalog(current.clone());
    let report = preview(&fixture.paths).unwrap();
    let resumed = execute_checked(&fixture.paths, &report.plan_token, Some(u64::MAX), |_| {
        Ok(())
    })
    .unwrap();
    assert!(!resumed.cleanup_pending, "{:?}", resumed.blockers);
    assert_eq!(fixture.catalog(), current);
    let finalization = finalize_state(&fixture.paths, true, None).unwrap();
    finalize_state(&fixture.paths, false, Some(&finalization.plan_token)).unwrap();
    assert_eq!(fixture.catalog(), current);
}

#[test]
fn postcommit_changes_cannot_be_reported_as_complete() {
    for point in ["finalizing", "purge"] {
        for foreign_reference in [false, true] {
            let fixture = Fixture::new();
            fixture.add(FIRST);
            let plan = fixture.plan();
            let report = execute_checked(&fixture.paths, &plan.plan_token, Some(u64::MAX), |at| {
                if at == point {
                    if foreign_reference {
                        let mut current = fixture.catalog();
                        current["future"]["foreignReference"] = json!(FIRST);
                        fixture.set_catalog(current);
                    } else {
                        fs::write(
                            &fixture.paths.resources(FIRST)[0],
                            b"media reappeared after commit",
                        )?;
                    }
                }
                Ok(())
            })
            .unwrap();
            assert!(report.cleanup_pending || !report.blockers.is_empty());
            assert!(finalize_state(&fixture.paths, true, None).is_err());
        }
    }
}

#[test]
fn rollback_refreshes_receipts_for_the_restored_file_identities() {
    let fixture = Fixture::new();
    import_normally(&fixture, FIRST, 0);
    let plan = fixture.plan();
    let result = execute_checked(&fixture.paths, &plan.plan_token, Some(u64::MAX), |point| {
        if point == "resource" {
            anyhow::bail!("rollback after a resource was deleted");
        }
        Ok(())
    });
    assert!(result.is_err());
    assert!(!maintenance_state(&fixture.paths).unwrap());
    ownership::verify_existing(&fixture.paths, FIRST).unwrap();
    assert!(!fixture.execute().cleanup_pending);
}

#[test]
fn historical_gc_preserves_live_ownership_before_discarding_its_last_proof() {
    for orphan in [false, true] {
        let fixture = Fixture::new();
        let foreign = fixture.catalog();
        fixture.retained_history(FIRST);
        assert!(ownership::read(&fixture.paths).unwrap().is_empty());
        if orphan {
            fixture.set_catalog(foreign.clone());
        }
        let preview = cleanup::preview(&fixture.paths).unwrap();
        let cleaned = cleanup::apply(&fixture.paths, &preview.plan_token).unwrap();
        assert!(!cleaned.cleanup_pending, "{:?}", cleaned.blockers);
        assert!(cleaned.blockers.is_empty());
        assert!(
            cleanup::historical_resources(&fixture.paths)
                .unwrap()
                .is_empty()
        );
        if orphan {
            // Storage & Cleanup removes provable orphaned media itself, then
            // forgets the receipt that was recorded before its proof was discarded.
            assert!(!ownership::read(&fixture.paths).unwrap().contains_key(FIRST));
            for path in fixture.paths.resources(FIRST) {
                assert!(!path.exists());
            }
        } else {
            assert!(ownership::read(&fixture.paths).unwrap().contains_key(FIRST));
        }
        let report = fixture.execute();
        assert!(!report.cleanup_pending, "{:?}", report.blockers);
        assert_eq!(fixture.catalog(), foreign);
        for path in fixture.paths.resources(FIRST) {
            assert!(!path.exists());
        }
    }
}

#[test]
fn replacement_refuses_shared_assets_media_and_uuid_references_without_changes() {
    for case in ["membership", "video", "asset-id"] {
        let fixture = Fixture::new();
        import_normally(&fixture, FIRST, 0);
        let mut current = fixture.catalog();
        match case {
            "membership" => current["assets"]
                .as_array_mut()
                .unwrap()
                .last_mut()
                .unwrap()["categories"]
                .as_array_mut()
                .unwrap()
                .push(json!("wallper-category")),
            "video" => {
                current["assets"][1]["alternateVideo"] =
                    json!(install::file_url(&fixture.paths.resources(FIRST)[0]))
            }
            _ => current["categories"][1]["representativeAssetID"] = json!(FIRST),
        }
        fixture.set_catalog(current);
        let before = fixture.shared();
        let receipt = fs::read(fixture.paths.state.join(ownership::FILE)).unwrap();
        assert!(
            install::make_catalog_plan(&fixture.paths, FIRST, Some("Replace"), false).is_err(),
            "case {case}"
        );
        assert_eq!(before, fixture.shared());
        assert_eq!(
            receipt,
            fs::read(fixture.paths.state.join(ownership::FILE)).unwrap()
        );
    }
}

#[test]
fn replacement_preserves_references_to_collections_that_still_exist() {
    let fixture = Fixture::new();
    import_normally(&fixture, FIRST, 0);
    let mut current = fixture.catalog();
    current["assets"][1]["subcategories"] = json!([install::SUBCATEGORY]);
    current["future"]["currentCategory"] = json!(install::CATEGORY);
    fixture.set_catalog(current);
    import_normally(&fixture, FIRST, 1);
    let current = fixture.catalog();
    assert_eq!(
        current["assets"][1]["subcategories"],
        json!([install::SUBCATEGORY])
    );
    assert_eq!(current["future"]["currentCategory"], install::CATEGORY);
    assert_eq!(
        fs::read(&fixture.paths.resources(FIRST)[0]).unwrap(),
        b"synthetic video 1"
    );
}

// A reboot can renumber `st_dev` for the whole volume. Durable uninstall
// records must still recover, continue, and finish on their inode identities.
#[test]
fn precommit_recovery_accepts_a_journal_written_on_another_device() {
    for stop in ["prepared", "resource"] {
        let fixture = Fixture::new();
        fixture.add(FIRST);
        fixture.add(SECOND);
        let before = fixture.shared();
        let report = fixture.plan();
        let crashed = catch_unwind(AssertUnwindSafe(|| {
            let _ = execute_checked(
                &fixture.paths,
                &report.plan_token,
                Some(u64::MAX),
                |point| {
                    if point == stop {
                        panic!("simulated process loss");
                    }
                    Ok(())
                },
            );
        }));
        assert!(crashed.is_err());
        let (dir, _) = read_transaction(&fixture.paths).unwrap().unwrap();
        shift_recorded_devices(&dir.join("journal.json"));
        shift_recorded_devices(&marker_path(&fixture.paths));
        let report = recover(&fixture.paths, true, None).unwrap();
        recover(&fixture.paths, false, Some(&report.plan_token)).unwrap();
        assert_eq!(before, fixture.shared(), "checkpoint {stop}");
        assert!(!maintenance_state(&fixture.paths).unwrap());
    }
}

#[test]
fn postcommit_continuation_accepts_a_journal_written_on_another_device() {
    let fixture = Fixture::new();
    fixture.add(FIRST);
    let planned = fixture.plan();
    let report = execute_checked(
        &fixture.paths,
        &planned.plan_token,
        Some(u64::MAX),
        |point| {
            if point == "finalizing" {
                anyhow::bail!("injected cleanup failure");
            }
            Ok(())
        },
    )
    .unwrap();
    assert!(report.cleanup_pending);
    let (dir, _) = read_transaction(&fixture.paths).unwrap().unwrap();
    shift_recorded_devices(&dir.join("journal.json"));
    shift_recorded_devices(&marker_path(&fixture.paths));
    let resumed = execute(&fixture.paths, &preview(&fixture.paths).unwrap().plan_token).unwrap();
    assert!(!resumed.cleanup_pending, "{:?}", resumed.blockers);
    let planned = finalize_state(&fixture.paths, true, None).unwrap();
    assert!(planned.blockers.is_empty(), "{:?}", planned.blockers);
    finalize_state(&fixture.paths, false, Some(&planned.plan_token)).unwrap();
    assert!(!fixture.paths.state.exists());
}

#[test]
fn final_state_cleanup_accepts_a_marker_written_on_another_device() {
    let fixture = Fixture::new();
    fixture.add(FIRST);
    fixture.execute();
    let (dir, _) = read_transaction(&fixture.paths).unwrap().unwrap();
    shift_recorded_devices(&dir.join("journal.json"));
    // The resolved marker snapshots the directory as it is now, journal included.
    let (dir, journal) = read_transaction(&fixture.paths).unwrap().unwrap();
    let marker = resolved_marker(&fixture.paths, &dir, &journal, true).unwrap();
    transaction::atomic_bytes(
        &marker_path(&fixture.paths),
        &serde_json::to_vec(&marker).unwrap(),
    )
    .unwrap();
    shift_recorded_devices(&marker_path(&fixture.paths));
    let planned = finalize_state(&fixture.paths, true, None).unwrap();
    assert!(planned.blockers.is_empty(), "{:?}", planned.blockers);
    finalize_state(&fixture.paths, false, Some(&planned.plan_token)).unwrap();
    assert!(!fixture.paths.state.exists());
}

#[test]
fn recovery_publication_cannot_overwrite_a_late_arrival() {
    let f = Fixture::new();
    let backup = f.paths.home.join("validated-after");
    fs::write(&backup, b"earlier contents").unwrap();
    let stamp = snapshot_file(&backup).unwrap();
    let target = &f.paths.resources(FIRST)[0];
    fs::create_dir_all(target.parent().unwrap()).unwrap();
    fs::write(target, b"later").unwrap();
    assert!(restore_absent(&f.paths, &backup, target, &stamp).is_err());
    assert_eq!(fs::read(target).unwrap(), b"later");
    fs::remove_file(target).unwrap();
    restore_absent(&f.paths, &backup, target, &stamp).unwrap();
    assert_eq!(fs::read(target).unwrap(), b"earlier contents");
}
