use std::ffi::OsString;
use std::fmt;

use crate::json::{Value, parse_one};
use crate::limits::CONFIG;

pub const TOR_DEFAULT: &str = "127.0.0.1:9050";
pub const PROXY_KEY: &str = "tor_socks5";

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FetchError(pub String);

impl fmt::Display for FetchError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.0)
    }
}

impl std::error::Error for FetchError {}

fn fail<T>(message: String) -> Result<T, FetchError> {
    Err(FetchError(message))
}

pub fn validate_host_port(value: &str, label: &str, example: u16) -> Result<(), FetchError> {
    if value.contains('@') {
        return fail(format!(
            "{label} must be host:port, without a user name or password."
        ));
    }
    let (host, port) = match value.rsplit_once(':') {
        Some((host, port)) if !port.is_empty() && port.bytes().all(|b| b.is_ascii_digit()) => {
            (host, port)
        }
        _ => {
            return fail(format!(
                "{label} '{value}' must include a port, e.g. {value}:{example}."
            ));
        }
    };
    if port.len() > 5 {
        return fail(format!(
            "{label} port '{port}' in '{value}' has more than five digits; a port is 1-65535."
        ));
    }
    if !port.parse::<u32>().is_ok_and(|p| (1..=65535).contains(&p)) {
        return fail(format!(
            "{label} port must be between 1 and 65535 (got '{port}' in '{value}')."
        ));
    }
    if host.len() >= 2 && host.starts_with('[') && host.ends_with(']') {
        let inner = host.get(1..host.len() - 1).unwrap_or("");
        if inner.is_empty() || !inner.bytes().all(|b| b.is_ascii_hexdigit() || b == b':') {
            return fail(format!(
                "{label} '{value}' has an invalid IPv6 literal (use [addr]:port)."
            ));
        }
        return Ok(());
    }
    if !is_hostname(host) {
        return fail(format!(
            "{label} host '{host}' is not a valid hostname or IP."
        ));
    }
    Ok(())
}

fn is_hostname(host: &str) -> bool {
    let bytes = host.as_bytes();
    let edge = |b: &u8| b.is_ascii_alphanumeric();
    match (bytes.first(), bytes.last()) {
        (Some(first), Some(last)) if edge(first) && edge(last) => bytes
            .iter()
            .all(|b| b.is_ascii_alphanumeric() || *b == b'.' || *b == b'-'),
        _ => false,
    }
}

pub fn unreadable(source: &str) -> FetchError {
    FetchError(format!(
        "Cannot read tor_socks5 from {source} (unreadable or not a JSON object) — refusing to fetch without knowing whether a proxy is required."
    ))
}

pub fn resolve_proxy(
    config: Option<&[u8]>,
    source: &str,
    appliance: bool,
) -> Result<Option<String>, FetchError> {
    let Some(bytes) = config else {
        return Ok(None);
    };
    let unreadable = || unreadable(source);
    let document = parse_one(bytes, &CONFIG).map_err(|_| unreadable())?;
    if !matches!(document, Value::Obj(_)) {
        return Err(unreadable());
    }
    match document.get(PROXY_KEY) {
        None if appliance => Ok(Some(TOR_DEFAULT.to_owned())),
        None | Some(Value::Null) => Ok(None),
        Some(Value::Str(text)) => {
            let value = text.trim_end_matches('\n');
            if value.is_empty() {
                return fail("tor_socks5 is an empty string — remove the key, or give it a host:port such as 127.0.0.1:9050.".to_owned());
            }
            validate_host_port(value, PROXY_KEY, 9050)?;
            Ok(Some(value.to_owned()))
        }
        Some(_) => fail("tor_socks5 must be a host:port string such as 127.0.0.1:9050.".to_owned()),
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Spec {
    pub program: &'static str,
    pub args: Vec<OsString>,
    pub unset: Vec<&'static str>,
    pub set: Vec<(&'static str, &'static str)>,
}

fn uri(proxy: &str) -> String {
    format!("socks5h://{proxy}")
}

pub fn curl_spec(proxy: Option<&str>, rest: &[OsString]) -> Spec {
    let mut args = Vec::new();
    let mut unset = Vec::new();
    if let Some(proxy) = proxy {
        args.push(OsString::from("-q"));
        args.push(OsString::from("--proxy"));
        args.push(OsString::from(uri(proxy)));
        unset = vec!["NO_PROXY", "no_proxy"];
    }
    args.extend(rest.iter().cloned());
    Spec {
        program: "curl",
        args,
        unset,
        set: Vec::new(),
    }
}

pub fn git_spec(proxy: Option<&str>, rest: &[OsString]) -> Spec {
    let mut args = Vec::new();
    let mut unset = Vec::new();
    let mut set = Vec::new();
    if let Some(proxy) = proxy {
        let uri = uri(proxy);
        for option in [
            format!("http.proxy={uri}"),
            format!("remote.origin.proxy={uri}"),
            "protocol.allow=never".to_owned(),
            "protocol.https.allow=always".to_owned(),
        ] {
            args.push(OsString::from("-c"));
            args.push(OsString::from(option));
        }
        unset = vec!["NO_PROXY", "no_proxy"];
        set = vec![
            ("GIT_CONFIG_NOSYSTEM", "1"),
            ("HOME", "/nonexistent"),
            ("XDG_CONFIG_HOME", "/nonexistent"),
        ];
    }
    args.extend(rest.iter().cloned());
    Spec {
        program: "git",
        args,
        unset,
        set,
    }
}
