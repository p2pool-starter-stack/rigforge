#![allow(clippy::expect_used, clippy::panic)]

use std::io::{Read, Write};
use std::net::{SocketAddr, TcpListener, TcpStream};
use std::path::PathBuf;
use std::process::{Command, Output};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::Duration;

const BIN: &str = env!("CARGO_BIN_EXE_rigforge-rs");

fn scratch(name: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!("rigforge-fetch-{}-{name}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).expect("scratch dir");
    dir
}

fn write_config(dir: &std::path::Path, body: &str) -> PathBuf {
    let path = dir.join("config.json");
    std::fs::write(&path, body).expect("config");
    path
}

fn fetch(config: &std::path::Path, sub: &str, args: &[&str], appliance: bool) -> Output {
    let mut command = Command::new(BIN);
    command.arg("fetch").arg(sub).arg(config).args(args);
    for name in [
        "ALL_PROXY",
        "all_proxy",
        "HTTP_PROXY",
        "http_proxy",
        "HTTPS_PROXY",
        "https_proxy",
        "NO_PROXY",
        "no_proxy",
    ] {
        command.env_remove(name);
    }
    command.env("RIGFORGE_APPLIANCE", if appliance { "1" } else { "0" });
    command.output().expect("rigforge-rs runs")
}

fn closed_port() -> u16 {
    let listener = TcpListener::bind("127.0.0.1:0").expect("bind");
    listener.local_addr().expect("addr").port()
}

fn text(bytes: &[u8]) -> String {
    String::from_utf8_lossy(bytes).into_owned()
}

#[test]
fn an_invalid_config_refuses_the_fetch_with_status_one_and_runs_nothing() {
    let dir = scratch("invalid");
    let origin = sink();
    let url = format!("http://{}/", origin.addr);
    for body in [
        "{bad",
        r#"{"tor_socks5":"socks5://x:9050"}"#,
        r#"{"tor_socks5":""}"#,
        r#"{"tor_socks5":9050}"#,
    ] {
        let config = write_config(&dir, body);
        let out = run_curl(&config, &url);
        assert_eq!(out.status.code(), Some(1), "{body}");
        assert_eq!(text(&out.stdout), "");
        let err = text(&out.stderr);
        assert!(
            err.starts_with("[ERROR] ") && err.contains("tor_socks5"),
            "{err}"
        );
    }
    assert_eq!(origin.hits.load(Ordering::SeqCst), 0);
}

#[test]
fn an_unreadable_config_names_its_path() {
    let dir = scratch("path");
    let config = write_config(&dir, "{bad");
    let out = fetch(&config, "curl", &["http://127.0.0.1:1/"], false);
    assert_eq!(out.status.code(), Some(1));
    assert!(text(&out.stderr).contains(config.to_string_lossy().as_ref()));
}

#[test]
fn a_missing_config_refuses_the_fetch_instead_of_going_direct() {
    let dir = scratch("missing");
    let origin = sink();
    let url = format!("http://{}/", origin.addr);
    let out = run_curl(&dir.join("absent.json"), &url);
    assert_eq!(out.status.code(), Some(1));
    assert!(text(&out.stderr).contains("Cannot read tor_socks5"));
    let out = fetch(&dir.join("absent.json"), "git", &["--version"], false);
    assert_eq!(out.status.code(), Some(1));
    assert_eq!(origin.hits.load(Ordering::SeqCst), 0);
}

#[test]
fn a_required_proxy_that_is_no_longer_configured_refuses_instead_of_going_direct() {
    let dir = scratch("required");
    let origin = sink();
    let url = format!("http://{}/", origin.addr);
    for body in [r#"{"pools":[]}"#, r#"{"tor_socks5":null}"#] {
        let config = write_config(&dir, body);
        let out = fetch(
            &config,
            "curl",
            &["--require-proxy", "-sS", "--max-time", "10", &url],
            false,
        );
        assert_eq!(out.status.code(), Some(1), "{body}");
        assert!(text(&out.stderr).contains("refusing to fetch without the proxy"));
        let out = fetch(&config, "git", &["--require-proxy", "--version"], false);
        assert_eq!(out.status.code(), Some(1), "{body}");
    }
    assert_eq!(origin.hits.load(Ordering::SeqCst), 0);
    let config = write_config(
        &dir,
        &format!(r#"{{"tor_socks5":"127.0.0.1:{}"}}"#, closed_port()),
    );
    let out = fetch(
        &config,
        "curl",
        &["--require-proxy", "-sS", "--max-time", "10", &url],
        false,
    );
    assert!(!out.status.success());
    assert!(!text(&out.stderr).contains("refusing to fetch without the proxy"));
    assert_eq!(origin.hits.load(Ordering::SeqCst), 0);
}

#[test]
fn the_appliance_default_proxy_fails_closed_when_nothing_listens() {
    let dir = scratch("appliance");
    let origin = sink();
    let url = format!("http://{}/", origin.addr);
    let config = write_config(&dir, r#"{"pools":[]}"#);
    let out = fetch(&config, "curl", &["-sS", "--max-time", "10", &url], true);
    assert!(!out.status.success());
    assert_eq!(origin.hits.load(Ordering::SeqCst), 0);
    let opted_out = write_config(&dir, r#"{"tor_socks5":null}"#);
    let out = fetch(&opted_out, "curl", &["-sS", "--max-time", "10", &url], true);
    assert!(out.status.success(), "{}", text(&out.stderr));
    assert_eq!(origin.hits.load(Ordering::SeqCst), 1);
}

#[test]
fn an_unknown_subcommand_or_missing_argument_is_a_usage_error() {
    let dir = scratch("usage");
    let config = write_config(&dir, "{}");
    assert_eq!(fetch(&config, "bogus", &[], false).status.code(), Some(2));
    let out = Command::new(BIN).arg("fetch").output().expect("runs");
    assert_eq!(out.status.code(), Some(2));
}

struct Sink {
    addr: SocketAddr,
    hits: Arc<AtomicUsize>,
}

fn sink() -> Sink {
    let listener = TcpListener::bind("127.0.0.1:0").expect("bind");
    let addr = listener.local_addr().expect("addr");
    let hits = Arc::new(AtomicUsize::new(0));
    let seen = Arc::clone(&hits);
    thread::spawn(move || {
        for stream in listener.incoming() {
            let Ok(mut stream) = stream else { break };
            seen.fetch_add(1, Ordering::SeqCst);
            let mut buf = [0u8; 1024];
            let _ = stream.read(&mut buf);
            let _ = stream.write_all(b"HTTP/1.0 200 OK\r\nContent-Length: 2\r\n\r\nok");
        }
    });
    Sink { addr, hits }
}

fn run_curl(config: &std::path::Path, url: &str) -> Output {
    fetch(config, "curl", &["-sS", "--max-time", "10", url], false)
}

#[test]
fn a_down_proxy_fails_the_fetch_and_never_reaches_the_origin() {
    let dir = scratch("down");
    let origin = sink();
    let url = format!("http://{}/", origin.addr);

    let direct = write_config(&dir, r#"{"pools":[]}"#);
    let control = run_curl(&direct, &url);
    assert!(control.status.success(), "{}", text(&control.stderr));
    assert_eq!(text(&control.stdout), "ok");
    assert_eq!(origin.hits.load(Ordering::SeqCst), 1);

    let proxied = write_config(
        &dir,
        &format!(r#"{{"tor_socks5":"127.0.0.1:{}"}}"#, closed_port()),
    );
    let out = run_curl(&proxied, &url);
    assert!(!out.status.success(), "a down proxy must fail the fetch");
    assert_eq!(text(&out.stdout), "");
    assert_eq!(
        origin.hits.load(Ordering::SeqCst),
        1,
        "no direct connection may follow a proxy failure"
    );
}

#[test]
fn the_proxy_is_asked_to_resolve_the_hostname() {
    let dir = scratch("socks");
    let listener = TcpListener::bind("127.0.0.1:0").expect("bind");
    let port = listener.local_addr().expect("addr").port();
    let seen: Arc<Mutex<Vec<(u8, String)>>> = Arc::new(Mutex::new(Vec::new()));
    let log = Arc::clone(&seen);
    thread::spawn(move || {
        for stream in listener.incoming() {
            let Ok(stream) = stream else { break };
            let _ = socks_refuse(stream, &log);
        }
    });
    let config = write_config(&dir, &format!(r#"{{"tor_socks5":"127.0.0.1:{port}"}}"#));
    let out = run_curl(&config, "http://unresolvable-name.invalid:8080/");
    assert!(!out.status.success());
    thread::sleep(Duration::from_millis(200));
    let seen = seen.lock().expect("lock");
    assert_eq!(
        seen.as_slice(),
        [(3u8, "unresolvable-name.invalid".to_owned())],
        "the proxy must receive the name (SOCKS5 domain address type), not an address"
    );
}

fn socks_refuse(mut stream: TcpStream, log: &Mutex<Vec<(u8, String)>>) -> std::io::Result<()> {
    let mut head = [0u8; 2];
    stream.read_exact(&mut head)?;
    let mut methods = vec![0u8; usize::from(head[1])];
    stream.read_exact(&mut methods)?;
    stream.write_all(&[5, 0])?;
    let mut request = [0u8; 4];
    stream.read_exact(&mut request)?;
    let atyp = request[3];
    let mut name = String::new();
    if atyp == 3 {
        let mut len = [0u8; 1];
        stream.read_exact(&mut len)?;
        let mut host = vec![0u8; usize::from(len[0])];
        stream.read_exact(&mut host)?;
        name = String::from_utf8_lossy(&host).into_owned();
    }
    if let Ok(mut log) = log.lock() {
        log.push((atyp, name));
    }
    stream.write_all(&[5, 5, 0, 1, 0, 0, 0, 0, 0, 0])
}
