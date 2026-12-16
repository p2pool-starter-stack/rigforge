use std::ffi::OsString;
use std::io::Write;
use std::os::unix::process::CommandExt;
use std::path::Path;
use std::process::{Command, ExitCode};

use rigforge_core::fetch::{FetchError, Spec, curl_spec, git_spec, resolve_proxy, unreadable};

fn report(message: &str) -> ExitCode {
    let _ = writeln!(std::io::stderr(), "[ERROR] {message}");
    ExitCode::FAILURE
}

fn proxy_for(config: &Path) -> Result<Option<String>, FetchError> {
    let appliance = std::env::var_os("RIGFORGE_APPLIANCE").is_some_and(|v| v == "1");
    let source = config.to_string_lossy();
    if !config.is_file() {
        return Err(unreadable(&source));
    }
    let bytes = std::fs::read(config).map_err(|_| unreadable(&source))?;
    resolve_proxy(Some(&bytes), &source, appliance)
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
    let mut rest: Vec<OsString> = args.cloned().collect();
    let required = rest.first().is_some_and(|a| a == "--require-proxy");
    if required {
        rest.remove(0);
    }
    let proxy = match proxy_for(Path::new(config)) {
        Ok(proxy) => proxy,
        Err(error) => return report(&error.to_string()),
    };
    if required && proxy.is_none() {
        return report(&format!(
            "tor_socks5 is no longer set in {} — refusing to fetch without the proxy.",
            Path::new(config).display()
        ));
    }
    match sub.to_str() {
        Some("curl") => replace_process(&curl_spec(proxy.as_deref(), &rest)),
        Some("git") => replace_process(&git_spec(proxy.as_deref(), &rest)),
        _ => usage(),
    }
}

fn usage() -> ExitCode {
    let _ = writeln!(
        std::io::stderr(),
        "usage: rigforge-rs fetch (curl|git) <config.json> [--require-proxy] [args...]"
    );
    ExitCode::from(2)
}
