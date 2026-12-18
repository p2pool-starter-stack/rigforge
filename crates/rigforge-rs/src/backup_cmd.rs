use std::ffi::{OsStr, OsString};
use std::fs::{self, DirBuilder, File, OpenOptions};
use std::io::Write;
use std::os::unix::ffi::{OsStrExt, OsStringExt};
use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::process::{Command, ExitCode, Stdio};
use std::time::{SystemTime, UNIX_EPOCH};

use rigforge_core::backup::{TUNING_FILES, home_dir_raw, manifest, worker_root_for_home};
use rigforge_core::echo::echo_e;
use rigforge_core::text::cmd_subst;
use rigforge_core::verbs::version_text;

const VERSION_FILE_CAP: u64 = 65536;
const STAGE_ATTEMPTS: u32 = 64;

pub struct Env<'a> {
    pub argv0: &'a [u8],
    pub lib: &'a OsStr,
    pub state: &'a OsStr,
    pub color: bool,
}

struct Stage(PathBuf);

impl Drop for Stage {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

fn line(env: &Env<'_>, tag: &str, hue: &str, msg: &[u8]) -> Vec<u8> {
    let (on, off) = if env.color {
        (hue, "\\033[0m")
    } else {
        ("", "")
    };
    let mut out = format!("{on}[{tag}]{off} ").into_bytes();
    out.extend_from_slice(msg);
    echo_e(&out)
}

fn fail(env: &Env<'_>, msg: &[u8]) -> ExitCode {
    let _ = std::io::stderr()
        .lock()
        .write_all(&line(env, "ERROR", "\\033[1;31m", msg));
    ExitCode::FAILURE
}

fn aborted(env: &Env<'_>) -> Vec<u8> {
    let mut out = line(
        env,
        "ERROR",
        "\\033[1;31m",
        b"rigforge aborted while running 'backup' (exit 1).",
    );
    let mut hint = b"  Re-run with 'bash -x ".to_vec();
    hint.extend_from_slice(env.argv0);
    hint.extend_from_slice(b"' to trace the exact command.\n");
    out.extend_from_slice(&hint);
    out
}

fn info(env: &Env<'_>, msg: &[u8]) {
    let _ = std::io::stdout()
        .lock()
        .write_all(&line(env, "INFO", "\\033[1;32m", msg));
}

fn bytes(path: &Path) -> &[u8] {
    path.as_os_str().as_bytes()
}

fn joined(parts: &[&[u8]]) -> Vec<u8> {
    parts.concat()
}

fn make_stage() -> Option<Stage> {
    let base = std::env::temp_dir();
    let seed = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |d| d.as_nanos());
    for attempt in 0..STAGE_ATTEMPTS {
        let mix = seed
            .wrapping_add(u128::from(std::process::id()))
            .wrapping_mul(6_364_136_223_846_793_005)
            .wrapping_add(u128::from(attempt));
        let name = format!("tmp.{:010x}", mix % 0x100_0000_0000);
        let path = base.join(name);
        if DirBuilder::new().mode(0o700).create(&path).is_ok() {
            return Some(Stage(path));
        }
    }
    None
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

fn command_text(program: &str, args: &[&str]) -> Option<Vec<u8>> {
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
    let raw = home_dir_raw(&config_bytes);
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
        let _ = std::io::stderr().lock().write_all(&aborted(env));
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
        if source.is_file() {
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
    if write_archive(&stage.0, &archive).is_err() {
        return fail(env, &joined(&[b"Could not write ", bytes(&archive)]));
    }

    let files = included.join(" ");
    info(env, &joined(&[b"Backed up: ", files.as_bytes()]));
    info(env, &joined(&[b"Saved to:  ", bytes(&archive)]));
    info(
        env,
        &joined(&[b"Restore with: ", env.argv0, b" restore ", bytes(&archive)]),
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
    let mode = fs::metadata(source)?.permissions().mode() & 0o777 & !umask();
    let mut input = File::open(source)?;
    let mut output = OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(mode)
        .open(dest)?;
    std::io::copy(&mut input, &mut output)?;
    Ok(())
}

fn version_line(text: &[u8]) -> Vec<u8> {
    text.strip_suffix(b"\n").unwrap_or(text).to_vec()
}

fn write_archive(stage: &Path, archive: &Path) -> std::io::Result<()> {
    let out = OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(true)
        .mode(0o600)
        .open(archive)?;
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
    fs::set_permissions(archive, fs::Permissions::from_mode(0o600))?;
    if status.success() {
        Ok(())
    } else {
        Err(std::io::Error::other("tar failed"))
    }
}
