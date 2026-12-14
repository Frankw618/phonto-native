//! Durable file operations, exact byte checks and publication primitives.
use super::*;

/// Limit newly created Phonto state and staging directories to the current
/// account. Never chmod existing directories or shared system destinations.
pub(in crate::macos_live_lockscreen) fn private_directories(path: &Path) -> Result<()> {
    use std::os::unix::fs::DirBuilderExt;
    Ok(fs::DirBuilder::new()
        .mode(0o700)
        .recursive(true)
        .create(path)?)
}

pub(in crate::macos_live_lockscreen) fn private_scratch(
    root: &Path,
    prefix: &str,
) -> Result<tempfile::TempDir> {
    use std::os::unix::fs::PermissionsExt;
    Ok(tempfile::Builder::new()
        .permissions(fs::Permissions::from_mode(0o700))
        .prefix(prefix)
        .tempdir_in(root)?)
}

pub(in crate::macos_live_lockscreen) fn regular_exists(path: &Path) -> Result<bool> {
    match fs::symlink_metadata(path) {
        Ok(meta) => {
            ensure!(
                meta.is_file() && !meta.file_type().is_symlink(),
                "expected a regular file: {}",
                path.display()
            );
            Ok(true)
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(false),
        Err(e) => Err(e.into()),
    }
}
pub(in crate::macos_live_lockscreen) fn files_equal(a: &Path, b: &Path) -> Result<bool> {
    ensure!(
        regular_exists(b)?,
        "backup file is missing: {}",
        b.display()
    );
    let mut a = File::open(a)?;
    let mut b = File::open(b)?;
    if a.metadata()?.len() != b.metadata()?.len() {
        return Ok(false);
    }
    let mut left = [0; 65536];
    let mut right = [0; 65536];
    loop {
        let n = a.read(&mut left)?;
        if n == 0 {
            return Ok(true);
        }
        b.read_exact(&mut right[..n])?;
        if left[..n] != right[..n] {
            return Ok(false);
        }
    }
}

pub(super) fn copy_bytes_synced(path: &Path, bytes: &[u8]) -> Result<()> {
    let mut file = OpenOptions::new().write(true).create_new(true).open(path)?;
    file.write_all(bytes)?;
    file.sync_all()?;
    Ok(())
}
pub(in crate::macos_live_lockscreen) fn copy_synced(source: &Path, target: &Path) -> Result<()> {
    fs::copy(source, target)?;
    File::open(target)?.sync_all()?;
    Ok(())
}
pub(in crate::macos_live_lockscreen) fn sync_parent(path: &Path) -> Result<()> {
    File::open(path.parent().context("path has no parent")?)?.sync_all()?;
    Ok(())
}
pub(in crate::macos_live_lockscreen) fn atomic_bytes(target: &Path, bytes: &[u8]) -> Result<()> {
    atomic_write(target, |temp| {
        temp.write_all(bytes)?;
        Ok(())
    })
}
pub(in crate::macos_live_lockscreen) fn atomic_copy(source: &Path, target: &Path) -> Result<()> {
    atomic_write(target, |temp| {
        std::io::copy(&mut File::open(source)?, temp)?;
        Ok(())
    })
}

pub(in crate::macos_live_lockscreen) fn rename_exclusive(
    source: &Path,
    target: &Path,
) -> Result<()> {
    use std::os::unix::ffi::OsStrExt;
    unsafe extern "C" {
        fn renamex_np(
            from: *const std::ffi::c_char,
            to: *const std::ffi::c_char,
            flags: u32,
        ) -> i32;
    }
    let from = std::ffi::CString::new(source.as_os_str().as_bytes())?;
    let to = std::ffi::CString::new(target.as_os_str().as_bytes())?;
    // RENAME_EXCL publishes the planned inode without replacing another file.
    if unsafe { renamex_np(from.as_ptr(), to.as_ptr(), 4) } != 0 {
        return Err(std::io::Error::last_os_error().into());
    }
    Ok(())
}
fn atomic_write(
    target: &Path,
    write_contents: impl FnOnce(&mut tempfile::NamedTempFile) -> Result<()>,
) -> Result<()> {
    stage_checked(target, write_contents, || Ok(()))
}

/// Do expensive writes and fsync before the last comparison against the
/// reviewed state. This narrows the external-writer race to the final rename.
pub(super) fn replace_checked(
    target: &Path,
    bytes: &[u8],
    validate: impl FnOnce() -> Result<()>,
) -> Result<()> {
    stage_checked(target, |temp| Ok(temp.write_all(bytes)?), validate)
}

fn stage_checked(
    target: &Path,
    write_contents: impl FnOnce(&mut tempfile::NamedTempFile) -> Result<()>,
    validate: impl FnOnce() -> Result<()>,
) -> Result<()> {
    let parent = target.parent().context("target has no parent")?;
    fs::create_dir_all(parent)?;
    let mut temp = tempfile::NamedTempFile::new_in(parent)?;
    if let Ok(meta) = fs::metadata(target) {
        temp.as_file().set_permissions(meta.permissions())?;
    }
    write_contents(&mut temp)?;
    temp.as_file().sync_all()?;
    validate()?;
    temp.persist(target).map_err(|e| e.error)?;
    sync_parent(target)
}
pub(in crate::macos_live_lockscreen) fn remove_regular(path: &Path) -> Result<()> {
    if regular_exists(path)? {
        fs::remove_file(path)?;
        sync_parent(path)?;
    }
    Ok(())
}

#[cfg(test)]
mod atomic_write_tests {
    use super::*;
    use std::os::unix::fs::{MetadataExt, PermissionsExt};

    #[test]
    fn atomic_bytes_preserves_existing_target_permissions() {
        let root = tempfile::tempdir().unwrap();
        let target = root.path().join("target");
        fs::write(&target, b"old contents").unwrap();
        fs::set_permissions(&target, fs::Permissions::from_mode(0o640)).unwrap();

        atomic_bytes(&target, b"new contents").unwrap();

        assert_eq!(fs::read(&target).unwrap(), b"new contents");
        assert_eq!(
            fs::metadata(&target).unwrap().permissions().mode() & 0o777,
            0o640
        );
        assert_eq!(fs::read_dir(root.path()).unwrap().count(), 1);
    }

    #[test]
    fn atomic_copy_preserves_target_permissions_instead_of_source_permissions() {
        let root = tempfile::tempdir().unwrap();
        let source = root.path().join("source");
        let target = root.path().join("target");
        fs::write(&source, b"new contents").unwrap();
        fs::write(&target, b"old contents").unwrap();
        fs::set_permissions(&source, fs::Permissions::from_mode(0o600)).unwrap();
        fs::set_permissions(&target, fs::Permissions::from_mode(0o640)).unwrap();

        atomic_copy(&source, &target).unwrap();

        assert_eq!(fs::read(&target).unwrap(), b"new contents");
        assert_eq!(
            fs::metadata(&target).unwrap().permissions().mode() & 0o777,
            0o640
        );
        assert_eq!(fs::read(&source).unwrap(), b"new contents");
        assert_eq!(
            fs::metadata(&source).unwrap().permissions().mode() & 0o777,
            0o600
        );
        assert_eq!(fs::read_dir(root.path()).unwrap().count(), 2);
    }

    #[test]
    fn atomic_copy_source_open_failure_keeps_target_and_removes_temporary_file() {
        let root = tempfile::tempdir().unwrap();
        let source = root.path().join("missing-source");
        let target = root.path().join("target");
        fs::write(&target, b"old contents").unwrap();

        let error = atomic_copy(&source, &target).unwrap_err();

        assert_eq!(
            error.downcast_ref::<std::io::Error>().unwrap().kind(),
            std::io::ErrorKind::NotFound
        );
        assert_eq!(fs::read(&target).unwrap(), b"old contents");
        assert_eq!(fs::read_dir(root.path()).unwrap().count(), 1);

        let nested = root.path().join("new-parent/target");
        assert!(atomic_copy(&source, &nested).is_err());
        assert!(nested.parent().unwrap().is_dir());
        assert_eq!(fs::read_dir(nested.parent().unwrap()).unwrap().count(), 0);
    }

    #[test]
    fn atomic_write_partial_failure_keeps_target_and_removes_temporary_file() {
        let root = tempfile::tempdir().unwrap();
        let target = root.path().join("target");
        fs::write(&target, b"old contents").unwrap();
        fs::set_permissions(&target, fs::Permissions::from_mode(0o640)).unwrap();
        let original = fs::metadata(&target).unwrap();
        let mut temporary_path = None;

        let error = atomic_write(&target, |temp| {
            temporary_path = Some(temp.path().to_path_buf());
            assert_eq!(
                temp.as_file().metadata()?.permissions().mode() & 0o777,
                0o640
            );
            temp.write_all(b"partial replacement")?;
            assert_eq!(fs::read(&target)?, b"old contents");
            Err(std::io::Error::other("injected partial write failure").into())
        })
        .unwrap_err();

        assert_eq!(error.to_string(), "injected partial write failure");
        assert_eq!(
            error.downcast_ref::<std::io::Error>().unwrap().kind(),
            std::io::ErrorKind::Other
        );
        assert_eq!(fs::read(&target).unwrap(), b"old contents");
        let current = fs::metadata(&target).unwrap();
        assert_eq!(current.ino(), original.ino());
        assert_eq!(current.permissions().mode() & 0o777, 0o640);
        assert!(!temporary_path.unwrap().exists());
        assert_eq!(fs::read_dir(root.path()).unwrap().count(), 1);
    }
}
