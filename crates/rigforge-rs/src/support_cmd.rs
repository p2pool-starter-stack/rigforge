use std::ffi::OsString;
use std::fs;
use std::os::unix::ffi::{OsStrExt, OsStringExt};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

use rigforge_core::bundle::{log_line, manifest};
use rigforge_core::verbs::{self, Context, Outcome};

use crate::support_collect::{collect, command_text, exit_code, facts, lossy, trim_newlines};

const ARCHIVE: &str = "umask 077 && tar -czf \"$1\" -C \"$2\" .";

pub struct Paths<'a> {
    pub script: &'a Path,
    pub state: &'a Path,
}

struct Stage(PathBuf);

impl Drop for Stage {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

struct Partial(PathBuf);

impl Drop for Partial {
    fn drop(&mut self) {
        let _ = fs::remove_file(&self.0);
    }
}

fn plain(status: u8, stderr: Vec<u8>) -> Outcome {
    Outcome {
        stdout: Vec::new(),
        stderr,
        status,
    }
}

fn archive_path(state: &Path, host: &[u8], stamp: &[u8]) -> PathBuf {
    let mut name = state.as_os_str().as_bytes().to_vec();
    name.extend_from_slice(b"/rigforge-support-");
    name.extend_from_slice(host);
    name.push(b'-');
    name.extend_from_slice(stamp);
    name.extend_from_slice(b".tar.gz");
    PathBuf::from(OsString::from_vec(name))
}

fn aborted(ctx: &Context<'_>, code: u8) -> Outcome {
    let mut out = verbs::error(
        ctx,
        format!("rigforge aborted while running 'support-bundle' (exit {code}).").as_bytes(),
    );
    out.stderr.extend_from_slice(b"  Re-run with 'bash -x ");
    out.stderr.extend_from_slice(ctx.argv0);
    out.stderr
        .extend_from_slice(b"' to trace the exact command.\n");
    out.status = code;
    let again = out.stderr.clone();
    out.stderr.extend(again);
    out
}

pub fn run(ctx: &Context<'_>, paths: &Paths<'_>, args: &[Vec<u8>]) -> Outcome {
    if let Some(arg) = args.get(1) {
        let mut msg = b"Unknown option for support-bundle: '".to_vec();
        msg.extend_from_slice(arg);
        msg.extend_from_slice(b"' (it takes no options). Run '");
        msg.extend_from_slice(ctx.argv0);
        msg.extend_from_slice(b" help'.");
        return verbs::error(ctx, &msg);
    }
    if !paths.state.join("config.json").is_file() {
        return verbs::error(ctx, b"No config.json to collect. Run 'setup' first.");
    }
    let made = Command::new("mktemp")
        .arg("-d")
        .stdin(Stdio::null())
        .stderr(Stdio::inherit())
        .output();
    let stage = match made {
        Ok(out) if out.status.success() => {
            Stage(PathBuf::from(OsString::from_vec(trim_newlines(out.stdout))))
        }
        Ok(out) => return aborted(ctx, exit_code(out.status)),
        Err(_) => return aborted(ctx, 127),
    };
    let facts = match facts(ctx.argv0, paths.script, &stage.0.join(".facts")) {
        Ok(facts) => facts,
        Err(code) => return plain(code, Vec::new()),
    };
    let version = verbs::run(ctx, &[b"version".to_vec()]).map_or_else(Vec::new, |o| o.stdout);

    let ledger = collect(ctx, paths, &version, &facts, &stage.0);
    let host = command_text("hostname", &[], Stdio::null());
    let text = manifest(
        &lossy(&trim_newlines(version.clone())),
        &lossy(host.as_deref().unwrap_or_default()),
        &ledger.collected,
        &ledger.skipped,
    );
    let _ = fs::write(stage.0.join("manifest.json"), text);

    let stamp = match command_text("date", &["+%Y%m%d-%H%M%S"], Stdio::inherit()) {
        Ok(stamp) => stamp,
        Err(code) => return aborted(ctx, code),
    };
    let host = match host {
        Ok(host) => host,
        Err(code) => return aborted(ctx, code),
    };
    let archive = archive_path(paths.state, &host, &stamp);
    let mut pattern = paths.state.as_os_str().as_bytes().to_vec();
    pattern.extend_from_slice(b"/.rigforge-support.XXXXXX");
    let made = Command::new("mktemp")
        .arg(OsString::from_vec(pattern))
        .stdin(Stdio::null())
        .stderr(Stdio::inherit())
        .output();
    let partial = match made {
        Ok(out) if out.status.success() => {
            Partial(PathBuf::from(OsString::from_vec(trim_newlines(out.stdout))))
        }
        Ok(out) => return aborted(ctx, exit_code(out.status)),
        Err(_) => return aborted(ctx, 127),
    };
    let tar = Command::new("sh")
        .arg("-c")
        .arg(ARCHIVE)
        .arg("rigforge")
        .arg(&partial.0)
        .arg(&stage.0)
        .status();
    match tar {
        Ok(status) if status.success() => {}
        Ok(status) => return aborted(ctx, exit_code(status)),
        Err(_) => return aborted(ctx, 1),
    }
    let placed = fs::hard_link(&partial.0, &archive).is_ok()
        || (fs::symlink_metadata(&archive).is_err() && fs::rename(&partial.0, &archive).is_ok());
    if !placed {
        let mut msg = b"Could not create the bundle ".to_vec();
        msg.extend_from_slice(archive.as_os_str().as_bytes());
        msg.extend_from_slice(b" (it may already exist); nothing was overwritten.");
        return verbs::error(ctx, &msg);
    }
    drop(partial);

    let mut collected = b"Collected:".to_vec();
    for name in &ledger.collected {
        collected.push(b' ');
        collected.extend_from_slice(name.as_bytes());
    }
    let mut stdout = log_line(ctx.color, &collected);
    stdout.extend(log_line(
        ctx.color,
        "NOT collected: journalctl, shell history, unredacted configs, ./backups (tokens and pool passwords are redacted; pool user/wallet is masked to first-4\u{2026}last-4).".as_bytes(),
    ));
    let mut bundle = b"Bundle: ".to_vec();
    bundle.extend_from_slice(archive.as_os_str().as_bytes());
    stdout.extend(log_line(ctx.color, &bundle));
    stdout.extend(log_line(
        ctx.color,
        b"Review the extracted contents before attaching it to a public issue.",
    ));
    Outcome {
        stdout,
        stderr: Vec::new(),
        status: 0,
    }
}
