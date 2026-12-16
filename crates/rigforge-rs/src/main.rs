#![forbid(unsafe_code)]

mod fetch_cmd;

use std::ffi::OsString;
use std::io::Write;
use std::process::ExitCode;

fn main() -> ExitCode {
    let args: Vec<OsString> = std::env::args_os().skip(1).collect();
    if args.first().is_some_and(|arg| arg == "fetch") {
        return fetch_cmd::run(args.get(1..).unwrap_or_default());
    }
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
