use super::{
    api, edit, frames,
    install::{self, CATEGORY, Paths},
    interpolate, media, protocol, selection, source, transaction, transcode,
};
use anyhow::{Result, bail};
use serde_json::{Value, json};
use std::{
    collections::BTreeMap,
    fs,
    path::{Path, PathBuf},
};

#[path = "integrity_tests.rs"]
mod integrity_tests;

#[path = "recovery_tests.rs"]
mod recovery_tests;

#[path = "media_tests.rs"]
mod media_tests;

#[path = "cadence_tests.rs"]
mod cadence_tests;

#[path = "reorder_tests.rs"]
mod reorder_tests;

#[path = "recovery_snapshot_tests.rs"]
mod recovery_snapshot_tests;

#[path = "media_diagnostics_tests.rs"]
mod media_diagnostics_tests;

#[path = "cadence_stability_tests.rs"]
mod cadence_stability_tests;

#[path = "processing_tests.rs"]
mod processing_tests;

#[path = "storage_tests.rs"]
mod storage_tests;

#[path = "cleanup_tests.rs"]
mod cleanup_tests;

#[path = "ownership_tests.rs"]
mod ownership_tests;

#[path = "activation_tests.rs"]
mod activation_tests;

#[path = "durable_tests.rs"]
mod durable_tests;

#[path = "catalog_compatibility_tests.rs"]
mod catalog_compatibility_tests;

// VideoToolbox's neural frame processor is a shared GPU resource. Concurrent
// test sessions produced differences even between identical full submissions
// on macOS 27 Beta. Serialize the complete frame-processor scenarios, including
// their reference sessions, while keeping CPU/transaction tests concurrent.
static FRAME_PROCESSOR_TEST_LOCK: std::sync::Mutex<()> = std::sync::Mutex::new(());

pub(super) fn frame_processor_test_guard() -> std::sync::MutexGuard<'static, ()> {
    FRAME_PROCESSOR_TEST_LOCK
        .lock()
        .unwrap_or_else(|error| error.into_inner())
}

