//! Small durable ownership receipts survive disposal of transaction media.
//! Receipts contain managed IDs and file identities, never original paths.
use super::{install, transaction};
use anyhow::{Context, Result, ensure};
use serde::{Deserialize, Serialize};
use std::{collections::BTreeMap, fs, os::unix::fs::MetadataExt, path::Path};

pub(super) const FILE: &str = "ownership.json";

#[derive(Clone, Debug, Serialize, Deserialize)]
pub(super) struct Stamp {
    /// Recorded for diagnostics only and never compared: macOS numbers
    /// `st_dev` per boot from the mount order (XNU `vfs_getnewfsid`), so an OS
    /// update or a different mount sequence renumbers it without touching any
    /// file.
    device: u64,
    inode: u64,
    length: u64,
    modified: [i64; 2],
    changed: [i64; 2],
}
impl Stamp {
    /// Same file as far as userland can tell: inode, length, mtime, and ctime.
    /// A restore or migration gets a new inode; an in-place edit gets a new
    /// ctime even when its mtime is put back. `device` is deliberately excluded.
    pub(super) fn same_file(&self, other: &Self) -> bool {
        self.inode == other.inode
            && self.length == other.length
            && self.modified == other.modified
            && self.changed == other.changed
    }
}

/// Both absent, or both present and the same file.
pub(super) fn same_stamp(left: &Option<Stamp>, right: &Option<Stamp>) -> bool {
    match (left, right) {
        (None, None) => true,
        (Some(left), Some(right)) => left.same_file(right),
        _ => false,
    }
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub(super) struct Receipt {
    pub files: [Option<Stamp>; 2],
}
impl Receipt {
    /// Slot-by-slot identity of both managed files, ignoring device numbers.
    pub(super) fn same_identity(&self, other: &Self) -> bool {
        self.files
            .iter()
            .zip(&other.files)
            .all(|(left, right)| same_stamp(left, right))
    }
    /// Logical lengths only: the wire never carries inode or timestamp details.
    pub(super) fn evidence(&self) -> super::protocol::OwnershipEvidence {
        super::protocol::OwnershipEvidence {
            video_bytes: self.files[0].as_ref().map(|stamp| stamp.length),
            thumbnail_bytes: self.files[1].as_ref().map(|stamp| stamp.length),
        }
    }
}

/// A read-only adoption preview. Its token binds a later confirmation to the
/// exact catalog entry, current file identities, and recorded receipt.
pub(super) struct AdoptionPlan {
    pub id: String,
    pub current: Receipt,
    pub recorded: Option<Receipt>,
    pub token: String,
}
impl AdoptionPlan {
    pub(super) fn changed(&self) -> bool {
        self.recorded
            .as_ref()
            .is_none_or(|recorded| identity_changed(recorded, &self.current))
    }
    pub(super) fn result(
        &self,
        status: super::protocol::AdoptStatus,
    ) -> super::protocol::CommandResult {
        super::protocol::CommandResult::Adopt {
            status,
            asset_id: self.id.clone(),
            plan_token: matches!(status, super::protocol::AdoptStatus::Planned)
                .then(|| self.token.clone()),
            recorded: self.recorded.as_ref().map(Receipt::evidence),
            current: self.current.evidence(),
            changed: self.changed(),
        }
    }
}

/// Only an entry the catalog still exclusively attributes to Phonto, with
/// regular (or absent) files at its managed paths, may be re-adopted. This
/// reads nothing but the catalog, the receipts, and file metadata.
pub(super) fn adoption_plan(paths: &install::Paths, id: &str) -> Result<AdoptionPlan> {
    use super::protocol::{ErrorCode, tag};
    install::canonical_id(id)?;
    paths.check().map_err(|e| tag(e, ErrorCode::UnsafeEntry))?;
    transaction::preview_ready(paths)?;
    let catalog: serde_json::Value = super::catalog::parse(
        &super::catalog::read(&paths.manifest).context("cannot read Apple aerials manifest")?,
    )
    .map_err(|e| tag(e, ErrorCode::ValidationFailed))?;
    install::validate_catalog(&catalog).map_err(|e| tag(e, ErrorCode::ValidationFailed))?;
    let asset = catalog["assets"]
        .as_array()
        .unwrap()
        .iter()
        .find(|asset| asset["id"].as_str() == Some(id))
        .ok_or_else(|| {
            super::protocol::failure(ErrorCode::NotFound, "this Phonto entry is not installed")
        })?;
    install::ensure_exclusive_owned(asset, id, paths)
        .map_err(|e| tag(e, ErrorCode::UnsafeEntry))?;
    let current = current(paths, id).map_err(|e| tag(e, ErrorCode::UnsafeEntry))?;
    let recorded = read(paths)?.get(id).cloned();
    let token = uuid::Uuid::new_v5(
        &uuid::Uuid::NAMESPACE_OID,
        &serde_json::to_vec(&serde_json::json!({
            "action": "adopt_ownership", "id": id, "asset": asset,
            "current": current, "recorded": recorded,
        }))?,
    )
    .to_string();
    Ok(AdoptionPlan {
        id: id.to_owned(),
        current,
        recorded,
        token,
    })
}

pub(super) fn identity_changed(receipt: &Receipt, actual: &Receipt) -> bool {
    !actual
        .files
        .iter()
        .zip(&receipt.files)
        .all(|(now, saved)| now.is_none() || same_stamp(now, saved))
}

#[derive(Serialize, Deserialize)]
struct Ledger {
    version: u32,
    resources: BTreeMap<String, Receipt>,
}
type Loaded = (Option<Vec<u8>>, BTreeMap<String, Receipt>);

pub(super) fn stamp(path: &Path) -> Result<Option<Stamp>> {
    match fs::symlink_metadata(path) {
        Ok(meta) => {
            ensure!(
                meta.is_file() && !meta.file_type().is_symlink(),
                "ownership evidence is not a regular file"
            );
            Ok(Some(Stamp {
                device: meta.dev(),
                inode: meta.ino(),
                length: meta.len(),
                modified: [meta.mtime(), meta.mtime_nsec()],
                changed: [meta.ctime(), meta.ctime_nsec()],
            }))
        }
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Err(error) => Err(error.into()),
    }
}

pub(super) fn current(paths: &install::Paths, id: &str) -> Result<Receipt> {
    install::canonical_id(id)?;
    let files = paths.resources(id);
    for path in &files {
        paths.safe_path(path)?;
    }
    Ok(Receipt {
        files: [stamp(&files[0])?, stamp(&files[1])?],
    })
}

fn load(paths: &install::Paths) -> Result<Loaded> {
    let path = paths.state.join(FILE);
    paths.safe_path(&path)?;
    if stamp(&path)?.is_none() {
        return Ok((None, BTreeMap::new()));
    }
    let bytes = fs::read(&path)?;
    let ledger: Ledger =
        serde_json::from_slice(&bytes).context("invalid managed resource ownership ledger")?;
    ensure!(
        ledger.version == 1,
        "unsupported managed resource ownership ledger"
    );
    for id in ledger.resources.keys() {
        install::canonical_id(id)?;
    }
    Ok((Some(bytes), ledger.resources))
}

pub(super) fn read(paths: &install::Paths) -> Result<BTreeMap<String, Receipt>> {
    Ok(load(paths)?.1)
}

/// Missing media may be cleaned up; an existing replacement is never adopted.
pub(super) fn verify(receipt: &Receipt, actual: &Receipt) -> Result<()> {
    ensure!(
        !identity_changed(receipt, actual),
        "managed media identity changed after its ownership receipt; inspection is required"
    );
    Ok(())
}

/// Drift is a user-facing condition: restores, migrations, and metadata edits
/// change file identities without changing content. Callers refuse the write
/// and point at the explicit adoption path instead of guessing.
pub(super) fn verify_existing(paths: &install::Paths, id: &str) -> Result<()> {
    if let Some(receipt) = read(paths)?.get(id)
        && identity_changed(receipt, &current(paths, id)?)
    {
        return Err(super::protocol::failure_detailed(
            super::protocol::ErrorCode::UnsafeEntry,
            format!(
                "managed media identity of {id} changed after its ownership receipt; inspection is required"
            ),
            super::protocol::UserDetail::new(
                "backend.detail.ownership_identity_changed",
                "The managed wallpaper files no longer match Phonto’s ownership record, for example after a restore, migration, or file change. Confirm ownership from the wallpaper’s storage details, then try again.",
            ),
        ));
    }
    Ok(())
}

fn save(
    paths: &install::Paths,
    before: Option<Vec<u8>>,
    resources: BTreeMap<String, Receipt>,
) -> Result<()> {
    let path = paths.state.join(FILE);
    paths.safe_path(&path)?;
    ensure!(
        fs::read(&path).ok() == before,
        "ownership ledger changed while updating it"
    );
    fs::create_dir_all(&paths.state)?;
    transaction::sync_parent(&paths.state)?;
    transaction::atomic_bytes(
        &path,
        &serde_json::to_vec_pretty(&Ledger {
            version: 1,
            resources,
        })?,
    )
}

/// Caller must establish provenance from a validated transaction or rollback.
/// `replace` is reserved for that transaction's newly written file identities.
pub(super) fn record_proven(
    paths: &install::Paths,
    id: &str,
    receipt: Receipt,
    replace: bool,
) -> Result<()> {
    let (before, mut resources) = load(paths)?;
    ensure!(
        current(paths, id)?.same_identity(&receipt),
        "managed media changed while recording ownership"
    );
    if let Some(saved) = resources.get(id) {
        // A matching receipt stays as recorded, its device number included.
        if saved.same_identity(&receipt) {
            return Ok(());
        }
        ensure!(
            replace,
            "an older backup cannot replace current resource ownership evidence"
        );
    }
    resources.insert(id.to_owned(), receipt);
    save(paths, before, resources)
}

pub(super) fn forget_absent(paths: &install::Paths, id: &str) -> Result<()> {
    ensure!(
        current(paths, id)?.files.iter().all(Option::is_none),
        "cannot discard ownership while managed media remains"
    );
    let (before, mut resources) = load(paths)?;
    if resources.remove(id).is_some() {
        save(paths, before, resources)?;
    }
    Ok(())
}

pub(super) fn forget_all_absent(paths: &install::Paths) -> Result<()> {
    for id in read(paths)?.keys() {
        forget_absent(paths, id)?;
    }
    Ok(())
}

pub(super) fn remove_empty(paths: &install::Paths) -> Result<()> {
    let path = paths.state.join(FILE);
    let (before, resources) = load(paths)?;
    ensure!(
        resources.is_empty(),
        "managed resource ownership receipts remain"
    );
    ensure!(
        fs::read(&path).ok() == before,
        "ownership ledger changed before final removal"
    );
    paths.safe_path(&path)?;
    transaction::remove_regular(&path)
}
