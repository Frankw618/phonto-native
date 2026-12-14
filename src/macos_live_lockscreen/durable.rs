//! Phonto-owned encoded masters. Apple's aerial directory is a deployment
//! cache, not the authoritative copy. Readers never create or repair files.

mod maintenance;
pub(super) use maintenance::*;
mod staging;
pub(super) use staging::*;
mod retirement;
pub(super) use retirement::*;

use super::{
    install::{self, Paths, Plan},
    media, ownership, transaction,
};
use anyhow::{Context, Result, ensure};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::{
    collections::BTreeSet,
    fs::{self, File, OpenOptions},
    io::{Read, Write},
    os::unix::fs::{MetadataExt, OpenOptionsExt},
    path::{Path, PathBuf},
    sync::atomic::{AtomicU64, Ordering},
    time::{SystemTime, UNIX_EPOCH},
};
use uuid::Uuid;

pub(super) const ROOT: &str = "managed-media";
pub(super) const STAGING_ROOT: &str = "media-staging";
pub(super) const STAGING_RECORD: &str = "staging.json";
pub(super) const ASSET_KEY: &str = "phontoDurable";
const NAMES: [&str; 2] = ["video.mov", "thumbnail.png"];
static GENERATION: AtomicU64 = AtomicU64::new(0);

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub(super) struct Reference {
    version: u32,
    generation: String,
}
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
struct Identity {
    inode: u64,
    bytes: u64,
    modified: [i64; 2],
    changed: [i64; 2],
    uid: u32,
}
impl Identity {
    fn from(meta: &fs::Metadata) -> Self {
        Self {
            inode: meta.ino(),
            bytes: meta.len(),
            modified: [meta.mtime(), meta.mtime_nsec()],
            changed: [meta.ctime(), meta.ctime_nsec()],
            uid: meta.uid(),
        }
    }
}
#[derive(Debug, Clone, Serialize, Deserialize)]
struct Proof {
    identity: Identity,
    sha256: String,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
struct Record {
    version: u32,
    id: String,
    generation: String,
    files: [Proof; 2],
}
#[derive(Debug, Clone, Serialize, Deserialize)]
struct StagingRecord {
    version: u32,
    id: String,
    generation: String,
    directory: [u64; 2],
    files: std::collections::BTreeMap<String, [u64; 2]>,
}
struct Master {
    directory: PathBuf,
    record: Record,
}
impl Master {
    fn bytes(&self) -> Result<u64> {
        self.record.files[0]
            .identity
            .bytes
            .checked_add(self.record.files[1].identity.bytes)
            .context("durable media size overflow")
    }
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum MaintenanceStatus {
    Planned,
    Completed,
    Unchanged,
    Partial,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Item {
    pub id: String,
    pub name: String,
    pub action: String,
    pub bytes: u64,
    pub reason: Option<String>,
}
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct Report {
    pub plan_token: String,
    pub protect_count: usize,
    pub repair_count: usize,
    pub unavailable_count: usize,
    pub blocked_count: usize,
    pub durable_bytes: u64,
    pub items: Vec<Item>,
    pub completed_count: usize,
    #[serde(default)]
    pub failure: Option<String>,
}

fn metadata(paths: &Paths, path: &Path) -> Result<Option<Identity>> {
    paths.safe_path(path)?;
    match fs::symlink_metadata(path) {
        Ok(meta) => {
            ensure!(
                meta.is_file()
                    && meta.nlink() == 1
                    && meta.uid() == fs::metadata(&paths.home)?.uid(),
                "resource is not an exclusively owned regular file: {}",
                path.display()
            );
            Ok(Some(Identity::from(&meta)))
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Err(e) => Err(e.into()),
    }
}
fn directory(paths: &Paths, path: &Path) -> Result<bool> {
    paths.safe_path(path)?;
    match fs::symlink_metadata(path) {
        Ok(meta) => {
            ensure!(
                meta.is_dir() && meta.uid() == fs::metadata(&paths.home)?.uid(),
                "unsafe durable directory"
            );
            Ok(true)
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(false),
        Err(e) => Err(e.into()),
    }
}
fn root(paths: &Paths) -> PathBuf {
    paths.state.join(ROOT)
}
fn asset_root(paths: &Paths, id: &str) -> Result<PathBuf> {
    install::canonical_id(id)?;
    Ok(root(paths).join(id))
}
fn parse_reference(asset: &Value) -> Result<Option<Reference>> {
    asset
        .get(ASSET_KEY)
        .map(|value| {
            let reference: Reference = serde_json::from_value(value.clone())
                .context("invalid durable resource reference")?;
            ensure!(
                reference.version == 1,
                "unsupported durable resource reference"
            );
            install::canonical_id(&reference.generation)?;
            Ok(reference)
        })
        .transpose()
}
fn read_master(
    paths: &Paths,
    id: &str,
    reference: &Reference,
    verify_contents: bool,
) -> Result<Master> {
    read_master_with_cleanup(paths, id, reference, verify_contents, false)
}
fn read_master_with_cleanup(
    paths: &Paths,
    id: &str,
    reference: &Reference,
    verify_contents: bool,
    cleanup_record: bool,
) -> Result<Master> {
    let asset_dir = asset_root(paths, id)?;
    ensure!(
        directory(paths, &root(paths))? && directory(paths, &asset_dir)?,
        "durable library is missing"
    );
    let dir = asset_dir.join(&reference.generation);
    ensure!(directory(paths, &dir)?, "durable generation is missing");
    let record_path = dir.join("record.json");
    let record_identity =
        metadata(paths, &record_path)?.context("durable ownership record is missing")?;
    ensure!(
        record_identity.bytes <= 16 * 1024,
        "durable ownership record is too large"
    );
    let record: Record = serde_json::from_slice(&fs::read(&record_path)?)?;
    ensure!(
        metadata(paths, &record_path)? == Some(record_identity),
        "durable record changed while reading"
    );
    ensure!(
        record.version == 1 && record.id == id && record.generation == reference.generation,
        "durable record does not match its owner"
    );
    let names: BTreeSet<_> = fs::read_dir(&dir)?
        .map(|entry| entry.map(|entry| entry.file_name().to_string_lossy().into_owned()))
        .collect::<std::io::Result<_>>()?;
    let mut expected: BTreeSet<String> = [NAMES[0], NAMES[1], "record.json"]
        .into_iter()
        .map(str::to_owned)
        .collect();
    if cleanup_record && dir.join("cleanup.json").exists() {
        expected.insert("cleanup.json".into());
    }
    let mut with_marker = expected.clone();
    with_marker.insert(STAGING_RECORD.into());
    ensure!(
        names == expected || names == with_marker,
        "unrecognized files in durable generation"
    );
    if names.contains(STAGING_RECORD) {
        let marker = inspect_staging(paths, &dir, cleanup_record)?;
        ensure!(
            marker.id == id && marker.generation == reference.generation,
            "durable staging proof has another owner"
        );
    }
    for (i, name) in NAMES.iter().enumerate() {
        let proof = &record.files[i];
        ensure!(
            proof.sha256.len() == 64 && proof.sha256.bytes().all(|b| b.is_ascii_hexdigit()),
            "invalid durable content digest"
        );
        ensure!(
            metadata(paths, &dir.join(name))?.as_ref() == Some(&proof.identity),
            "durable resource identity changed"
        );
        if verify_contents {
            ensure!(
                digest(paths, &dir.join(name))? == proof.sha256,
                "durable resource content changed"
            );
        }
    }
    Ok(Master {
        directory: dir,
        record,
    })
}

pub(super) fn generation_referenced(paths: &Paths, id: &str, generation: &str) -> Result<bool> {
    install::canonical_id(id)?;
    install::canonical_id(generation)?;
    let value = match super::catalog::read(&paths.manifest) {
        Ok(bytes) => {
            let value = super::catalog::parse(&bytes)?;
            install::validate_catalog(&value)?;
            value
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => json!({"assets":[],"categories":[]}),
        Err(e) => return Err(e.into()),
    };
    let dir = asset_root(paths, id)?.join(generation);
    let targets = NAMES.map(|name| dir.join(name));
    if install::ensure_catalog_unreferenced(&value, &targets, &[generation]).is_err() {
        return Ok(true);
    }
    if !value["assets"]
        .as_array()
        .unwrap()
        .iter()
        .any(|a| a["id"].as_str() == Some(id))
    {
        super::selection::ensure_not_selected(&paths.selection, id)?;
        install::ensure_orphan_resources_unreferenced(&value, id, paths)?;
    }
    transaction::durable_generation_referenced(paths, generation)
}
pub(super) fn validate_unused_generation(paths: &Paths, id: &str, generation: &str) -> Result<()> {
    ensure!(
        !generation_referenced(paths, id, generation)?,
        "durable generation remains referenced by catalog or transaction recovery"
    );
    read_master_with_cleanup(
        paths,
        id,
        &Reference {
            version: 1,
            generation: generation.into(),
        },
        true,
        true,
    )?;
    Ok(())
}
pub(super) fn list_info(
    paths: &Paths,
    resource_checks: &install::LibraryResourceChecks<'_>,
    asset: &Value,
    safe: bool,
    ownership_changed: bool,
) -> (String, bool, u64) {
    let inspected = (|| -> Result<(String, bool, u64)> {
        ensure!(safe && !ownership_changed, "managed resources are unsafe");
        let id = asset["id"].as_str().context("missing id")?;
        let missing = paths
            .resources(id)
            .iter()
            .map(|p| metadata(paths, p))
            .collect::<Result<Vec<_>>>()?
            .iter()
            .any(Option::is_none);
        let masters = inspect_masters(paths, id, false)?;
        let total = masters.iter().try_fold(0_u64, |n, master| {
            n.checked_add(master.bytes()?)
                .context("durable total overflow")
        })?;
        install::ensure_exclusive_owned(asset, id, paths)?;
        resource_checks.ensure_unshared(id)?;
        let Some(reference) = parse_reference(asset)? else {
            return Ok((
                if missing {
                    "unavailable"
                } else {
                    "unprotected"
                }
                .into(),
                false,
                total,
            ));
        };
        let master = masters
            .iter()
            .find(|master| master.record.generation == reference.generation)
            .context("referenced durable generation is missing")?;
        Ok(("protected".into(), missing, total.max(master.bytes()?)))
    })();
    inspected.unwrap_or_else(|_| ("unsafe".into(), false, 0))
}

fn catalog(paths: &Paths) -> Result<(Vec<u8>, Value)> {
    paths.check()?;
    let bytes = super::catalog::read(&paths.manifest)?;
    let value = super::catalog::parse(&bytes)?;
    install::validate_catalog(&value)?;
    Ok((bytes, value))
}
pub(super) fn validate_protection_change(
    paths: &Paths,
    id: &str,
    before: &[u8],
    after: &[u8],
) -> Result<()> {
    let before: Value = super::catalog::parse(before)?;
    let mut after: Value = super::catalog::parse(after)?;
    install::validate_catalog(&before)?;
    install::validate_catalog(&after)?;
    let old = before["assets"]
        .as_array()
        .unwrap()
        .iter()
        .find(|a| a["id"].as_str() == Some(id))
        .context("protection target absent")?;
    install::ensure_exclusive_owned(old, id, paths)?;
    ensure!(
        parse_reference(old)?.is_none(),
        "existing durable reference cannot be silently replaced"
    );
    let new = after["assets"]
        .as_array_mut()
        .unwrap()
        .iter_mut()
        .find(|a| a["id"].as_str() == Some(id))
        .context("protection target absent")?;
    ensure!(
        parse_reference(new)?.is_some(),
        "new durable reference missing"
    );
    new.as_object_mut().unwrap().remove(ASSET_KEY);
    ensure!(before == after, "protection changes unrelated catalog data");
    Ok(())
}
pub(super) fn validate_repair(paths: &Paths, id: &str, before: &[u8], after: &[u8]) -> Result<()> {
    ensure!(
        before == after,
        "resource repair must preserve the exact catalog"
    );
    let value: Value = super::catalog::parse(before)?;
    install::validate_catalog(&value)?;
    let asset = value["assets"]
        .as_array()
        .unwrap()
        .iter()
        .find(|a| a["id"].as_str() == Some(id))
        .context("repair target absent")?;
    install::ensure_exclusive_owned(asset, id, paths)?;
    install::ensure_resources_unshared(&value, &[id.to_owned()], paths)?;
    ensure!(
        parse_reference(asset)?.is_some(),
        "repair has no durable master"
    );
    Ok(())
}

pub(super) fn verify_cached_generation(
    paths: &Paths,
    id: &str,
    catalog_bytes: &[u8],
) -> Result<()> {
    let value: Value = super::catalog::parse(catalog_bytes)?;
    let asset = value["assets"]
        .as_array()
        .context("missing assets")?
        .iter()
        .find(|a| a["id"].as_str() == Some(id))
        .context("protected asset absent")?;
    let reference = parse_reference(asset)?.context("durable reference absent")?;
    let master = read_master(paths, id, &reference, true)?;
    for (i, resource) in paths.resources(id).iter().enumerate() {
        ensure!(
            digest(paths, resource)? == master.record.files[i].sha256,
            "managed resources changed during protection"
        );
    }
    Ok(())
}

/// All generations are immutable and identity-bound, including generations
/// left by a staged import that never reached the catalog commit.
fn inspect_masters(paths: &Paths, id: &str, verify_contents: bool) -> Result<Vec<Master>> {
    let parent = asset_root(paths, id)?;
    if !directory(paths, &parent)? {
        return Ok(Vec::new());
    }
    let mut result = Vec::new();
    for entry in fs::read_dir(parent)? {
        let name = entry?
            .file_name()
            .to_str()
            .context("invalid durable generation name")?
            .to_owned();
        install::canonical_id(&name)?;
        let reference = Reference {
            version: 1,
            generation: name,
        };
        let master = read_master(paths, id, &reference, verify_contents)?;
        result.push(master);
    }
    Ok(result)
}
#[derive(Debug, Clone, Serialize, Deserialize)]
struct GenerationSnapshot {
    directory: [u64; 2],
    record_identity: Identity,
    record: Record,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    staging_identity: Option<Identity>,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub(super) struct Snapshot {
    directory: [u64; 2],
    generations: std::collections::BTreeMap<String, GenerationSnapshot>,
}
impl Snapshot {
    pub(super) fn includes(&self, generation: &str) -> bool {
        self.generations.contains_key(generation)
    }
    pub(super) fn bytes(&self) -> Result<u64> {
        self.generations
            .values()
            .flat_map(|g| &g.record.files)
            .try_fold(0_u64, |n, f| {
                n.checked_add(f.identity.bytes)
                    .context("durable size overflow")
            })
    }
    pub(super) fn remaining_bytes(&self, paths: &Paths, id: &str) -> Result<u64> {
        self.remaining_except(paths, id, None)
    }
    fn remaining_except(&self, paths: &Paths, id: &str, keep: Option<&str>) -> Result<u64> {
        let parent = asset_root(paths, id)?;
        let mut bytes = 0_u64;
        if !directory(paths, &parent)? {
            return Ok(0);
        }
        ensure!(
            directory_identity(&parent)? == self.directory,
            "durable directory changed during cleanup"
        );
        for (generation, saved) in &self.generations {
            if keep == Some(generation.as_str()) {
                continue;
            }
            let dir = parent.join(generation);
            if !directory(paths, &dir)? {
                continue;
            }
            ensure!(
                directory_identity(&dir)? == saved.directory,
                "durable generation changed during cleanup"
            );
            for (i, name) in NAMES.iter().enumerate() {
                if let Some(identity) = metadata(paths, &dir.join(name))? {
                    ensure!(
                        identity == saved.record.files[i].identity,
                        "durable file changed during cleanup"
                    );
                    bytes = bytes
                        .checked_add(identity.bytes)
                        .context("durable size overflow")?;
                }
            }
        }
        Ok(bytes)
    }
}
fn directory_identity(path: &Path) -> Result<[u64; 2]> {
    let m = fs::symlink_metadata(path)?;
    Ok([m.ino(), u64::from(m.uid())])
}
pub(super) fn snapshot(paths: &Paths, id: &str) -> Result<Option<Snapshot>> {
    snapshot_masters(paths, id, &inspect_masters(paths, id, true)?)
}

fn snapshot_masters(paths: &Paths, id: &str, masters: &[Master]) -> Result<Option<Snapshot>> {
    let parent = asset_root(paths, id)?;
    if !directory(paths, &parent)? {
        return Ok(None);
    }
    let mut generations = std::collections::BTreeMap::new();
    for master in masters {
        generations.insert(
            master.record.generation.clone(),
            GenerationSnapshot {
                directory: directory_identity(&master.directory)?,
                record_identity: metadata(paths, &master.directory.join("record.json"))?
                    .context("durable record missing")?,
                record: master.record.clone(),
                staging_identity: metadata(paths, &master.directory.join(STAGING_RECORD))?,
            },
        );
    }
    Ok(Some(Snapshot {
        directory: directory_identity(&parent)?,
        generations,
    }))
}
pub(super) fn inventory(paths: &Paths) -> Result<std::collections::BTreeMap<String, Snapshot>> {
    let mut result = std::collections::BTreeMap::new();
    if !directory(paths, &root(paths))? {
        return Ok(result);
    }
    for entry in fs::read_dir(root(paths))? {
        let id = entry?
            .file_name()
            .to_str()
            .context("invalid durable owner name")?
            .to_owned();
        result.insert(
            id.clone(),
            snapshot(paths, &id)?.context("durable owner disappeared")?,
        );
    }
    Ok(result)
}

// CommonCrypto is part of macOS. No external command or downloaded dependency
// is needed; the context layout is the public CommonDigest.h CC_SHA256_CTX.
#[repr(C)]
struct SHA256Context {
    count: [u32; 2],
    hash: [u32; 8],
    buffer: [u32; 16],
}
#[link(name = "System")]
unsafe extern "C" {
    fn CC_SHA256_Init(ctx: *mut SHA256Context) -> i32;
    fn CC_SHA256_Update(ctx: *mut SHA256Context, data: *const std::ffi::c_void, len: u32) -> i32;
    fn CC_SHA256_Final(output: *mut u8, ctx: *mut SHA256Context) -> i32;
}
#[cfg(test)]
thread_local! {
    pub(super) static VIDEO_DIGEST_COUNT: std::cell::Cell<usize> = const {std::cell::Cell::new(0)};
}
fn digest(paths: &Paths, path: &Path) -> Result<String> {
    #[cfg(test)]
    if path.extension().is_some_and(|ext| ext == "mov") {
        VIDEO_DIGEST_COUNT.set(VIDEO_DIGEST_COUNT.get() + 1);
    }
    let before = metadata(paths, path)?.context("resource disappeared before hashing")?;
    let mut file = OpenOptions::new()
        .read(true)
        .custom_flags(0x100)
        .open(path)?; // O_NOFOLLOW
    ensure!(
        Identity::from(&file.metadata()?) == before,
        "resource changed before hashing"
    );
    let mut hash = Digest::new()?;
    let mut block = [0_u8; 65536];
    loop {
        let length = file.read(&mut block)?;
        if length == 0 {
            break;
        }
        hash.update(&block[..length])?;
    }
    ensure!(
        Identity::from(&file.metadata()?) == before && metadata(paths, path)? == Some(before),
        "resource changed while hashing"
    );
    hash.finish()
}

struct Digest(SHA256Context);
impl Digest {
    fn new() -> Result<Self> {
        let mut value = Self(SHA256Context {
            count: [0; 2],
            hash: [0; 8],
            buffer: [0; 16],
        });
        ensure!(
            unsafe { CC_SHA256_Init(&mut value.0) } == 1,
            "SHA-256 initialization failed"
        );
        Ok(value)
    }
    fn update(&mut self, bytes: &[u8]) -> Result<()> {
        let length = u32::try_from(bytes.len()).context("SHA-256 chunk is too large")?;
        ensure!(
            unsafe { CC_SHA256_Update(&mut self.0, bytes.as_ptr().cast(), length) } == 1,
            "SHA-256 update failed"
        );
        Ok(())
    }
    fn finish(mut self) -> Result<String> {
        let mut result = [0_u8; 32];
        ensure!(
            unsafe { CC_SHA256_Final(result.as_mut_ptr(), &mut self.0) } == 1,
            "SHA-256 finalization failed"
        );
        Ok(result.iter().map(|b| format!("{b:02x}")).collect())
    }
}
#[cfg(test)]
mod digest_tests {
    use super::*;
    #[test]
    fn commoncrypto_sha256_matches_published_abc_vector() {
        let temp = tempfile::tempdir().unwrap();
        let paths = Paths::new(temp.path().to_path_buf());
        let file = temp.path().join("fixture");
        fs::write(&file, b"abc").unwrap();
        assert_eq!(
            digest(&paths, &file).unwrap(),
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        );
    }
    #[test]
    fn detached_replacement_handle_is_rejected_even_when_path_was_restored() {
        let temp = tempfile::tempdir().unwrap();
        let paths = Paths::new(temp.path().to_path_buf());
        let target = temp.path().join("record.json");
        fs::write(&target, b"").unwrap();
        let claim = directory_identity(&target).unwrap();
        let original = temp.path().join("original");
        fs::rename(&target, &original).unwrap();
        fs::write(&target, b"").unwrap();
        let foreign = OpenOptions::new().write(true).open(&target).unwrap();
        fs::remove_file(&target).unwrap();
        fs::rename(&original, &target).unwrap();
        assert_eq!(directory_identity(&target).unwrap(), claim);
        assert!(verify_staging_handle(&paths, &target, &foreign, claim).is_err());
        assert_eq!(fs::read(&target).unwrap(), b"");
    }
}