struct Fixture {
    _root: tempfile::TempDir,
    paths: Paths,
    source: PathBuf,
}
impl Fixture {
    fn new() -> Self {
        let root = tempfile::tempdir().unwrap();
        let paths = Paths::new(root.path().to_path_buf());
        fs::create_dir_all(paths.manifest.parent().unwrap()).unwrap();
        fs::create_dir_all(paths.selection.parent().unwrap()).unwrap();
        fs::write(&paths.manifest,serde_json::to_vec(&json!({"version":2,"future":{"data":null},"assets":[{"id":"apple-asset","categories":[],"subcategories":[],"previewImage":"","unknown":null}],"categories":[{"id":"apple-category","future":[],"preferredOrder":null}]})).unwrap()).unwrap();
        fs::write(
            &paths.system_manifest,
            br#"{"version":2,"assets":[],"categories":[]}"#,
        )
        .unwrap();
        fs::write(paths.catalog_preferences.as_ref().unwrap(), b"{}").unwrap();
        fs::write(&paths.selection, selection_bytes("apple-asset", "Desktop")).unwrap();
        let source = root.path().join("原片 #% video.mp4");
        fs::write(&source, b"source bytes").unwrap();
        let source = source.canonicalize().unwrap();
        Self {
            _root: root,
            paths,
            source,
        }
    }
    fn plan(&self, remove: bool) -> install::Plan {
        install::make_plan(&self.paths, &self.source, None, remove).unwrap()
    }
    fn install(&self) -> String {
        let plan = self.plan(false);
        transaction::execute(&self.paths, &plan, stage_media).unwrap()
    }
    fn historical_install(&self) -> String {
        let plan = self.plan(false);
        transaction::execute_retained_fixture(&self.paths, &plan, stage_media).unwrap()
    }
}
fn stage_media(dir: &Path) -> Result<()> {
    fs::write(dir.join("new-video.mov"), mov_fixture())?;
    fs::write(dir.join("new-thumbnail.png"), png_fixture())?;
    Ok(())
}
fn dict(items: Vec<(&str, plist::Value)>) -> plist::Value {
    plist::Value::Dictionary(items.into_iter().map(|(k, v)| (k.to_owned(), v)).collect())
}
/// One slot record as System Settings writes it: the aerial choice's
/// configuration is itself a binary plist embedded as data.
fn aerial_record(id: &str) -> plist::Value {
    let mut encoded = Vec::new();
    dict(vec![("assetID", plist::Value::String(id.to_owned()))])
        .to_writer_binary(&mut encoded)
        .unwrap();
    let choice = dict(vec![
        (
            "Provider",
            plist::Value::String("com.apple.wallpaper.choice.aerials".into()),
        ),
        ("Configuration", plist::Value::Data(encoded)),
        ("Files", plist::Value::Array(vec![])),
    ]);
    dict(vec![(
        "Content",
        dict(vec![("Choices", plist::Value::Array(vec![choice]))]),
    )])
}
fn selection_bytes(id: &str, mode: &str) -> Vec<u8> {
    let record = aerial_record(id);
    let root = dict(vec![
        ("SystemDefault", dict(vec![(mode, record.clone())])),
        (
            "Spaces",
            dict(vec![(
                "space-2",
                dict(vec![(
                    "Displays",
                    dict(vec![("screen-2", dict(vec![(mode, record)]))]),
                )]),
            )]),
        ),
    ]);
    let mut bytes = Vec::new();
    root.to_writer_binary(&mut bytes).unwrap();
    bytes
}
fn snapshot(root: &Path) -> BTreeMap<PathBuf, Vec<u8>> {
    fn visit(root: &Path, p: &Path, out: &mut BTreeMap<PathBuf, Vec<u8>>) {
        for e in fs::read_dir(p).unwrap() {
            let p = e.unwrap().path();
            if p.is_dir() {
                out.insert(p.strip_prefix(root).unwrap().to_path_buf(), vec![]);
                visit(root, &p, out);
            } else {
                out.insert(
                    p.strip_prefix(root).unwrap().to_path_buf(),
                    fs::read(&p).unwrap(),
                );
            }
        }
    }
    let mut out = BTreeMap::new();
    visit(root, root, &mut out);
    out
}
/// Simulate the next boot numbering the volume differently: every recorded
/// `st_dev` moves by one while inode, length, and timestamps stay the same.
/// XNU derives `st_dev` from a per-boot mount counter, so persisted identities
/// must survive this. One tempdir has one live device, so the renumbering is
/// injected into the persisted JSON instead.
pub(super) fn shift_recorded_devices(path: &Path) {
    fn bump(value: &mut Value, shifted: &mut usize) {
        if let Some(device) = value.as_u64() {
            *value = json!(device + 1);
            *shifted += 1;
        }
    }
    fn walk(value: &mut Value, shifted: &mut usize) {
        match value {
            Value::Object(fields) => {
                for (key, child) in fields.iter_mut() {
                    match key.as_str() {
                        // ownership.json stamps, journal-nested receipts, and
                        // cleanup.json stamps name the field.
                        "device" => bump(child, shifted),
                        // The uninstall journal and marker record [device, inode].
                        "directory_identity" => {
                            if let Some(first) = child.get_mut(0) {
                                bump(first, shifted);
                            }
                        }
                        // backup_stamps: [[7 fields] | null; 2];
                        // cleanup_files: {name: [7 fields]}.
                        "backup_stamps" | "cleanup_files" => {
                            let stamps: Vec<&mut Value> = match child {
                                Value::Array(items) => items.iter_mut().collect(),
                                Value::Object(items) => items.values_mut().collect(),
                                _ => Vec::new(),
                            };
                            for stamp in stamps {
                                if let Some(first) = stamp.get_mut(0) {
                                    bump(first, shifted);
                                }
                            }
                        }
                        _ => walk(child, shifted),
                    }
                }
            }
            Value::Array(items) => items.iter_mut().for_each(|item| walk(item, shifted)),
            _ => {}
        }
    }
    let mut value: Value = serde_json::from_slice(&fs::read(path).unwrap()).unwrap();
    let mut shifted = 0;
    walk(&mut value, &mut shifted);
    assert!(
        shifted > 0,
        "no recorded device to renumber in {}",
        path.display()
    );
    fs::write(path, serde_json::to_vec_pretty(&value).unwrap()).unwrap();
}
fn box_bytes(name: &[u8; 4], payload: &[u8]) -> Vec<u8> {
    let mut b = ((payload.len() + 8) as u32).to_be_bytes().to_vec();
    b.extend(name);
    b.extend(payload);
    b
}
fn mov_fixture() -> Vec<u8> {
    let mut hvcc = vec![0; 23];
    hvcc[0] = 1;
    hvcc[1] = 2;
    hvcc[21] = (2 << 3) | 3;
    hvcc[22] = 1;
    hvcc.extend([32, 0, 1, 0, 4, 64, 1, 0, 2]);
    let mut visual = vec![0; 78];
    visual.extend(box_bytes(b"hvcC", &hvcc));
    visual.extend([0; 4]); // QuickTime ImageDescription extension terminator.
    let mut entries = vec![0; 8];
    entries[7] = 1;
    entries.extend(box_bytes(b"hvc1", &visual));
    let mut tree = box_bytes(b"stsd", &entries);
    for name in [b"stbl", b"minf", b"mdia", b"trak", b"moov"] {
        tree = box_bytes(name, &tree);
    }
    // Two length-prefixed VCL NALs, one base and one enhancement layer.
    tree.extend(box_bytes(
        b"mdat",
        &[0, 0, 0, 3, 2, 1, 0, 0, 0, 0, 3, 6, 2, 0],
    ));
    tree
}
fn png_fixture() -> Vec<u8> {
    vec![
        137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, 73, 72, 68, 82, 0, 0, 0, 1, 0, 0, 0, 1, 8, 6,
        0, 0, 0, 31, 21, 196, 137, 0, 0, 0, 13, 73, 68, 65, 84, 120, 156, 99, 248, 207, 192, 240,
        31, 0, 5, 0, 1, 255, 137, 153, 61, 29, 0, 0, 0, 0, 73, 69, 78, 68, 174, 66, 96, 130,
    ]
}

