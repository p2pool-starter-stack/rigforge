use std::ffi::{OsStr, OsString};
use std::fs::{self, File, OpenOptions};
use std::io::Write;
use std::os::unix::ffi::{OsStrExt, OsStringExt};
use std::os::unix::fs::{MetadataExt, OpenOptionsExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::process::{Command, ExitCode, Stdio};

use rigforge_core::backup::{TUNING_FILES, home_dir_raw, manifest, worker_root_for_home};
use rigforge_core::echo::echo_e;
use rigforge_core::text::cmd_subst;
use rigforge_core::verbs::version_text;

use crate::sudo_handover::hand_to_sudo_user;

const VERSION_FILE_CAP: u64 = 65536;

pub struct Env<'a> {
    pub argv0: &'a [u8],
    pub lib: &'a OsStr,
    pub state: &'a OsStr,
    pub color: bool,
}

pub struct Stage(pub PathBuf);

impl Drop for Stage {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

pub fn line(env: &Env<'_>, tag: &str, hue: &str, msg: &[u8]) -> Vec<u8> {
    let (on, off) = if env.color {
        (hue, "\\033[0m")
    } else {
        ("", "")
    };
    let mut out = format!("{on}[{tag}]{off} ").into_bytes();
    out.extend_from_slice(msg);
    echo_e(&out)
}

pub fn fail(env: &Env<'_>, msg: &[u8]) -> ExitCode {
    let _ = std::io::stderr()
        .lock()
        .write_all(&line(env, "ERROR", "\\033[1;31m", msg));
    ExitCode::FAILURE
}

fn aborted(env: &Env<'_>, code: u8) -> Vec<u8> {
    let mut out = line(
        env,
        "ERROR",
        "\\033[1;31m",
        format!("rigforge aborted while running 'backup' (exit {code}).").as_bytes(),
    );
    let mut hint = b"  Re-run with 'bash -x ".to_vec();
    hint.extend_from_slice(env.argv0);
    hint.extend_from_slice(b"' to trace the exact command.\n");
    out.extend_from_slice(&hint);
    out
}

pub fn info(env: &Env<'_>, msg: &[u8]) {
    let _ = std::io::stdout()
        .lock()
        .write_all(&line(env, "INFO", "\\033[1;32m", msg));
}

pub fn bytes(path: &Path) -> &[u8] {
    path.as_os_str().as_bytes()
}

pub fn joined(parts: &[&[u8]]) -> Vec<u8> {
    parts.concat()
}

pub fn make_stage() -> Option<Stage> {
    let path = command_text("mktemp", &["-d"])?;
    if path.is_empty() {
        return None;
    }
    Some(Stage(PathBuf::from(OsString::from_vec(path))))
}

fn read_version(lib: &Path) -> Vec<u8> {
    use std::io::Read;
    let path = lib.join("VERSION");
    let mut text = Vec::new();
    let read = if fs::metadata(&path).is_ok_and(|m| m.is_file()) {
        File::open(&path).and_then(|f| f.take(VERSION_FILE_CAP).read_to_end(&mut text))
    } else {
        return version_text(None);
    };
    match read {
        Ok(_) => version_text(Some(&text)),
        Err(_) => version_text(None),
    }
}

pub fn command_text(program: &str, args: &[&str]) -> Option<Vec<u8>> {
    let out = Command::new(program)
        .args(args)
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .output()
        .ok()?;
    out.status.success().then(|| cmd_subst(&out.stdout))
}

pub fn run(env: &Env<'_>, args: &[Vec<u8>]) -> ExitCode {
    for arg in args {
        if arg != b"-y" && arg != b"--yes" {
            return fail(
                env,
                &joined(&[
                    b"Unknown option for backup: '",
                    arg,
                    b"' (use -y|--yes). Run '",
                    env.argv0,
                    b" help'.",
                ]),
            );
        }
    }
    let state = Path::new(env.state);
    let config = state.join("config.json");
    if !config.is_file() {
        return fail(env, b"No config.json to back up. Run 'setup' first.");
    }

    let Ok(config_bytes) = fs::read(&config) else {
        return fail(env, &joined(&[b"Could not read ", bytes(&config)]));
    };
    let (raw, jq_failed) = home_dir_raw(&config_bytes);
    if jq_failed {
        for _ in 0..2 {
            let _ = std::io::stderr().lock().write_all(&aborted(env, 5));
        }
    }
    let Some(root) = worker_root_for_home(&raw, &String::from_utf8_lossy(bytes(state))) else {
        let refused = fail(
            env,
            &joined(&[
                b"Refusing to act on ",
                bytes(&config),
                b": HOME_DIR ('",
                raw.as_bytes(),
                b"') is not a clean absolute path. Fix it first.",
            ]),
        );
        let _ = std::io::stderr().lock().write_all(&aborted(env, 1));
        return refused;
    };
    let root = PathBuf::from(OsString::from_vec(root.into_bytes()));

    let Some(stage) = make_stage() else {
        return fail(env, b"Could not create a staging directory.");
    };
    if stage_copy(&config, &stage.0.join("config.json")).is_err() {
        return fail(env, b"Could not stage config.json.");
    }
    let mut included = vec!["config.json"];
    for name in TUNING_FILES {
        let source = root.join(name);
        if fs::symlink_metadata(&source).is_ok_and(|m| m.file_type().is_file()) {
            if stage_copy(&source, &stage.0.join(name)).is_err() {
                return fail(
                    env,
                    joined(&[b"Could not stage ", name.as_bytes()]).as_slice(),
                );
            }
            included.push(name);
        }
    }
    let version = read_version(Path::new(env.lib));
    let host = command_text("hostname", &[]).unwrap_or_default();
    let _ = fs::write(
        stage.0.join("rigforge-backup.json"),
        manifest(&version_line(&version), &host, &included),
    );

    let dir = state.join("backups");
    if fs::create_dir_all(&dir).is_err() {
        return fail(env, &joined(&[b"Could not create ", bytes(&dir)]));
    }
    let Some(stamp) = command_text("date", &["+%Y%m%d-%H%M%S"]) else {
        return fail(env, b"Could not read the date.");
    };
    let archive = dir.join(format!(
        "rigforge-backup-{}.tar.gz",
        String::from_utf8_lossy(&stamp)
    ));
    match write_archive(&stage.0, &archive) {
        Ok(()) => hand_to_sudo_user(&archive),
        Err(error) if error.kind() == std::io::ErrorKind::AlreadyExists => {
            return fail(
                env,
                &joined(&[
                    b"Could not create the backup ",
                    bytes(&archive),
                    b" (it may already exist); nothing was overwritten.",
                ]),
            );
        }
        Err(_) => return fail(env, &joined(&[b"Could not write ", bytes(&archive)])),
    }

    let sudo: &[u8] = if command_text("id", &["-u"]).as_deref() == Some(b"0") {
        b"sudo "
    } else {
        b""
    };
    let files = included.join(" ");
    info(env, &joined(&[b"Backed up: ", files.as_bytes()]));
    info(env, &joined(&[b"Saved to:  ", bytes(&archive)]));
    info(
        env,
        &joined(&[
            b"Restore with: ",
            sudo,
            env.argv0,
            b" restore ",
            bytes(&archive),
        ]),
    );
    ExitCode::SUCCESS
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

fn stage_copy(source: &Path, dest: &Path) -> std::io::Result<()> {
    let before = fs::symlink_metadata(source)?;
    if !before.file_type().is_file() {
        return Err(std::io::Error::other("not a regular file"));
    }
    let input = File::open(source)?;
    let opened = input.metadata()?;
    if !opened.is_file() || opened.dev() != before.dev() || opened.ino() != before.ino() {
        return Err(std::io::Error::other("not a regular file"));
    }
    let mode = opened.permissions().mode() & 0o777 & !umask();
    let mut input = input;
    let mut output = OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(mode)
        .open(dest)?;
    std::io::copy(&mut input, &mut output)?;
    Ok(())
}

fn publish(temp: &Path, archive: &Path) -> std::io::Result<()> {
    if fs::hard_link(temp, archive).is_ok() {
        return Ok(());
    }
    if !fs::symlink_metadata(temp).is_ok_and(|meta| meta.file_type().is_file())
        || fs::symlink_metadata(archive).is_ok()
    {
        return Err(std::io::Error::other("could not publish the archive"));
    }
    fs::rename(temp, archive)
}

fn version_line(text: &[u8]) -> Vec<u8> {
    text.strip_suffix(b"\n").unwrap_or(text).to_vec()
}

fn hidden_temp(dir: &Path) -> std::io::Result<PathBuf> {
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    for attempt in 0..100u32 {
        let candidate = dir.join(format!(
            ".rigforge-backup.{}-{nanos}-{attempt}",
            std::process::id()
        ));
        match OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(&candidate)
        {
            Ok(_) => return Ok(candidate),
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => continue,
            Err(e) => return Err(e),
        }
    }
    Err(std::io::Error::other(
        "could not create a hidden temporary file",
    ))
}

fn write_archive(stage: &Path, archive: &Path) -> std::io::Result<()> {
    if fs::symlink_metadata(archive).is_ok() {
        return Err(std::io::Error::new(
            std::io::ErrorKind::AlreadyExists,
            "archive already exists",
        ));
    }
    let dir = archive
        .parent()
        .ok_or_else(|| std::io::Error::other("archive has no parent directory"))?;
    let temp = hidden_temp(dir)?;
    let result = (|| -> std::io::Result<()> {
        let out = File::options().write(true).open(&temp)?;
        let status = Command::new("tar")
            .arg("-czf")
            .arg("-")
            .arg("-C")
            .arg(stage)
            .arg(".")
            .stdin(Stdio::null())
            .stdout(out)
            .stderr(Stdio::inherit())
            .status()?;
        if !status.success() {
            return Err(std::io::Error::other("tar failed"));
        }
        if fs::symlink_metadata(archive).is_ok() {
            return Err(std::io::Error::new(
                std::io::ErrorKind::AlreadyExists,
                "archive already exists",
            ));
        }
        publish(&temp, archive)
    })();
    let _ = fs::remove_file(&temp);
    result
}

#[cfg(test)]
mod tests {
    use super::*;

    fn publish_dir(name: &str) -> std::io::Result<PathBuf> {
        let dir = std::env::temp_dir().join(format!(
            "rigforge-backup-publish-{name}-{}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir)?;
        Ok(dir)
    }

    #[test]
    fn publish_links_the_temp_into_place() -> std::io::Result<()> {
        let dir = publish_dir("link")?;
        let temp = dir.join(".rigforge-backup.temp");
        let archive = dir.join("rigforge-backup-20260101-000000.tar.gz");
        fs::write(&temp, b"archive")?;
        publish(&temp, &archive)?;
        assert_eq!(fs::read(&archive)?, b"archive");
        assert!(temp.exists(), "caller removes the temp");
        Ok(())
    }

    #[test]
    fn publish_refuses_an_existing_archive() -> std::io::Result<()> {
        let dir = publish_dir("exists")?;
        let temp = dir.join(".rigforge-backup.temp");
        let archive = dir.join("rigforge-backup-20260101-000000.tar.gz");
        fs::write(&temp, b"new")?;
        fs::write(&archive, b"keep")?;
        assert!(publish(&temp, &archive).is_err());
        assert_eq!(fs::read(&archive)?, b"keep");
        Ok(())
    }

    #[test]
    fn publish_refuses_a_non_file_temp() -> std::io::Result<()> {
        let dir = publish_dir("nonfile")?;
        let temp = dir.join(".rigforge-backup.temp");
        let archive = dir.join("rigforge-backup-20260101-000000.tar.gz");
        fs::create_dir(&temp)?;
        assert!(publish(&temp, &archive).is_err());
        assert!(!archive.exists());
        Ok(())
    }
}
