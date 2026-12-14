//! Logical space budgeting; a first estimate is followed by an actual-size
//! check before publishing a protected master or modifying the live library.
use super::{
    install::{Paths, Plan},
    output::OutputPlan,
    protocol::{self, ErrorCode, UserDetail},
};
use anyhow::{Context, Result, ensure};
use objc2_foundation::{NSNumber, NSString, NSURL, NSURLVolumeAvailableCapacityKey};
use std::{fs, os::unix::fs::MetadataExt, path::Path};

pub(super) fn available_bytes(path: &Path) -> Result<u64> {
    let existing = path
        .ancestors()
        .find(|p| p.exists())
        .context("cannot locate storage volume")?;
    let url = NSURL::fileURLWithPath(&NSString::from_str(
        existing.to_str().context("storage path is not UTF-8")?,
    ));
    let mut value = None;
    // Foundation documents this resource key as an NSNumber containing bytes.
    unsafe { url.getResourceValue_forKey_error(&mut value, NSURLVolumeAvailableCapacityKey) }
        .map_err(|error| anyhow::anyhow!("cannot inspect storage volume capacity: {error}"))?;
    let value = value.context("storage volume did not report available capacity")?;
    let number = value
        .downcast_ref::<NSNumber>()
        .context("invalid storage volume capacity")?;
    Ok(number.unsignedLongLongValue())
}

// Catalog snapshots, thumbnails and filesystem overhead. Do not estimate
// future savings from clones, compression, or removal of old resources.
const RESERVE: u64 = 16 * 1024 * 1024;

fn require(available: u64, movie: u64, copies: u64, existing: u64, catalog: u64) -> Result<()> {
    let needed = movie
        .checked_mul(copies)
        .and_then(|n| n.checked_add(existing))
        .and_then(|n| n.checked_add(catalog))
        .and_then(|n| n.checked_add(RESERVE))
        .context("Estimated storage exceeds supported size")?;
    if available < needed {
        let required = needed.div_ceil(1_000_000);
        let free = available / 1_000_000;
        return Err(protocol::failure_detailed(ErrorCode::IoError,
            format!("Insufficient import space: need {required} MB, {free} MB available"),
            UserDetail::new("backend.detail.import_space", format!("This import needs about {required} MB of free space. Only {free} MB is available. Free space or shorten the clip, then retry."))
                .argument("required",required).argument("available",free)));
    }
    Ok(())
}

pub(super) fn preflight(
    paths: &Paths,
    plan: &Plan,
    output: OutputPlan,
    seconds: f64,
) -> Result<()> {
    let bytes = (f64::from(output.bitrate_bps) * seconds / 8.).ceil();
    ensure!(
        bytes.is_finite() && bytes > 0. && bytes < u64::MAX as f64,
        "unsupported output size"
    );
    check(paths, plan, bytes as u64)
}

pub(super) fn before_commit(paths: &Paths, plan: &Plan, stage: &Path) -> Result<()> {
    let bytes = fs::metadata(stage.join("new-video.mov"))?
        .len()
        .checked_add(fs::metadata(stage.join("new-thumbnail.png"))?.len())
        .context("Staged size overflow")?;
    // The staged pair is already on disk. Only the deployment and master remain.
    // The old media and catalog snapshots have already been staged by the
    // locked transaction. Do not count their allocated space a second time.
    require(
        available_bytes(&paths.state)?,
        bytes,
        2,
        0,
        plan.after.len() as u64,
    )
}

fn check(paths: &Paths, plan: &Plan, bytes: u64) -> Result<()> {
    paths.check()?;
    let device = |path: &Path| -> Result<u64> {
        let ancestor = path
            .ancestors()
            .find(|p| p.exists())
            .context("storage volume missing")?;
        Ok(fs::metadata(ancestor)?.dev())
    };
    let volume = device(&paths.state)?;
    let mut existing = 0u64;
    for path in paths.resources(&plan.id) {
        paths.safe_path(&path)?;
        ensure!(
            volume == device(&path)?,
            "Safe resource publication requires one volume"
        );
        if plan.existed && super::transaction::regular_exists(&path)? {
            existing = existing
                .checked_add(fs::metadata(&path)?.len())
                .context("Backup size overflow")?;
        }
    }
    let catalog = plan.before.len() as u64 + 2 * plan.after.len() as u64;
    require(available_bytes(&paths.state)?, bytes, 3, existing, catalog)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn planned_and_actual_space_include_independent_copies_and_safety_margin() {
        let video = 1_800_000_000;
        let total = 3 * video + RESERVE + 3072;
        require(total, video, 3, 2048, 1024).unwrap();
        require(total - video, video, 2, 2048, 1024).unwrap();
        for (available, copies) in [(total - 1, 3), (total - video - 1, 2)] {
            let error = require(available, video, copies, 2048, 1024).unwrap_err();
            assert_eq!(protocol::code(&error), "io_error");
        }
        assert!(require(u64::MAX, u64::MAX, 3, 0, 0).is_err());
    }
}