#[test]
fn selection_decodes_nested_binary_plists_for_all_modes() {
    let id = "D0E516D5-DA9A-53A7-B175-00486073A48D";
    for mode in ["Desktop", "Idle", "Linked"] {
        assert!(selection::check_bytes(&selection_bytes(id, mode), id).is_err());
        assert!(selection::check_bytes(&selection_bytes("other", mode), id).is_ok());
    }
    assert!(selection::check_bytes(b"not a plist", id).is_err());
    let mut unknown = Vec::new();
    dict(vec![("NewLayout", plist::Value::Array(vec![]))])
        .to_writer_binary(&mut unknown)
        .unwrap();
    assert!(selection::check_bytes(&unknown, id).is_err());
}
#[test]
fn selection_reports_each_slot_and_scope_separately() {
    use selection::{Context, Scope, Slot};
    const A: &str = "AAAAAAAA-0000-5000-8000-000000000001";
    const B: &str = "BBBBBBBB-0000-5000-8000-000000000002";
    const C: &str = "CCCCCCCC-0000-5000-8000-000000000003";
    const D: &str = "DDDDDDDD-0000-5000-8000-000000000004";
    let root = dict(vec![
        (
            "SystemDefault",
            dict(vec![
                ("Desktop", aerial_record(A)),
                ("Idle", aerial_record(B)),
                ("Type", plist::Value::String("individual".into())),
            ]),
        ),
        (
            "AllSpacesAndDisplays",
            dict(vec![
                ("Desktop", aerial_record(A)),
                ("Idle", aerial_record(B)),
            ]),
        ),
        (
            "Spaces",
            dict(vec![(
                "space-2",
                dict(vec![(
                    "Displays",
                    dict(vec![(
                        "screen-2",
                        dict(vec![("Desktop", aerial_record(C))]),
                    )]),
                )]),
            )]),
        ),
        ("Displays", dict(vec![])),
        ("Recent", plist::Value::String(format!("history:{D}"))),
    ]);
    let mut bytes = Vec::new();
    root.to_writer_binary(&mut bytes).unwrap();
    let snapshot = selection::snapshot_from_bytes(&bytes).unwrap();
    let context = |slot, scope| Context { slot, scope };
    assert_eq!(
        snapshot.contexts(&A.to_ascii_lowercase()),
        vec![
            context(Slot::Desktop, Scope::SystemDefault),
            context(Slot::Desktop, Scope::AllSpaces)
        ]
    );
    assert_eq!(
        snapshot.contexts(B),
        vec![
            context(Slot::ScreenSaver, Scope::SystemDefault),
            context(Slot::ScreenSaver, Scope::AllSpaces)
        ]
    );
    assert_eq!(
        snapshot.contexts(C),
        vec![context(Slot::Desktop, Scope::Space)]
    );
    // A stray mention outside any choice still counts as in use, with unknown placement.
    assert!(snapshot.selected(D));
    assert_eq!(
        snapshot.contexts(D),
        vec![context(Slot::Unknown, Scope::Unknown)]
    );
    assert!(
        snapshot
            .contexts("EEEEEEEE-0000-5000-8000-000000000005")
            .is_empty()
    );
}
#[test]
fn list_marks_a_screen_saver_only_reference_as_in_use_with_its_slot() {
    let f = Fixture::new();
    f.install();
    let id = install::asset_id(&f.source);
    let root = dict(vec![
        (
            "SystemDefault",
            dict(vec![
                ("Desktop", aerial_record("apple-asset")),
                ("Idle", aerial_record(&id)),
            ]),
        ),
        (
            "AllSpacesAndDisplays",
            dict(vec![
                ("Desktop", aerial_record("apple-asset")),
                ("Idle", aerial_record(&id)),
            ]),
        ),
    ]);
    let mut bytes = Vec::new();
    root.to_writer_binary(&mut bytes).unwrap();
    fs::write(&f.paths.selection, bytes).unwrap();
    let list = super::api::list_at(&f.paths).unwrap();
    let item = &list["items"][0];
    assert_eq!(item["id"], id);
    assert_eq!(item["selection"], "selected");
    assert_eq!(item["can_delete"], false);
    assert_eq!(item["delete_block_reason"], "in_use");
    assert_eq!(
        item["selection_contexts"],
        json!([
            {"slot": "screen_saver", "scope": "system_default"},
            {"slot": "screen_saver", "scope": "all_spaces"}
        ])
    );
    // The refusal names the slot so the user knows which setting to change.
    let error = install::make_plan(&f.paths, &f.source, None, true)
        .err()
        .expect("a referenced entry must not be deletable");
    assert_eq!(super::protocol::code(&error), "in_use");
    assert!(
        super::protocol::detail(&error).is_some_and(|d| d.contains("screen saver")),
        "{error:#}"
    );
    // Removing the screen-saver reference frees the entry.
    fs::write(&f.paths.selection, selection_bytes("apple-asset", "Idle")).unwrap();
    let list = super::api::list_at(&f.paths).unwrap();
    assert_eq!(list["items"][0]["selection"], "not_selected");
    assert_eq!(list["items"][0]["selection_contexts"], json!([]));
    assert_eq!(list["items"][0]["can_delete"], true);
}

