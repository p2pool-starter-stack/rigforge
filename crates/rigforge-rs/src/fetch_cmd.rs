use std::ffi::OsString;
use std::io::Write;
use std::os::unix::process::CommandExt;
use std::path::Path;
use std::process::{Command, ExitCode};

use rigforge_core::fetch::{FetchError, Spec, curl_spec, git_spec, resolve_proxy};

fn report(message: &str) -> ExitCode {
    let _ = writeln!(std::io::stderr(), "[ERROR] {message}");
    ExitCode::FAILURE
}

fn proxy_for(config: &Path) -> Result<Option<String>, FetchError> {
    let appliance = std::env::var_os("RIGFORGE_APPLIANCE").is_some_and(|v| v == "1");
    if !config.is_file() {
        return resolve_proxy(None, appliance);
    }
    let bytes = std::fs::read(config).map_err(|_| {
        FetchError(
            "Cannot read tor_socks5 from config.json (unreadable or not a JSON object) — refusing to fetch without knowing whether a proxy is required."
                .to_owned(),
        )
    })?;
    resolve_proxy(Some(&bytes), appliance)
}

fn replace_process(spec: &Spec) -> ExitCode {
    let mut command = Command::new(spec.program);
    command.args(&spec.args);
    for name in &spec.unset {
        command.env_remove(name);
    }
    for (name, value) in &spec.set {
        command.env(name, value);
    }
    let error = command.exec();
    let _ = writeln!(
        std::io::stderr(),
        "[ERROR] cannot run {}: {error}",
        spec.program
    );
    ExitCode::from(127)
}

pub fn run(args: &[OsString]) -> ExitCode {
    let mut args = args.iter();
    let (Some(sub), Some(config)) = (args.next(), args.next()) else {
        return usage();
    };
    let rest: Vec<OsString> = args.cloned().collect();
    let proxy = match proxy_for(Path::new(config)) {
        Ok(proxy) => proxy,
        Err(error) => return report(&error.to_string()),
    };
    match sub.to_str() {
        Some("proxy") if rest.is_empty() => {
            if let Some(proxy) = proxy
                && writeln!(std::io::stdout().lock(), "{proxy}").is_err()
            {
                return ExitCode::FAILURE;
            }
            ExitCode::SUCCESS
        }
        Some("curl") => replace_process(&curl_spec(proxy.as_deref(), &rest)),
        Some("git") => replace_process(&git_spec(proxy.as_deref(), &rest)),
        _ => usage(),
    }
}

fn usage() -> ExitCode {
    let _ = writeln!(
        std::io::stderr(),
        "usage: rigforge-rs fetch (proxy|curl|git) <config.json> [args...]"
    );
    ExitCode::from(2)
}
