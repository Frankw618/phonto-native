//! Identity-bound creation, verification and publication of new protected copies.
use super::*;
use crate::macos_live_lockscreen::catalog;

fn new_reference() -> Reference {
    let value = format!(
        "{}:{}:{}",
        std::process::id(),
        SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap_or_default()
            .as_nanos(),
        GENERATION.fetch_add(1, Ordering::Relaxed)
    );
    Reference {
        version: 1,
        generation: Uuid::new_v5(&Uuid::NAMESPACE_OID, value.as_bytes())
            .to_string()
            .to_uppercase(),
    }
}
pub(in crate::macos_live_lockscreen) fn prepare_import(plan: &mut Plan) -> Result<Reference> {
    let reference = new_reference();
    let mut after: Value = catalog::parse(&plan.after)?;
    let asset = after["assets"]
        .as_array_mut()
        .context("missing assets")?
        .iter_mut()
        .find(|a| a["id"].as_str() == Some(&plan.id))
        .context("missing imported asset")?;
    asset[ASSET_KEY] = serde_json::to_value(&reference)?;
    plan.after = serde_json::to_vec_pretty(&after)?;
    Ok(reference)
}

/// Publish an immutable complete generation before the catalog may reference it.
/// A failed import can leave an unreferenced, ownership-proven generation, but
/// that generation can never recreate an absent catalog entry.
pub(in crate::macos_live_lockscreen) fn publish(
    paths: &Paths,
    id: &str,
    reference: &Reference,
    source: &[PathBuf; 2],
) -> Result<()> {
    publish_checked(paths, id, reference, source, |_, _| Ok(()))
}
pub(in crate::macos_live_lockscreen) fn publish_checked<F>(
    paths: &Paths,
    id: &str,
    reference: &Reference,
    source: &[PathBuf; 2],
    mut checkpoint: F,
) -> Result<()>
where
    F: FnMut(&str, u64) -> Result<()>,
{
    let before = source
        .iter()
        .map(|p| metadata(paths, p)?.context("source resource missing"))
        .collect::<Result<Vec<_>>>()?;
    media::verify_mov(&source[0])?;
    media::verify_png(&source[1])?;
    let parent = asset_root(paths, id)?;
    directory(paths, &root(paths))?;
    directory(paths, &parent)?;
    transaction::private_directories(&parent)?;
    transaction::sync_parent(&parent)?;
    transaction::sync_parent(&root(paths))?;
    let target = parent.join(&reference.generation);
    ensure!(
        !directory(paths, &target)?,
        "durable generation already exists"
    );
    let staging_root = paths.state.join(STAGING_ROOT);
    directory(paths, &staging_root)?;
    transaction::private_directories(&staging_root)?;
    transaction::sync_parent(&staging_root)?;
    let staged = staging_root.join(format!("stage-{}", reference.generation));
    use std::os::unix::fs::DirBuilderExt;
    fs::DirBuilder::new().mode(0o700).create(&staged)?;
    let mut files = std::collections::BTreeMap::new();
    for name in [NAMES[0], NAMES[1], "record.json"] {
        let file = OpenOptions::new()
            .read(true)
            .write(true)
            .create_new(true)
            .open(staged.join(name))?;
        file.sync_all()?;
        let meta = file.metadata()?;
        files.insert(name.to_owned(), [meta.ino(), u64::from(meta.uid())]);
    }
    let marker = StagingRecord {
        version: 1,
        id: id.into(),
        generation: reference.generation.clone(),
        directory: directory_identity(&staged)?,
        files,
    };
    transaction::atomic_bytes(&staged.join(STAGING_RECORD), &serde_json::to_vec(&marker)?)?;
    File::open(&staged)?.sync_all()?;
    transaction::sync_parent(&staged)?;
    // Ownership is durable before the first media byte is copied. No TempDir
    // destructor can erase the evidence of a killed copy operation.
    inspect_staging(paths, &staged, false)?;
    checkpoint("prepared", 0)?;
    let mut proofs = Vec::new();
    for (i, name) in NAMES.iter().enumerate() {
        let output = staged.join(name);
        let mut input = OpenOptions::new()
            .read(true)
            .custom_flags(0x100)
            .open(&source[i])?;
        let mut target = OpenOptions::new()
            .write(true)
            .custom_flags(0x100)
            .open(&output)?;
        ensure!(
            Identity::from(&input.metadata()?) == before[i],
            "source file changed before its copy handle was opened"
        );
        verify_staging_handle(paths, &output, &target, marker.files[*name])?;
        let mut block = [0_u8; 65536];
        let mut copied = 0_u64;
        let mut source_digest = Digest::new()?;
        loop {
            let read = input.read(&mut block)?;
            if read == 0 {
                break;
            }
            target.write_all(&block[..read])?;
            source_digest.update(&block[..read])?;
            copied += read as u64;
            checkpoint(name, copied)?;
        }
        target.sync_all()?;
        let hash = digest(paths, &output)?;
        ensure!(
            Identity::from(&input.metadata()?) == before[i]
                && metadata(paths, &source[i])?.as_ref() == Some(&before[i]),
            "source resource changed while copying"
        );
        ensure!(
            hash == source_digest.finish()?,
            "durable copy does not match encoded resource"
        );
        proofs.push(Proof {
            identity: metadata(paths, &output)?.context("durable copy missing")?,
            sha256: hash,
        });
    }
    ensure!(
        source
            .iter()
            .map(|p| metadata(paths, p))
            .collect::<Result<Vec<_>>>()?
            == before.into_iter().map(Some).collect::<Vec<_>>(),
        "source resources changed during protection"
    );
    let record = Record {
        version: 1,
        id: id.to_owned(),
        generation: reference.generation.clone(),
        files: proofs
            .try_into()
            .map_err(|_| anyhow::anyhow!("invalid durable pair"))?,
    };
    let mut record_file = OpenOptions::new()
        .write(true)
        .custom_flags(0x100)
        .open(staged.join("record.json"))?;
    verify_staging_handle(
        paths,
        &staged.join("record.json"),
        &record_file,
        marker.files["record.json"],
    )?;
    record_file.write_all(&serde_json::to_vec_pretty(&record)?)?;
    record_file.sync_all()?;
    inspect_staging(paths, &staged, false)?;
    File::open(&staged)?.sync_all()?;
    checkpoint("complete", 0)?;
    // The generation name is fresh and validated; another entry is never replaced.
    transaction::rename_exclusive(&staged, &target)?;
    transaction::sync_parent(&staged)?;
    transaction::sync_parent(&target)?;
    read_master(paths, id, reference, false)?;
    Ok(())
}

