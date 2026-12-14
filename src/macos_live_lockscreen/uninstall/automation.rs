//! Automation state admission, snapshots and protected teardown.
use super::*;

const AUTOMATION_FILES: &[&str] = &[
    "rules.json",
    "runtime.json",
    "rules.lock",
    "runtime.lock",
    "agent.lock",
    "agent-session.json",
    "control-stop.json",
    "control-stopped.json",
    "service-state.json",
    "manual.lock",
    "manual-request.json",
    "manual-ready.json",
    "manual-completed.json",
];

fn known_automation_file(name: &str) -> bool {
    if AUTOMATION_FILES.contains(&name) {
        return true;
    }
    [".rules.json.", ".runtime.json."].iter().any(|prefix| {
        name.strip_prefix(prefix)
            .and_then(|value| value.strip_suffix(".tmp"))
            .is_some_and(|value| {
                Uuid::parse_str(value)
                    .is_ok_and(|id| id.hyphenated().to_string().eq_ignore_ascii_case(value))
            })
    })
}

pub(super) fn automation_rules_record(name: &str) -> bool {
    name == "rules.json" || (name.starts_with(".rules.json.") && known_automation_file(name))
}

pub(super) fn automation_runtime_record(name: &str) -> bool {
    name == "runtime.json" || (name.starts_with(".runtime.json.") && known_automation_file(name))
}

/// The GUI must stop/drain/unregister the service first. These durable records
/// are additional fail-closed evidence, not a substitute for SMAppService status.
pub(super) fn automation_snapshot(paths: &Paths) -> Result<AutomationSnapshot> {
    let root = paths.state.join("automation");
    paths.safe_path(&root)?;
    if !root.try_exists()? {
        return Ok(AutomationSnapshot::default());
    }
    let meta = fs::symlink_metadata(&root)?;
    ensure!(
        meta.is_dir()
            && !meta.file_type().is_symlink()
            && meta.uid() == fs::metadata(&paths.home)?.uid(),
        "unsafe automation directory"
    );
    let mut snapshot = AutomationSnapshot {
        directory_identity: Some([meta.dev(), meta.ino()]),
        files: BTreeMap::new(),
    };
    let mut records = BTreeMap::new();
    let mut held_locks = Vec::new();
    for entry in fs::read_dir(&root)? {
        let entry = entry?;
        let name = entry
            .file_name()
            .to_str()
            .context("non-UTF-8 automation filename")?
            .to_owned();
        ensure!(
            known_automation_file(&name),
            "unknown automation file retained: {name}"
        );
        paths.safe_path(&entry.path())?;
        let metadata = fs::symlink_metadata(entry.path())?;
        ensure!(
            metadata.is_file()
                && metadata.nlink() == 1
                && metadata.uid() == meta.uid()
                && metadata.len()
                    <= if automation_rules_record(&name) {
                        4 * 1024 * 1024
                    } else {
                        1024 * 1024
                    },
            "unsafe automation file: {name}"
        );
        if name.ends_with(".lock") {
            let lock = fs::OpenOptions::new()
                .read(true)
                .write(true)
                .open(entry.path())?;
            lock.try_lock()
                .context("an automation process is still using its state")?;
            held_locks.push(lock);
        }
        let stamp = snapshot_file(&entry.path())?;
        ensure!(
            !stamp.is_null(),
            "automation file disappeared during inspection"
        );
        if name.ends_with(".json") || name.ends_with(".tmp") {
            let value: Value = serde_json::from_slice(&fs::read(entry.path())?)?;
            ensure!(
                value["version"].as_u64() == Some(1)
                    || (automation_rules_record(&name)
                        && matches!(value["version"].as_u64(), Some(2..=6)))
                    || (automation_runtime_record(&name)
                        && matches!(value["version"].as_u64(), Some(2..=4)))
                    || (name == "manual-request.json"
                        && value["version"].as_u64() == Some(2)
                        && matches!(
                            value["purpose"].as_str(),
                            Some("locationAuthorization" | "libraryMutation")
                        )),
                "unsupported automation record: {name}"
            );
            records.insert(name.clone(), value);
        }
        snapshot.files.insert(name, stamp);
    }
    if let Some(rules) = records.get("rules.json") {
        ensure!(
            rules["globalEnabled"].as_bool() == Some(false),
            "disable automatic wallpaper switching before uninstalling"
        );
    }
    if let Some(service) = records.get("service-state.json") {
        ensure!(
            service["registered"].as_bool() == Some(false),
            "unregister automatic wallpaper switching before uninstalling"
        );
    }
    if let Some(session) = records.get("agent-session.json") {
        // The GUI's unregister path also handles an already-dead agent, which
        // cannot acknowledge a fresh request. Its released single-instance lock
        // and a durable stop barrier are then required alongside registration.
        ensure!(
            records
                .get("service-state.json")
                .is_some_and(|v| v["registered"].as_bool() == Some(false))
                && records
                    .get("control-stop.json")
                    .is_some_and(|v| v["requestID"].as_str().is_some_and(|v| !v.is_empty()))
                && snapshot.files.contains_key("agent.lock")
                && session["instanceID"]
                    .as_str()
                    .is_some_and(|v| !v.is_empty()),
            "automation has not completed its stop and unregister workflow"
        );
    }
    Ok(snapshot)
}

pub(super) fn check_automation_snapshot(
    paths: &Paths,
    expected: &AutomationSnapshot,
    allow_missing: bool,
) -> Result<Vec<fs::File>> {
    check_automation_snapshot_admitted(paths, expected, allow_missing, None)
}

