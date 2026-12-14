//! Journal v11 tracks ordinary MOV/PNG changes by identity in both directions.
//! Live paths are never overwritten. A file leaving the library is first moved
//! to an exclusive private path and checked again before it can be discarded.
use super::*;
use crate::macos_live_lockscreen::ownership;

fn identity(journal: &Journal) -> Result<&MediaIdentity> {
    journal
        .repair_identity
        .as_ref()
        .context("missing media identity")
}
fn original(journal: &Journal, index: usize) -> Result<Option<&PublicationIdentity>> {
    if journal.version == 12 && !journal.old_exists[index] {
        return Ok(None);
    }
    Ok(identity(journal)?
        .displaced
        .as_ref()
        .context("missing displacement record")?[index]
        .as_ref())
}

fn move_claimed(from: &Path, to: &Path, claim: &PublicationIdentity, renamed: bool) -> Result<()> {
    ensure!(
        claim.matches(from, renamed)?,
        "resource changed before relocation"
    );
    rename_exclusive(from, to)?;
    // Another process can change the last path component between inspection
    // and rename. Return those bytes only to a still-empty destination.
    if !claim.matches(to, true).unwrap_or(false) {
        let returned = rename_exclusive(to, from);
        let _ = sync_parent(from);
        let _ = sync_parent(to);
        returned.context("unexpected resource retained for manual recovery")?;
        bail!("concurrent replacement preserved during relocation");
    }
    sync_parent(to)?;
    sync_parent(from)
}

pub(super) fn validate_retired(dir: &Path, journal: &Journal) -> Result<()> {
    for (i, name) in RETIRED.iter().enumerate() {
        let path = dir.join(name);
        if regular_exists(&path)? {
            let claim = original(journal, i)?.context("unexpected displaced file")?;
            ensure!(
                claim.matches(&path, true)? && files_equal(&path, &dir.join(OLD[i]))?,
                "displaced original changed; preserving transaction evidence"
            );
        }
    }
    Ok(())
}

pub(super) fn displace_original(
    dir: &Path,
    journal: &Journal,
    i: usize,
    target: &Path,
) -> Result<()> {
    let before = &identity(journal)?.before.files[i];
    ensure!(
        ownership::same_stamp(before, &ownership::stamp(target)?),
        "unexpected resource appeared or changed before publication"
    );
    if let Some(claim) = original(journal, i)? {
        move_claimed(target, &dir.join(RETIRED[i]), claim, false)?;
    }
    Ok(())
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Live {
    Original,
    Empty,
    Published,
}

fn live_state(dir: &Path, journal: &Journal, i: usize, target: &Path) -> Result<Live> {
    let evidence = identity(journal)?;
    let current = ownership::stamp(target)?;
    let retired = regular_exists(&dir.join(RETIRED[i]))?;
    if !retired && let Some(claim) = original(journal, i)? {
        // A crash may precede saving the terminal receipt after rollback.
        ensure!(
            current.is_some()
                && claim.matches(target, journal.phase == Phase::RollingBack)?
                && files_equal(target, &dir.join(OLD[i]))?,
            "original resource changed externally"
        );
        return Ok(Live::Original);
    }
    if current.is_none() {
        return Ok(Live::Empty);
    }
    let claim = evidence.publication[i]
        .as_ref()
        .context("found an unrecognized replacement")?;
    let pending = ownership::same_stamp(&evidence.before.files[i], &evidence.published.files[i]);
    ensure!(
        !regular_exists(&dir.join(PUBLICATION[i]))?
            && (pending || ownership::same_stamp(&current, &evidence.published.files[i]))
            && claim.matches(target, true)?
            && files_equal(target, &dir.join(NEW[i]))?,
        "published resource changed externally; recovery refused"
    );
    Ok(Live::Published)
}

pub(super) fn check_media_state(
    paths: &Paths,
    dir: &Path,
    journal: &Journal,
    state: State,
) -> Result<()> {
    validate_retired(dir, journal)?;
    for (i, target) in paths.resources(&journal.asset_id).iter().enumerate() {
        paths.safe_path(target)?;
        let live = live_state(dir, journal, i, target)?;
        let before = if journal.old_exists[i] {
            Live::Original
        } else {
            Live::Empty
        };
        let after = if journal.remove {
            Live::Empty
        } else {
            Live::Published
        };
        let valid = match state {
            State::Before => live == before,
            State::After => live == after,
            State::Either => true, // Includes the gap between two exclusive renames.
        };
        ensure!(valid, "resource no longer matches the transaction phase");
    }
    if matches!(state, State::After) {
        ensure!(
            journal
                .ownership
                .as_ref()
                .context("terminal identity is missing")?
                .same_identity(&ownership::current(paths, &journal.asset_id)?),
            "terminal publication was replaced"
        );
    }
    Ok(())
}

pub(super) fn undo_publication(
    dir: &Path,
    journal: &Journal,
    i: usize,
    target: &Path,
) -> Result<()> {
    match live_state(dir, journal, i, target)? {
        Live::Original => return Ok(()),
        Live::Published => {
            let claim = identity(journal)?.publication[i]
                .as_ref()
                .context("missing publication claim")?;
            move_claimed(target, &dir.join(PUBLICATION[i]), claim, true)?;
        }
        Live::Empty => {}
    }
    if let Some(claim) = original(journal, i)? {
        move_claimed(&dir.join(RETIRED[i]), target, claim, true)?;
    }
    Ok(())
}

pub(super) fn publish_resource<F>(
    paths: &Paths,
    dir: &Path,
    journal: &mut Journal,
    index: usize,
    target: &Path,
    checkpoint: &mut F,
) -> Result<()>
where
    F: FnMut(&str) -> Result<()>,
{
    let witness = dir.join(PUBLICATION[index]);
    paths.safe_path(&witness)?;
    ensure!(!witness.try_exists()?, "publication witness already exists");
    atomic_copy(&dir.join(NEW[index]), &witness)?;
    let identity = PublicationIdentity::read(&witness)?;
    journal
        .repair_identity
        .as_mut()
        .context("repair identity missing")?
        .publication[index] = Some(identity);
    save_journal(dir, journal)?;
    checkpoint(if index == 0 {
        "video_publication_prepared"
    } else {
        "thumbnail_publication_prepared"
    })?;
    let identity = journal.repair_identity.as_ref().unwrap().publication[index]
        .as_ref()
        .unwrap();
    ensure!(
        identity.matches(&witness, false)? && files_equal(&witness, &dir.join(NEW[index]))?,
        "publication witness changed before rename"
    );
    paths.safe_path(target)?;
    fs::create_dir_all(target.parent().context("resource has no parent")?)?;
    if journal.version == 11 {
        displace_original(dir, journal, index, target)?;
        checkpoint(if index == 0 {
            "video_displaced"
        } else {
            "thumbnail_displaced"
        })?;
    }
    rename_exclusive(&witness, target)?;
    checkpoint(if index == 0 {
        "video_published"
    } else {
        "thumbnail_published"
    })?;
    sync_parent(target)?;
    sync_parent(&witness)?;
    checkpoint(if index == 0 {
        "video_publication_synced"
    } else {
        "thumbnail_publication_synced"
    })?;
    ensure!(
        identity.matches(target, true)? && files_equal(target, &dir.join(NEW[index]))?,
        "published resource changed before its identity was recorded"
    );
    Ok(())
}
