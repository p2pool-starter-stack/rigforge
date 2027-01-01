use std::fs::{self, File, OpenOptions};
use std::os::unix::fs::{MetadataExt, OpenOptionsExt, PermissionsExt};
use std::path::Path;

#[cfg(target_vendor = "apple")]
const OPEN_FLAGS: i32 = 0x4 | 0x100;
#[cfg(all(target_os = "linux", any(target_arch = "arm", target_arch = "aarch64")))]
const OPEN_FLAGS: i32 = 0o4000 | 0o100000;
#[cfg(all(
    target_os = "linux",
    not(any(target_arch = "arm", target_arch = "aarch64"))
))]
const OPEN_FLAGS: i32 = 0o4000 | 0o400000;

pub(crate) enum Source {
    Absent,
    Link,
    Regular(File),
}

pub(crate) fn open_regular(source: &Path) -> Source {
    let before = match fs::symlink_metadata(source) {
        Ok(meta) if meta.file_type().is_symlink() => return Source::Link,
        Ok(meta) if meta.is_file() => meta,
        _ => return Source::Absent,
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
    let _ = fs::remove_file(dest);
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
    std::io::copy(&mut input, &mut output)?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io;
    use std::os::unix::fs::symlink;
    use std::process::Command;
    use std::sync::mpsc;
    use std::time::Duration;

    fn checked_then_swapped(name: &str, swap: fn(&Path, &Path) -> io::Result<()>) -> Source {
        let dir = std::env::temp_dir().join(format!("rigforge-open-{name}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        let (path, kept) = (dir.join("record"), dir.join("kept"));
        let before = fs::create_dir_all(&dir)
            .and_then(|()| fs::write(&path, b"{}"))
            .and_then(|()| fs::symlink_metadata(&path))
            .and_then(|meta| fs::rename(&path, &kept).map(|()| meta));
        let (send, receive) = mpsc::channel();
        if let Ok(before) = before
            && swap(&path, &kept).is_ok()
        {
            std::thread::spawn(move || send.send(open_checked(&path, &before)));
        }
        let opened = receive.recv_timeout(Duration::from_secs(5));
        let _ = fs::remove_dir_all(&dir);
        assert!(opened.is_ok(), "{name}: the open blocked or never ran");
        opened.unwrap_or(Source::Absent)
    }

    #[test]
    fn a_fifo_put_there_after_the_check_neither_blocks_nor_is_read() {
        let opened = checked_then_swapped("fifo", |path, _| {
            let status = Command::new("mkfifo").arg(path).status()?;
            status
                .success()
                .then_some(())
                .ok_or(io::ErrorKind::Other.into())
        });
        assert!(!matches!(opened, Source::Regular(_)));
    }

    #[test]
    fn a_link_to_the_same_file_put_there_after_the_check_is_refused() {
        let opened = checked_then_swapped("link", |path, kept| symlink(kept, path));
        assert!(matches!(opened, Source::Link));
    }

    #[test]
    fn a_tuning_file_that_stopped_being_regular_is_skipped() -> std::io::Result<()> {
        let dir =
            std::env::temp_dir().join(format!("rigforge-swapped-tune-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir)?;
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
        Ok(())
    }
}