#[test]
fn owned_uuid_is_stable_and_urls_encode_special_characters() {
    assert_eq!(
        install::asset_id(Path::new("/tmp/video.mp4")),
        "EA714DFC-D75A-588E-AAC4-F79086C50A4E"
    );
    assert_eq!(
        install::file_url(Path::new("/tmp/空 格#%.mov")),
        "file:///tmp/%E7%A9%BA%20%E6%A0%BC%23%25.mov"
    );
}

#[test]
fn invalid_encoded_configuration_cannot_authorize_deletion() {
    let f = Fixture::new();
    let choice = dict(vec![
        (
            "Provider",
            plist::Value::String("com.apple.wallpaper.choice.aerials".into()),
        ),
        ("Configuration", plist::Value::Data(vec![1, 2, 3])),
    ]);
    let root = dict(vec![(
        "SystemDefault",
        dict(vec![(
            "Linked",
            dict(vec![(
                "Content",
                dict(vec![("Choices", plist::Value::Array(vec![choice]))]),
            )]),
        )]),
    )]);
    let mut encoded = Vec::new();
    root.to_writer_binary(&mut encoded).unwrap();
    assert!(selection::check_bytes(&encoded, &install::asset_id(&f.source)).is_err());
}

fn fake_source_info() -> super::source::SourceInfo {
    super::source::SourceInfo {
        quality: Default::default(),
        duration_seconds: 6.0,
        nominal_fps: 24.0,
        width: 320,
        height: 180,
        display_width: 320,
        display_height: 180,
        track_start_seconds: 0.0,
        track_start_time: unsafe { objc2_core_media::CMTime::new(0, 24) },
        duration_time: unsafe { objc2_core_media::CMTime::new(144, 24) },
        transform: objc2_core_foundation::CGAffineTransform {
            a: 1.0,
            b: 0.0,
            c: 0.0,
            d: 1.0,
            tx: 0.0,
            ty: 0.0,
        },
    }
}

#[test]
fn list_shows_unknown_selection_as_blocked_not_as_unselected() {
    let f = Fixture::new();
    f.install();
    fs::write(&f.paths.selection, b"unrecognized").unwrap();
    let library = super::api::list_at(&f.paths).unwrap();
    assert_eq!(library["items"][0]["selection"], "unknown");
    assert_eq!(library["items"][0]["can_delete"], false);
    assert_eq!(
        library["items"][0]["delete_block_reason"],
        "selection_unknown"
    );
}
fn skip_options(video: PathBuf) -> super::api::ImportOptions {
    super::api::ImportOptions {
        video,
        name: None,
        remove: false,
        dry_run: false,
        verify: false,
        edit: Default::default(),
        if_exists: super::api::IfExists::Skip,
        source_token: None,
        expected_variant: None,
        json: false,
    }
}

