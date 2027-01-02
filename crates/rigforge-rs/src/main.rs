#![forbid(unsafe_code)]

mod backup_cmd;
mod fetch_cmd;
mod regular;
mod restore_cmd;
mod sudo_handover;
mod support_cmd;
mod support_collect;

use std::ffi::OsString;
use std::fs::File;
use std::io::{IsTerminal, Read, Write};
use std::os::unix::ffi::{OsStrExt, OsStringExt};
use std::path::{Path, PathBuf};
use std::process::ExitCode;

use rigforge_core::verbs::{self, Context};

const VERSION_FILE_CAP: u64 = 65536;

fn main() -> ExitCode {
    let mut argv = std::env::args_os();
    let argv0 = argv.next().unwrap_or_default();
    let rest: Vec<OsString> = argv.collect();
    if rest.first().is_some_and(|arg| arg == "fetch") {
        return fetch_cmd::run(rest.get(1..).unwrap_or_default());
    }
    let home = std::env::var_os("RIGFORGE_HOME").filter(|h| !h.is_empty());

    let Some(home) = home else {
        return standalone(rest);
    };
    let lib = std::env::var_os("RIGFORGE_LIB")
        .filter(|l| !l.is_empty())
        .unwrap_or_else(|| home.clone());
    let args: Vec<Vec<u8>> = rest.into_iter().map(OsStringExt::into_vec).collect();
    if args
        .first()
        .is_some_and(|verb| verb == b"backup" || verb == b"restore")
    {
        let state = std::env::var_os("RIGFORGE_STATE")
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| home.clone());
        let no_color = std::env::var_os("NO_COLOR");
        let env = backup_cmd::Env {
            argv0: argv0.as_bytes(),
            lib: &lib,
            state: &state,
            color: verbs::use_color(
                std::io::stdout().is_terminal(),
                no_color.as_deref().map(OsStrExt::as_bytes),
            ),
        };
        let rest = args.get(1..).unwrap_or_default();
        if args.first().is_some_and(|verb| verb == b"restore") {
            return restore_cmd::run(&env, rest);
        }
        return backup_cmd::run(&env, rest);
    }
    let support = args.first().is_some_and(|verb| verb == b"support-bundle");
    let needs_version = support
        || args.first().is_some_and(|verb| {
            matches!(verb.as_slice(), b"version" | b"--version" | b"-v")
                && args.get(1).is_none_or(Vec::is_empty)
        });
    let version_file = if needs_version {
        match read_version_file(PathBuf::from(&lib)) {
            Ok(text) => text,
            Err(()) if support => None,
            Err(()) => {
                let _ = writeln!(std::io::stderr(), "rigforge-rs: cannot read VERSION");
                return ExitCode::FAILURE;
            }
        }
    } else {
        None
    };
    let no_color = std::env::var_os("NO_COLOR");
    let color = verbs::use_color(
        std::io::stdout().is_terminal(),
        no_color.as_deref().map(OsStrExt::as_bytes),
    );
    let ctx = Context {
        argv0: argv0.as_bytes(),
        color,
        version_file: version_file.as_deref(),
    };
    let state = std::env::var_os("RIGFORGE_STATE")
        .filter(|s| !s.is_empty())
        .map_or_else(|| PathBuf::from(&home), PathBuf::from);
    let outcome = if support {
        let script = std::env::var_os("RIGFORGE_SCRIPT")
            .filter(|s| !s.is_empty())
            .map_or_else(|| Path::new(&lib).join("rigforge.sh"), PathBuf::from);
        let paths = support_cmd::Paths {
            script: &script,
            state: &state,
        };
        Some(support_cmd::run(&ctx, &paths, &args))
    } else {
        verbs::run(&ctx, &args)
    };
    let Some(outcome) = outcome else {
        let _ = writeln!(
            std::io::stderr(),
            "rigforge-rs: this verb is not implemented natively; run it through rigforge.sh"
        );
        return ExitCode::from(2);
    };
    let wrote = std::io::stdout().lock().write_all(&outcome.stdout).is_ok()
        && std::io::stderr().lock().write_all(&outcome.stderr).is_ok();
    if !wrote && outcome.status == 0 {
        return ExitCode::FAILURE;
    }
    ExitCode::from(outcome.status)
}

fn read_version_file(lib: PathBuf) -> Result<Option<Vec<u8>>, ()> {
    let path = lib.join("VERSION");
    if !std::fs::metadata(&path).is_ok_and(|m| m.is_file()) {
        return Ok(None);
    }
    let mut text = Vec::new();
    File::open(&path)
        .and_then(|f| f.take(VERSION_FILE_CAP).read_to_end(&mut text))
        .map_err(|_| ())?;
    Ok(Some(text))
}

fn standalone(args: Vec<OsString>) -> ExitCode {
    if !rigforge_core::is_version_request(args) {
        let _ = writeln!(std::io::stderr(), "usage: rigforge-rs --version");
        return ExitCode::from(2);
    }
    let line = rigforge_core::version_line("rigforge-rs", env!("RIGFORGE_VERSION"));
    match writeln!(std::io::stdout().lock(), "{line}") {
        Ok(()) => ExitCode::SUCCESS,
        Err(_) => ExitCode::FAILURE,
    }
}
