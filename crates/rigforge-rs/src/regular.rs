use std::fs::{self, File, OpenOptions};
use std::os::unix::fs::{MetadataExt, OpenOptionsExt, PermissionsExt};
use std::path::Path;

#[cfg(target_vendor = "apple")]
pub(crate) const OPEN_FLAGS: i32 = 0x4 | 0x100;
#[cfg(all(target_os = "linux", any(target_arch = "arm", target_arch = "aarch64")))]
pub(crate) const OPEN_FLAGS: i32 = 0o4000 | 0o100000;
#[cfg(all(target_os = "linux", any(target_arch = "x86", target_arch = "x86_64")))]
pub(crate) const OPEN_FLAGS: i32 = 0o4000 | 0o400000;

pub(crate) enum Source {
    Absent,
    Link,
    Regular(File),
}

pub(crate) fn open_regular(source: &Path) -> Source {
    let before = match fs::symlink_metadata(source) {
        Ok(meta) if meta.is_file() => meta,
        Ok(_) => return Source::Link,
        Err(_) => return Source::Absent,
    };
    open_checked(source, &before)
}

fn open_checked(source: &Path, before: &fs::Metadata) -> Source {
    let opened = File::options()
        .read(true)
        .custom_flags(OPEN_FLAGS)
        .open(source);
    let Ok(input) = opened else {
        return match fs::symlink_metadata(source) {
            Ok(meta) if meta.file_type().is_symlink() => Source::Link,
            _ => Source::Absent,
        };
    };
    match input.metadata() {
        Ok(opened)
            if opened.is_file() && opened.dev() == before.dev() && opened.ino() == before.ino() =>
        {
            Source::Regular(input)
        }
        Ok(_) => Source::Link,
        Err(_) => Source::Absent,
    }
}

fn umask() -> u32 {
    fs::read_to_string("/proc/self/status")
        .ok()
        .and_then(|status| {
            status
                .lines()
                .find_map(|l| l.strip_prefix("Umask:"))
                .and_then(|v| u32::from_str_radix(v.trim(), 8).ok())
        })
        .unwrap_or(0o022)
}

pub(crate) fn stage_tuning(source: &Path, dest: &Path) -> std::io::Result<bool> {
    let Err(error) = stage_copy(source, dest) else {
        return Ok(true);
    };
    if fs::symlink_metadata(source).is_ok_and(|m| m.file_type().is_file()) {
        return Err(error);
    }
    Ok(false)
}

pub(crate) fn stage_copy(source: &Path, dest: &Path) -> std::io::Result<()> {
    let Source::Regular(mut input) = open_regular(source) else {
        return Err(std::io::Error::other("not a regular file"));
    };
    let opened = input.metadata()?;
    let mode = opened.permissions().mode() & 0o777 & !umask();
    let mut output = OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(mode)
        .open(dest)?;
    std::io::copy(&mut input, &mut output)
        .map(drop)
        .inspect_err(|_| {
            let _ = fs::remove_file(dest);
        })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io;
    use std::os::unix::fs::{DirBuilderExt, symlink};
    use std::process::Command;
    use std::sync::mpsc;
    use std::time::Duration;

    fn private_dir(dir: &Path) -> io::Result<()> {
        fs::DirBuilder::new().mode(0o700).create(dir)
    }

    fn scratch(name: &str) -> io::Result<std::path::PathBuf> {
        let since = std::time::UNIX_EPOCH.elapsed().map_err(io::Error::other)?;
        let dir = std::env::temp_dir().join(format!(
            "rigforge-{name}-{}-{}",
            std::process::id(),
            since.as_nanos()
        ));
        private_dir(&dir).map(|()| dir)
    }

    fn checked_then_swapped(
        name: &str,
        swap: fn(&Path, &Path) -> io::Result<()>,
    ) -> io::Result<Source> {
        let dir = scratch(name)?;
        let (path, kept) = (dir.join("record"), dir.join("kept"));
        let before = fs::write(&path, b"{}")
            .and_then(|()| fs::symlink_metadata(&path))
            .and_then(|meta| fs::rename(&path, &kept).map(|()| meta));
        let (send, receive) = mpsc::channel();
        if let Ok(before) = before
            && swap(&path, &kept).is_ok()
        {
            std::thread::spawn(move || send.send(open_checked(&path, &before)));
        }
        let opened = receive.recv_timeout(Duration::from_secs(5));
        fs::remove_dir_all(&dir)?;
        assert!(opened.is_ok(), "{name}: the open blocked or never ran");
        Ok(opened.unwrap_or(Source::Absent))
    }

    #[test]
    fn a_fifo_put_there_after_the_check_neither_blocks_nor_is_read() -> io::Result<()> {
        let opened = checked_then_swapped("fifo", |path, _| {
            let status = Command::new("mkfifo").arg(path).status()?;
            status
                .success()
                .then_some(())
                .ok_or(io::ErrorKind::Other.into())
        })?;
        assert!(!matches!(opened, Source::Regular(_)));
        Ok(())
    }

    #[test]
    fn a_link_to_the_same_file_put_there_after_the_check_is_refused() -> io::Result<()> {
        let opened = checked_then_swapped("link", |path, kept| symlink(kept, path))?;
        assert!(matches!(opened, Source::Link));
        Ok(())
    }

    #[test]
    fn a_tuning_file_that_stopped_being_regular_is_skipped() -> std::io::Result<()> {
        let dir = scratch("swapped-tune")?;
        assert!(
            private_dir(&dir).is_err(),
            "an existing directory is refused"
        );
        let (kept, source, dest) = (dir.join("kept"), dir.join("tune"), dir.join("staged"));
        fs::write(&kept, b"{}")?;
        std::os::unix::fs::symlink(&kept, &source)?;
        assert!(!stage_tuning(&source, &dest)?);
        assert!(!dest.exists());
        assert!(stage_tuning(&kept, &dest)?);
        assert!(
            stage_tuning(&kept, &dest).is_err(),
            "a failure on a regular file stops"
        );
        assert_eq!(fs::read(&dest)?, b"{}", "an existing destination is kept");
        fs::remove_dir_all(&dir)
    }
}