#[test]
fn json_protocol_emits_one_terminal_and_survives_broken_stdout() {
    use std::{
        io::{self, Write},
        sync::{Arc, Mutex},
    };
    struct Capture(Arc<Mutex<Vec<u8>>>);
    impl Write for Capture {
        fn write(&mut self, b: &[u8]) -> io::Result<usize> {
            self.0.lock().unwrap().extend_from_slice(b);
            Ok(b.len())
        }
        fn flush(&mut self) -> io::Result<()> {
            Ok(())
        }
    }
    let data = Arc::new(Mutex::new(Vec::new()));
    let reporter = super::protocol::Reporter::with_writer(true, Box::new(Capture(data.clone())));
    reporter.progress(
        crate::macos_live_lockscreen::protocol::ProgressStage::Transcoding,
        Some(f64::NAN),
    );
    reporter.result(super::protocol::CommandResult::Install {
        reload_warning: None,
        status: super::protocol::InstallStatus::Skipped,
        asset_id: "fixture".into(),
        backup_id: None,
        tidy: None,
        cleanup: None,
    });
    reporter.progress(
        crate::macos_live_lockscreen::protocol::ProgressStage::Refreshing,
        None,
    );
    reporter.error(
        &super::protocol::failure(
            crate::macos_live_lockscreen::protocol::ErrorCode::InternalError,
            "late error",
        ),
        None,
    );
    let text = String::from_utf8(data.lock().unwrap().clone()).unwrap();
    let rows: Vec<Value> = text
        .lines()
        .map(|l| serde_json::from_str(l).unwrap())
        .collect();
    assert_eq!(rows.len(), 2);
    assert!(rows.iter().all(|v| v["version"] == 1));
    assert_eq!(rows[0]["fraction"], Value::Null);
    assert_eq!(rows[1]["type"], "result");
    struct Broken;
    impl Write for Broken {
        fn write(&mut self, _: &[u8]) -> io::Result<usize> {
            Err(io::ErrorKind::BrokenPipe.into())
        }
        fn flush(&mut self) -> io::Result<()> {
            Ok(())
        }
    }
    let reporter = super::protocol::Reporter::with_writer(true, Box::new(Broken));
    reporter.progress(
        crate::macos_live_lockscreen::protocol::ProgressStage::Committing,
        None,
    );
    reporter.result(super::protocol::CommandResult::Install {
        reload_warning: None,
        status: super::protocol::InstallStatus::Imported,
        asset_id: "fixture".into(),
        backup_id: None,
        tidy: None,
        cleanup: None,
    });
}

fn media_identity(paths: &Paths, id: &str) -> Vec<(Vec<u8>, u64, i64, i64)> {
    use std::os::unix::fs::MetadataExt;
    paths
        .resources(id)
        .iter()
        .map(|path| {
            let meta = fs::metadata(path).unwrap();
            (
                fs::read(path).unwrap(),
                meta.ino(),
                meta.mtime(),
                meta.mtime_nsec(),
            )
        })
        .collect()
}

fn without_names(mut catalog: Value, id: &str) -> Value {
    let asset = catalog["assets"]
        .as_array_mut()
        .unwrap()
        .iter_mut()
        .find(|a| a["id"].as_str() == Some(id))
        .unwrap()
        .as_object_mut()
        .unwrap();
    asset.remove("accessibilityLabel");
    asset.remove("localizedNameKey");
    catalog
}

// Transaction bookkeeping changes during recovery; the published catalog and
// media must return to their original bytes, including unrelated catalog data.
fn published_library_bytes(paths: &Paths, id: &str) -> Vec<Vec<u8>> {
    std::iter::once(paths.manifest.clone())
        .chain(paths.resources(id))
        .map(|path| fs::read(path).unwrap())
        .collect()
}