pub(super) fn check_automation_snapshot_admitted(
    paths: &Paths,
    expected: &AutomationSnapshot,
    allow_missing: bool,
    rules_guard: Option<&fs::File>,
) -> Result<Vec<fs::File>> {
    check_automation_files(paths, expected, allow_missing)?;
    let mut held_locks = Vec::new();
    for (name, identity) in &expected.files {
        if !name.ends_with(".lock") {
            continue;
        }
        let path = paths.state.join("automation").join(name);
        paths.safe_path(&path)?;
        if !path.try_exists()? && allow_missing {
            continue;
        }
        if name == "rules.lock"
            && let Some(guard) = rules_guard
        {
            let held = guard.metadata()?;
            let live = snapshot_file(&path)?;
            ensure!(
                live[0].as_u64() == Some(held.dev()) && live[1].as_u64() == Some(held.ino()),
                "held automation admission lease was replaced"
            );
            continue;
        }
        let lock = fs::OpenOptions::new().read(true).write(true).open(&path)?;
        lock.try_lock()
            .context("an automation process is still using its state")?;
        let metadata = lock.metadata()?;
        let live = snapshot_file(&path)?;
        ensure!(
            live[0].as_u64() == Some(metadata.dev())
                && live[1].as_u64() == Some(metadata.ino())
                && same_file_identity(identity, &live),
            "automation lease changed during inspection"
        );
        held_locks.push(lock);
    }
    check_automation_files(paths, expected, allow_missing)?;
    Ok(held_locks)
}

/// Admission shares the GUI rules lease. Once held, no manager may save rules
/// or register an agent until the durable maintenance marker takes over. Only
/// execution creates missing administrative nodes; preview remains read-only.
pub(super) fn acquire_automation_admission(
    paths: &Paths,
    expected: &mut AutomationSnapshot,
) -> Result<fs::File> {
    let root = paths.state.join("automation");
    paths.safe_path(&root)?;
    if expected.directory_identity.is_none() {
        fs::create_dir(&root).context("automation state appeared after the uninstall preview")?;
        transaction::sync_parent(&root)?;
        let meta = fs::symlink_metadata(&root)?;
        expected.directory_identity = Some([meta.dev(), meta.ino()]);
    }
    let path = root.join("rules.lock");
    paths.safe_path(&path)?;
    let creating = !expected.files.contains_key("rules.lock");
    let lock = fs::OpenOptions::new()
        .read(true)
        .write(true)
        .create_new(creating)
        .mode(0o600)
        .custom_flags(0x100)
        .open(&path)?;
    lock.try_lock()
        .context("another manager is changing automatic switching")?;
    if creating {
        lock.sync_all()?;
        transaction::sync_parent(&path)?;
        expected
            .files
            .insert("rules.lock".into(), snapshot_file(&path)?);
    }
    check_automation_files(paths, expected, false)?;
    let meta = lock.metadata()?;
    let current = snapshot_file(&path)?;
    ensure!(
        current[0].as_u64() == Some(meta.dev()) && current[1].as_u64() == Some(meta.ino()),
        "automation admission lease changed while opening"
    );
    Ok(lock)
}

fn check_automation_files(
    paths: &Paths,
    expected: &AutomationSnapshot,
    allow_missing: bool,
) -> Result<()> {
    ensure!(
        expected
            .files
            .keys()
            .all(|name| known_automation_file(name)),
        "unsafe filename in automation cleanup evidence"
    );
    let root = paths.state.join("automation");
    paths.safe_path(&root)?;
    if !root.try_exists()? {
        ensure!(
            allow_missing || expected.directory_identity.is_none(),
            "automation state disappeared after preview"
        );
        return Ok(());
    }
    let identity = expected
        .directory_identity
        .context("automation state appeared after preview")?;
    ensure!(
        same_directory_identity(identity, &fs::symlink_metadata(&root)?),
        "automation directory was replaced"
    );
    let mut remaining = expected.files.clone();
    for entry in fs::read_dir(&root)? {
        let entry = entry?;
        paths.safe_path(&entry.path())?;
        let name = entry
            .file_name()
            .to_str()
            .context("invalid automation filename")?
            .to_owned();
        ensure!(
            known_automation_file(&name),
            "unknown automation file retained"
        );
        let original = remaining
            .remove(&name)
            .context("automation file appeared after preview")?;
        ensure!(
            same_file_identity(&original, &snapshot_file(&entry.path())?),
            "automation file changed after preview"
        );
    }
    ensure!(
        allow_missing || remaining.is_empty(),
        "automation file disappeared after preview"
    );
    Ok(())
}

pub(super) fn remove_automation_snapshot(
    paths: &Paths,
    expected: &AutomationSnapshot,
) -> Result<()> {
    let _locks = check_automation_snapshot(paths, expected, true)?;
    let root = paths.state.join("automation");
    if !root.try_exists()? {
        return Ok(());
    }
    // Keep leases held and present while removing records; a fresh manual
    // selection must not enter through a lease that was unlinked first.
    let mut names: Vec<_> = expected.files.keys().collect();
    names.sort_by_key(|name| name.ends_with(".lock"));
    for name in names {
        check_automation_files(paths, expected, true)?;
        safe_remove(paths, &root.join(name))?;
    }
    check_automation_files(paths, expected, true)?;
    safe_remove_dir(paths, &root)
}