pub(super) fn verify_staging_handle(
    paths: &Paths,
    path: &Path,
    file: &File,
    claim: [u64; 2],
) -> Result<()> {
    let handle = file.metadata()?;
    ensure!(
        handle.is_file()
            && handle.nlink() == 1
            && handle.len() == 0
            && [handle.ino(), u64::from(handle.uid())] == claim
            && metadata(paths, path)?.as_ref() == Some(&Identity::from(&handle)),
        "opened staging handle does not match its empty owned file"
    );
    Ok(())
}

pub(super) fn inspect_staging(
    paths: &Paths,
    path: &Path,
    cleanup_record: bool,
) -> Result<StagingRecord> {
    ensure!(
        directory(paths, path)?,
        "durable staging directory is absent"
    );
    let marker_path = path.join(STAGING_RECORD);
    let identity = metadata(paths, &marker_path)?
        .context("durable staging has no ownership marker; retained for inspection")?;
    ensure!(
        identity.bytes <= 16 * 1024,
        "durable staging marker is too large"
    );
    let marker: StagingRecord = serde_json::from_slice(&fs::read(&marker_path)?)?;
    ensure!(
        metadata(paths, &marker_path)? == Some(identity),
        "durable staging marker changed while reading"
    );
    ensure!(
        marker.version == 1 && marker.directory == directory_identity(path)?,
        "durable staging directory identity changed"
    );
    install::canonical_id(&marker.id)?;
    install::canonical_id(&marker.generation)?;
    let expected: BTreeSet<String> = [NAMES[0], NAMES[1], "record.json"]
        .into_iter()
        .map(str::to_owned)
        .collect();
    ensure!(
        marker.files.keys().cloned().collect::<BTreeSet<_>>() == expected,
        "invalid durable staging file claims"
    );
    let mut expected = expected;
    expected.insert(STAGING_RECORD.into());
    if cleanup_record && path.join("cleanup.json").exists() {
        expected.insert("cleanup.json".into());
    }
    let observed = fs::read_dir(path)?
        .map(|e| e.map(|e| e.file_name().to_string_lossy().into_owned()))
        .collect::<std::io::Result<BTreeSet<_>>>()?;
    ensure!(
        observed == expected,
        "unknown or missing file in durable staging"
    );
    for (name, claim) in &marker.files {
        metadata(paths, &path.join(name))?.context("owned staging file is absent")?;
        ensure!(
            directory_identity(&path.join(name))? == *claim,
            "staged file was replaced; retained for inspection"
        );
    }
    Ok(marker)
}
pub(in crate::macos_live_lockscreen) fn validate_staging(
    paths: &Paths,
    path: &Path,
    id: &str,
) -> Result<String> {
    let marker = inspect_staging(paths, path, true)?;
    ensure!(
        id == format!("stage-{}", marker.generation),
        "durable staging name does not match its ownership marker"
    );
    Ok(marker.id)
}

/// A hint narrows which staging entries a wallpaper deletion should inspect;
/// it never authorizes removal. Destructive callers must still validate all
/// ownership claims and identities through validate_staging/cleanup records.
pub(in crate::macos_live_lockscreen) fn staging_owner_hint(
    paths: &Paths,
    path: &Path,
) -> Option<String> {
    let marker = path.join(STAGING_RECORD);
    let identity = metadata(paths, &marker).ok()??;
    if identity.bytes > 16 * 1024 {
        return None;
    }
    let value: Value = serde_json::from_slice(&fs::read(&marker).ok()?).ok()?;
    if metadata(paths, &marker).ok()? != Some(identity) {
        return None;
    }
    let id = value["id"].as_str()?;
    install::canonical_id(id).ok()?;
    Some(id.into())
}