fn changed_selection_cases(id: &str) -> [(&'static str, Vec<u8>); 3] {
    [
        ("selected", selection_bytes(id, "Linked")),
        (
            "different selection",
            selection_bytes("another-apple-asset", "Desktop"),
        ),
        ("unknown selection", b"unknown selection format".to_vec()),
    ]
}

#[path = "loop_api_tests.rs"]
mod loop_api_tests;

const SHARED_PROTOCOL_FIXTURES: &[(&str, &str)] = &[
    (
        "probe-60",
        include_str!("../../tests/fixtures/protocol/probe-60.json"),
    ),
    (
        "probe-extreme",
        include_str!("../../tests/fixtures/protocol/probe-extreme.json"),
    ),
    (
        "probe-enhanced",
        include_str!("../../tests/fixtures/protocol/probe-enhanced.json"),
    ),
    (
        "check-enhanced",
        include_str!("../../tests/fixtures/protocol/check-enhanced.json"),
    ),
    (
        "list-enhanced",
        include_str!("../../tests/fixtures/protocol/list-enhanced.json"),
    ),
    (
        "resources-planned",
        include_str!("../../tests/fixtures/protocol/resources-planned.json"),
    ),
    (
        "resources-completed",
        include_str!("../../tests/fixtures/protocol/resources-completed.json"),
    ),
    (
        "resources-partial",
        include_str!("../../tests/fixtures/protocol/resources-partial.json"),
    ),
    (
        "list-protection",
        include_str!("../../tests/fixtures/protocol/list-protection.json"),
    ),
    (
        "list-ownership",
        include_str!("../../tests/fixtures/protocol/list-ownership.json"),
    ),
    (
        "adopt-planned",
        include_str!("../../tests/fixtures/protocol/adopt-planned.json"),
    ),
    (
        "adopt-adopted",
        include_str!("../../tests/fixtures/protocol/adopt-adopted.json"),
    ),
    (
        "loop-analysis",
        include_str!("../../tests/fixtures/protocol/loop-analysis.json"),
    ),
    (
        "progress-analyzing",
        include_str!("../../tests/fixtures/protocol/progress-analyzing.json"),
    ),
    (
        "reorder",
        include_str!("../../tests/fixtures/protocol/reorder.json"),
    ),
    (
        "install-tidy",
        include_str!("../../tests/fixtures/protocol/install-tidy.json"),
    ),
    (
        "error-detail",
        include_str!("../../tests/fixtures/protocol/error-detail.json"),
    ),
    (
        "error-localized",
        include_str!("../../tests/fixtures/protocol/error-localized.json"),
    ),
    (
        "error-localized-arguments",
        include_str!("../../tests/fixtures/protocol/error-localized-arguments.json"),
    ),
    (
        "diagnose",
        include_str!("../../tests/fixtures/protocol/diagnose.json"),
    ),
    (
        "check-compatible",
        include_str!("../../tests/fixtures/protocol/check-compatible.json"),
    ),
    (
        "list-ready",
        include_str!("../../tests/fixtures/protocol/list-ready.json"),
    ),
    (
        "list-processing",
        include_str!("../../tests/fixtures/protocol/list-processing.json"),
    ),
    (
        "list-storage",
        include_str!("../../tests/fixtures/protocol/list-storage.json"),
    ),
    (
        "probe",
        include_str!("../../tests/fixtures/protocol/probe.json"),
    ),
    (
        "install-reload-warning",
        include_str!("../../tests/fixtures/protocol/install-reload-warning.json"),
    ),
    (
        "probe-hdr",
        include_str!("../../tests/fixtures/protocol/probe-hdr.json"),
    ),
    (
        "remove-undo",
        include_str!("../../tests/fixtures/protocol/remove-undo.json"),
    ),
    (
        "error-cancelled",
        include_str!("../../tests/fixtures/protocol/error-cancelled.json"),
    ),
    (
        "check-preview",
        include_str!("../../tests/fixtures/protocol/check-preview.json"),
    ),
    (
        "probe-vfr",
        include_str!("../../tests/fixtures/protocol/probe-vfr.json"),
    ),
    (
        "install-imported",
        include_str!("../../tests/fixtures/protocol/install-imported.json"),
    ),
    (
        "install-skipped",
        include_str!("../../tests/fixtures/protocol/install-skipped.json"),
    ),
    (
        "remove",
        include_str!("../../tests/fixtures/protocol/remove.json"),
    ),
    (
        "rename",
        include_str!("../../tests/fixtures/protocol/rename.json"),
    ),
    (
        "restore-planned",
        include_str!("../../tests/fixtures/protocol/restore-planned.json"),
    ),
    (
        "restore-restored",
        include_str!("../../tests/fixtures/protocol/restore-restored.json"),
    ),
    (
        "error-recovery",
        include_str!("../../tests/fixtures/protocol/error-recovery.json"),
    ),
    (
        "progress",
        include_str!("../../tests/fixtures/protocol/progress.json"),
    ),
];

#[test]
fn shared_v1_protocol_fixtures_validate_with_unknown_fields() {
    for &(name, text) in SHARED_PROTOCOL_FIXTURES {
        let value: Value = serde_json::from_str(text).unwrap();
        super::protocol::validate_wire_value(&value)
            .unwrap_or_else(|error| panic!("{name}: {error:#}"));
        assert_eq!(value["version"], 1, "{name}");
        if name == "list-ready" {
            assert!(value.get("future_field").is_some());
            assert!(value["items"][0].get("future_field").is_some());
        }
    }
}

#[test]
fn reporter_emits_the_shared_v1_protocol_examples() {
    use std::{
        io::{self, Write},
        sync::{Arc, Mutex},
    };
    struct Capture(Arc<Mutex<Vec<u8>>>);
    impl Write for Capture {
        fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
            self.0.lock().unwrap().extend_from_slice(bytes);
            Ok(bytes.len())
        }
        fn flush(&mut self) -> io::Result<()> {
            Ok(())
        }
    }
    for &(name, text) in SHARED_PROTOCOL_FIXTURES {
        let mut expected: Value = serde_json::from_str(text).unwrap();
        // Forward fields are accepted by the validator; typed emission owns only v1 fields.
        expected.as_object_mut().unwrap().remove("future_field");
        if let Some(items) = expected.get_mut("items").and_then(Value::as_array_mut) {
            for item in items {
                item.as_object_mut().unwrap().remove("future_field");
            }
        }
        let bytes = Arc::new(Mutex::new(Vec::new()));
        let reporter =
            super::protocol::Reporter::with_writer(true, Box::new(Capture(bytes.clone())));
        match expected["type"].as_str().unwrap() {
            "result" => {
                let mut payload = expected.clone();
                payload.as_object_mut().unwrap().remove("version");
                payload.as_object_mut().unwrap().remove("type");
                reporter.result(serde_json::from_value(payload).unwrap());
            }
            "progress" => reporter.progress(
                serde_json::from_value(expected["stage"].clone()).unwrap(),
                expected["fraction"].as_f64(),
            ),
            "error" => {
                let code: super::protocol::ErrorCode =
                    serde_json::from_value(expected["code"].clone()).unwrap();
                let message = expected["message"].as_str().unwrap();
                let failure = match expected["detail"].as_str() {
                    Some(detail) => {
                        let mut detail = match expected["detail_key"].as_str() {
                            Some(key) => super::protocol::UserDetail::new(key, detail),
                            None => detail.into(),
                        };
                        if let Some(arguments) = expected["detail_arguments"].as_object() {
                            for (name, value) in arguments {
                                detail = detail.argument(name, value.as_str().unwrap());
                            }
                        }
                        super::protocol::failure_detailed(code, message, detail)
                    }
                    None => super::protocol::failure(code, message),
                };
                reporter.error(&failure, expected["backup_id"].as_str().map(str::to_owned));
            }
            kind => panic!("unsupported shared fixture event: {kind}"),
        }
        let output = String::from_utf8(bytes.lock().unwrap().clone()).unwrap();
        assert!(
            output.ends_with('\n'),
            "{name}: output must be newline terminated"
        );
        assert_eq!(output.lines().count(), 1, "{name}");
        assert_eq!(
            serde_json::from_str::<Value>(&output).unwrap(),
            expected,
            "{name}"
        );
    }
}

