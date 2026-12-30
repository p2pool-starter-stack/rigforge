use std::ffi::OsString;
use std::fs;
use std::io::{BufRead, IsTerminal, Write};
use std::os::unix::ffi::{OsStrExt, OsStringExt};
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::process::{Command, ExitCode, Stdio};

use rigforge_core::backup::worker_root_for_home;
use rigforge_core::limits::CONFIG_BYTES;
use rigforge_core::num::jq_mode;
use rigforge_core::restore::{
    answer_is_yes, field_or_empty, keep_chars, old_home, over_limit, rewrite_home,
    unsafe_member_path,
};
use rigforge_core::text::cmd_subst;

use crate::backup_cmd::{Env, command_text, fail, info, joined, line, make_stage};

const BASH_CALL: &str = r#"set -Eeuo pipefail
p="$RIGFORGE_SCRIPT"
while [ "$p" = "$0" ]; do p="${p%rigforge.sh}./rigforge.sh"; done
source "$p"
set -Eeuo pipefail
CURRENT_STEP="running 'restore'"
trap on_err ERR
trap '[ -z "${RIGFORGE_STAGE:-}" ] || rm -rf "$RIGFORGE_STAGE"' EXIT
"$@""#;

fn warn(env: &Env<'_>, msg: &[u8]) {
    let _ = std::io::stderr()
        .lock()
        .write_all(&line(env, "WARN", "\\033[1;33m", msg));
}

fn script_path() -> Option<OsString> {
    std::env::var_os("RIGFORGE_SCRIPT").filter(|s| !s.is_empty())
}

fn read_capped(path: &Path) -> Option<Vec<u8>> {
    let mut data = Vec::new();
    let file = fs::File::open(path).ok()?;
    std::io::Read::read_to_end(
        &mut std::io::Read::take(file, CONFIG_BYTES as u64 + 1),
        &mut data,
    )
    .ok()?;
    Some(data)
}

fn bash_function(
    env: &Env<'_>,
    script: &OsString,
    stage: &Path,
    name: &str,
    args: &[&Path],
    quiet: bool,
) -> u8 {
    let mut cmd = Command::new("bash");
    cmd.arg("-c")
        .arg(BASH_CALL)
        .arg(OsString::from_vec(env.argv0.to_vec()))
        .arg(name)
        .args(args)
        .env("RIGFORGE_SCRIPT", script)
        .env_remove("RIGFORGE_STAGE");
    if !quiet {
        cmd.env("RIGFORGE_STAGE", stage);
    }
    if quiet {
        cmd.stdout(Stdio::null()).stderr(Stdio::null());
    }
    match cmd.status() {
        Ok(status) => status.code().map_or(1, |c| u8::try_from(c).unwrap_or(1)),
        Err(_) => 1,
    }
}

fn answer() -> Vec<u8> {
    let stdin = std::io::stdin();
    if stdin.is_terminal() {
        let _ = std::io::stderr()
            .lock()
            .write_all(b"Continue and overwrite? (y/N): ");
    }
    let mut text = Vec::new();
    let _ = stdin.lock().read_until(b'\n', &mut text);
    if text.last() == Some(&b'\n') {
        text.pop();
    }
    text
}

fn has_unsafe_member(dir: &Path) -> bool {
    let Ok(meta) = fs::symlink_metadata(dir) else {
        return false;
    };
    if meta.file_type().is_symlink() || (!meta.is_dir() && !meta.is_file()) {
        return true;
    }
    if meta.is_file() {
        return meta.nlink() > 1;
    }
    let Ok(entries) = fs::read_dir(dir) else {
        return false;
    };
    entries
        .filter_map(Result::ok)
        .any(|entry| has_unsafe_member(&entry.path()))
}

fn root_of(raw: &[u8], state: &str) -> Vec<u8> {
    let raw = String::from_utf8_lossy(raw);
    worker_root_for_home(&raw, state)
        .unwrap_or_default()
        .into_bytes()
}

fn to_path(bytes: Vec<u8>) -> PathBuf {
    PathBuf::from(OsString::from_vec(bytes))
}