#[test]
fn shared_probe_example_matches_normalized_edit_identity_and_timing() {
    use super::edit::{EditInput, NormalizedEdit};
    let value: Value =
        serde_json::from_str(include_str!("../../tests/fixtures/protocol/probe.json")).unwrap();
    let source = install::asset_id(Path::new(value["input_path"].as_str().unwrap()));
    let duration = value["duration_seconds"].as_f64().unwrap();
    let edit = NormalizedEdit::normalize(
        EditInput {
            start: Some(1.25),
            end: Some(4.75),
            speed: Some(0.5),
            ..Default::default()
        },
        duration,
    )
    .unwrap();
    assert_eq!(value["source_id"], source);
    assert_eq!(value["variant_id"], edit.variant_id(&source));
    assert_eq!(
        value["normalized_edit"],
        serde_json::to_value(edit).unwrap()
    );
    assert_eq!(
        value["output_duration_seconds"].as_f64().unwrap(),
        edit.duration(duration)
    );
    assert_eq!(
        value["output_fps"].as_f64().unwrap(),
        value["nominal_fps"].as_f64().unwrap() * edit.speed()
    );
}

#[test]
fn shared_v1_protocol_rejects_missing_fields_and_invalid_semantics() {
    let fixture = |name: &str| -> Value {
        serde_json::from_str(
            SHARED_PROTOCOL_FIXTURES
                .iter()
                .find(|(key, _)| *key == name)
                .unwrap()
                .1,
        )
        .unwrap()
    };
    let mut malformed = Vec::new();
    let mut value = fixture("install-imported");
    value.as_object_mut().unwrap().remove("backup_id");
    malformed.push(value);
    let mut value = fixture("install-imported");
    value["status"] = json!("removed");
    malformed.push(value);
    let mut value = fixture("progress");
    value["fraction"] = json!(1.1);
    malformed.push(value);
    let mut value = fixture("list-ready");
    value["items"][0]
        .as_object_mut()
        .unwrap()
        .remove("thumbnail_path");
    malformed.push(value);
    let mut value = fixture("probe");
    value["normalized_edit"]
        .as_object_mut()
        .unwrap()
        .remove("end_us");
    malformed.push(value);
    let mut value = fixture("probe");
    value["normalized_edit"]["speed_den"] = json!(0);
    malformed.push(value);
    let mut value = fixture("probe");
    value["display_height"] = json!(0);
    malformed.push(value);
    let mut value = fixture("error-detail");
    value["detail"] = json!(42);
    malformed.push(value);
    let mut value = fixture("error-detail");
    value["detail"] = json!("");
    malformed.push(value);
    let mut value = fixture("error-localized");
    value["detail_key"] = json!("");
    malformed.push(value);
    let mut value = fixture("error-localized");
    value.as_object_mut().unwrap().remove("detail");
    malformed.push(value);
    let mut value = fixture("error-localized-arguments");
    value["detail_arguments"]["width"] = json!(3840);
    malformed.push(value);
    let mut value = fixture("error-localized-arguments");
    value.as_object_mut().unwrap().remove("detail_key");
    malformed.push(value);
    let mut value = fixture("error-localized-arguments");
    value["detail_arguments"] = json!({"": "3840"});
    malformed.push(value);
    for value in malformed {
        assert!(
            super::protocol::validate_wire_value(&value).is_err(),
            "accepted malformed record: {value}"
        );
    }
}

#[test]
fn error_detail_is_optional_on_the_wire_and_survives_tagging() {
    use std::{
        io::{self, Write},
        sync::{Arc, Mutex},
    };
    struct Capture(Arc<Mutex<Vec<u8>>>);
    impl Write for Capture {
        fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
            self.0.lock().unwrap().extend_from_slice(bytes);
            Ok(bytes.len())
        }
        fn flush(&mut self) -> io::Result<()> {
            Ok(())
        }
    }
    use crate::macos_live_lockscreen::protocol::ErrorCode;
    let detailed = super::protocol::failure_detailed(
        ErrorCode::ValidationFailed,
        "encoded video does not contain both layers",
        super::protocol::UserDetail::new(
            "backend.detail.missing_encoded_temporal_layers",
            "The encoded video has only a base temporal layer",
        ),
    );
    assert_eq!(
        super::protocol::detail(&detailed).as_deref(),
        Some("The encoded video has only a base temporal layer")
    );
    // Tagging keeps the original code and detail; outer context does not hide them.
    let tagged = super::protocol::tag(detailed, ErrorCode::EncodingFailed);
    let wrapped = tagged.context("transaction txn-x did not commit");
    assert_eq!(super::protocol::code(&wrapped), "validation_failed");
    assert_eq!(
        super::protocol::detail(&wrapped).as_deref(),
        Some("The encoded video has only a base temporal layer")
    );
    let plain = super::protocol::failure(ErrorCode::InvalidInput, "bad input");
    assert!(super::protocol::detail(&plain).is_none());
    let io_error = anyhow::Error::from(io::Error::other("disk"));
    assert!(super::protocol::detail(&io_error).is_none());
    let mut outputs = Vec::new();
    for error in [&wrapped, &plain] {
        let bytes = Arc::new(Mutex::new(Vec::new()));
        let reporter =
            super::protocol::Reporter::with_writer(true, Box::new(Capture(bytes.clone())));
        reporter.error(error, None);
        let value: Value =
            serde_json::from_str(&String::from_utf8(bytes.lock().unwrap().clone()).unwrap())
                .unwrap();
        super::protocol::validate_wire_value(&value).unwrap();
        outputs.push(value);
    }
    assert_eq!(
        outputs[0]["detail"],
        "The encoded video has only a base temporal layer"
    );
    assert_eq!(
        outputs[0]["detail_key"],
        "backend.detail.missing_encoded_temporal_layers"
    );
    assert_eq!(outputs[0]["detail_arguments"], json!({}));
    assert_eq!(outputs[0]["code"], "validation_failed");
    assert!(
        !outputs[1].as_object().unwrap().contains_key("detail"),
        "an error without detail must not emit the key: {}",
        outputs[1]
    );
    assert!(outputs[1].get("detail_key").is_none());
    assert!(outputs[1].get("detail_arguments").is_none());
}

struct JsonCapture(std::sync::Arc<std::sync::Mutex<Vec<u8>>>);
impl std::io::Write for JsonCapture {
    fn write(&mut self, bytes: &[u8]) -> std::io::Result<usize> {
        self.0.lock().unwrap().extend_from_slice(bytes);
        Ok(bytes.len())
    }
    fn flush(&mut self) -> std::io::Result<()> {
        Ok(())
    }
}
fn json_reporter() -> (
    super::protocol::Reporter,
    std::sync::Arc<std::sync::Mutex<Vec<u8>>>,
) {
    let bytes = std::sync::Arc::new(std::sync::Mutex::new(Vec::new()));
    let reporter =
        super::protocol::Reporter::with_writer(true, Box::new(JsonCapture(bytes.clone())));
    (reporter, bytes)
}
fn json_lines(bytes: &std::sync::Arc<std::sync::Mutex<Vec<u8>>>) -> Vec<Value> {
    String::from_utf8(bytes.lock().unwrap().clone())
        .unwrap()
        .lines()
        .map(|line| serde_json::from_str(line).unwrap())
        .collect()
}