pub fn run(env: &Env<'_>, args: &[Vec<u8>]) -> ExitCode {
    let mut assume_yes = false;
    let mut archive: Vec<u8> = Vec::new();
    for arg in args {
        if arg == b"-y" || arg == b"--yes" {
            assume_yes = true;
        } else if arg.first() == Some(&b'-') {
            return fail(
                env,
                &joined(&[
                    b"Unknown option for restore: '",
                    arg,
                    b"' (use -y|--yes). Run '",
                    env.argv0,
                    b" help'.",
                ]),
            );
        } else if archive.is_empty() {
            archive.clone_from(arg);
        }
    }
    if archive.is_empty() {
        return fail(
            env,
            &joined(&[
                b"Usage: ",
                env.argv0,
                b" restore [-y|--yes] <archive.tar.gz>",
            ]),
        );
    }
    let archive_path = to_path(archive.clone());
    if !archive_path.is_file() {
        return fail(env, &joined(&[b"Archive not found: ", &archive]));
    }

    warn(
        env,
        b"Restore will OVERWRITE config.json and any saved tuning (tune-overrides.json) on this machine.",
    );
    if !assume_yes && !answer_is_yes(&answer()) {
        info(env, b"Restore cancelled.");
        return ExitCode::SUCCESS;
    }

    let Some(script) = script_path() else {
        return fail(
            env,
            b"RIGFORGE_SCRIPT is not set; run restore through rigforge.sh.",
        );
    };
    let Some(stage) = make_stage() else {
        return fail(env, b"Could not create a staging directory.");
    };
    let not_a_backup = || {
        fail(
            env,
            &joined(&[
                b"Could not extract ",
                &archive,
                " \u{2014} is it a RigForge backup?".as_bytes(),
            ]),
        )
    };
    let listing = Command::new("tar")
        .arg("-tzf")
        .arg(&archive_path)
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .output();
    let names = match listing {
        Ok(out) if out.status.success() => cmd_subst(&out.stdout),
        _ => return not_a_backup(),
    };
    if unsafe_member_path(&names) {
        return fail(
            env,
            "Archive has a member path that is absolute or contains '..'; refusing it.".as_bytes(),
        );
    }
    let extracted = Command::new("tar")
        .arg("-xzf")
        .arg(&archive_path)
        .arg("-C")
        .arg(&stage.0)
        .args(["--no-same-owner", "--no-same-permissions"])
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .status();
    if !extracted.is_ok_and(|s| s.success()) {
        return not_a_backup();
    }
    if has_unsafe_member(&stage.0) {
        return fail(
            env,
            b"Archive has a member that is not a regular file or directory; refusing it.",
        );
    }
    let staged = stage.0.join("config.json");
    if !staged.is_file() {
        return fail(
            env,
            "Archive has no config.json \u{2014} not a RigForge backup.".as_bytes(),
        );
    }

    let state = String::from_utf8_lossy(env.state.as_bytes()).into_owned();
    let current_path = Path::new(env.state).join("config.json");
    let current = read_capped(&current_path).unwrap_or_default();
    if over_limit(&current) {
        return fail(
            env,
            &joined(&[
                b"Could not read ",
                current_path.as_os_str().as_bytes(),
                " \u{2014} it is too large for the native restore; run with RIGFORGE_IMPL=bash."
                    .as_bytes(),
            ]),
        );
    }
    let version = command_text("jq", &["--version"]).unwrap_or_default();
    let mode = jq_mode(&String::from_utf8_lossy(&version));
    let mut home = cmd_subst(&field_or_empty(&current, "HOME_DIR", mode));
    if worker_root_for_home(&String::from_utf8_lossy(&home), &state).is_none() {
        home.clear();
    }
    let home_text = String::from_utf8_lossy(&home).into_owned();
    let wr = worker_root_for_home(&home_text, &state).unwrap_or_default();

    let unreadable = || {
        fail(
            env,
            "Could not read the backup's config.json \u{2014} existing config left untouched."
                .as_bytes(),
        )
    };
    let Ok(backup_config) = read_capped(&staged).ok_or(()) else {
        return unreadable();
    };
    let old = keep_chars(&old_home(&backup_config, mode), b"._/-");
    let Some(rewritten) = rewrite_home(&backup_config, &home_text, mode) else {
        return unreadable();
    };
    let swap = stage.0.join("home.json");
    if fs::write(&swap, rewritten).is_err() || fs::rename(&swap, &staged).is_err() {
        return unreadable();
    }
    if fs::set_permissions(&staged, std::os::unix::fs::PermissionsExt::from_mode(0o600)).is_err() {
        return fail(env, b"Could not secure the staged config.json.");
    }
    if bash_function(
        env,
        &script,
        &stage.0,
        "_restore_validate",
        &[&staged],
        true,
    ) != 0
    {
        return fail(
            env,
            "Backup's config.json failed validation \u{2014} existing config left untouched."
                .as_bytes(),
        );
    }

    let old_trim = old.strip_suffix(b"/").unwrap_or(&old);
    if !old.is_empty()
        && root_of(old_trim, &state) != root_of(home.strip_suffix(b"/").unwrap_or(&home), &state)
    {
        warn(
            env,
            &joined(&[
                b"The backup's HOME_DIR '",
                &old,
                b"' is not kept; the restored config and tuning use this install's worker folder ",
                wr.as_bytes(),
                b".",
            ]),
        );
    }
    let manifest = read_capped(&stage.0.join("rigforge-backup.json")).unwrap_or_default();
    let source = keep_chars(&field_or_empty(&manifest, "source_host", mode), b"._:-");
    if !source.is_empty() {
        info(env, &joined(&[b"Backup was made on host: ", &source]));
    }

    let wr_path = PathBuf::from(&wr);
    let code = bash_function(
        env,
        &script,
        &stage.0,
        "_restore_commit",
        &[&stage.0, &wr_path],
        false,
    );
    ExitCode::from(code)
}
