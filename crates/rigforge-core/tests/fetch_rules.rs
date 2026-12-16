#![allow(clippy::expect_used, clippy::panic)]

use std::ffi::OsString;

use rigforge_core::fetch::{curl_spec, git_spec, resolve_proxy, validate_host_port};

fn resolve(json: &str, appliance: bool) -> Result<Option<String>, String> {
    resolve_proxy(Some(json.as_bytes()), "c.json", appliance).map_err(|e| e.to_string())
}

fn words(list: &[&str]) -> Vec<OsString> {
    list.iter().map(OsString::from).collect()
}

fn texts(list: &[OsString]) -> Vec<&str> {
    list.iter().map(|a| a.to_str().expect("utf-8")).collect()
}

#[test]
fn a_missing_config_or_an_unset_key_means_no_proxy() {
    assert_eq!(resolve_proxy(None, "c.json", false), Ok(None));
    assert_eq!(resolve_proxy(None, "c.json", true), Ok(None));
    assert_eq!(resolve(r#"{"pools":[]}"#, false), Ok(None));
    assert_eq!(resolve(r#"{"tor_socks5":null}"#, false), Ok(None));
}

#[test]
fn the_appliance_defaults_to_local_tor_unless_the_key_is_set_or_null() {
    assert_eq!(
        resolve(r#"{"pools":[]}"#, true),
        Ok(Some("127.0.0.1:9050".to_owned()))
    );
    assert_eq!(resolve(r#"{"tor_socks5":null}"#, true), Ok(None));
    assert_eq!(
        resolve(r#"{"tor_socks5":"127.0.0.1:9150"}"#, true),
        Ok(Some("127.0.0.1:9150".to_owned()))
    );
}

#[test]
fn accepted_proxies_are_returned_verbatim() {
    for good in [
        "127.0.0.1:9050",
        "[::1]:9050",
        "tor.example:1",
        "abcdefghijklmnop.onion:65535",
        "a:00009",
    ] {
        let json = format!(r#"{{"tor_socks5":"{good}"}}"#);
        assert_eq!(resolve(&json, false), Ok(Some(good.to_owned())), "{good}");
    }
}

#[test]
fn a_config_that_cannot_be_read_is_refused_never_read_as_no_proxy() {
    for bad in ["{bad", "", "[]", "\"x\"", "null", "{} {}"] {
        for appliance in [false, true] {
            let err = resolve(bad, appliance).expect_err(bad);
            assert!(
                err.contains("Cannot read tor_socks5 from c.json"),
                "{bad}: {err}"
            );
        }
    }
}

#[test]
fn an_invalid_key_value_is_refused_and_names_the_key() {
    for bad in [
        r#""socks5://127.0.0.1:9050""#,
        r#""""#,
        "9050",
        r#""127.0.0.1""#,
        r#""h:99999""#,
        r#""h:123456""#,
        r#""h:0""#,
        r#""<proxy>:9050""#,
        r#"["127.0.0.1:9050"]"#,
        r#""user@h:9050""#,
        r#""[zz]:9050""#,
        r#""[]:9050""#,
        r#"":9050""#,
        r#"".h:9050""#,
        r#""h-:9050""#,
        r#""h :9050""#,
        "true",
    ] {
        for appliance in [false, true] {
            let json = format!(r#"{{"tor_socks5":{bad}}}"#);
            let err = resolve(&json, appliance).expect_err(bad);
            assert!(err.contains("tor_socks5"), "{bad}: {err}");
        }
    }
}

#[test]
fn validation_messages_match_the_shell_helper() {
    let check = |v: &str| validate_host_port(v, "L", 9050).expect_err(v).to_string();
    assert_eq!(
        check("a@b:1"),
        "L must be host:port, without a user name or password."
    );
    assert_eq!(check("h"), "L 'h' must include a port, e.g. h:9050.");
    assert_eq!(
        check("h:123456"),
        "L port '123456' in 'h:123456' has more than five digits; a port is 1-65535."
    );
    assert_eq!(
        check("h:70000"),
        "L port must be between 1 and 65535 (got '70000' in 'h:70000')."
    );
    assert_eq!(
        check("[x]:1"),
        "L '[x]:1' has an invalid IPv6 literal (use [addr]:port)."
    );
    assert_eq!(
        check("a b:1"),
        "L host 'a b' is not a valid hostname or IP."
    );
}

#[test]
fn curl_with_a_proxy_asks_the_proxy_to_resolve_and_drops_no_proxy() {
    let spec = curl_spec(Some("127.0.0.1:9050"), &words(&["-fsS", "https://h/"]));
    assert_eq!(spec.program, "curl");
    assert_eq!(
        texts(&spec.args),
        [
            "-q",
            "--proxy",
            "socks5h://127.0.0.1:9050",
            "-fsS",
            "https://h/"
        ]
    );
    assert_eq!(spec.unset, ["NO_PROXY", "no_proxy"]);
    assert!(spec.set.is_empty());
}

#[test]
fn curl_without_a_proxy_is_passed_through_untouched() {
    let spec = curl_spec(None, &words(&["-fsS", "https://h/"]));
    assert_eq!(texts(&spec.args), ["-fsS", "https://h/"]);
    assert!(spec.unset.is_empty() && spec.set.is_empty());
}

#[test]
fn git_with_a_proxy_pins_https_only_and_ignores_ambient_config() {
    let spec = git_spec(Some("[::1]:9050"), &words(&["clone", "https://h/r.git"]));
    assert_eq!(spec.program, "git");
    assert_eq!(
        texts(&spec.args),
        [
            "-c",
            "http.proxy=socks5h://[::1]:9050",
            "-c",
            "remote.origin.proxy=socks5h://[::1]:9050",
            "-c",
            "protocol.allow=never",
            "-c",
            "protocol.https.allow=always",
            "clone",
            "https://h/r.git"
        ]
    );
    assert_eq!(spec.unset, ["NO_PROXY", "no_proxy"]);
    assert_eq!(
        spec.set,
        [
            ("GIT_CONFIG_NOSYSTEM", "1"),
            ("HOME", "/nonexistent"),
            ("XDG_CONFIG_HOME", "/nonexistent")
        ]
    );
}

#[test]
fn git_without_a_proxy_is_passed_through_untouched() {
    let spec = git_spec(None, &words(&["fetch", "origin"]));
    assert_eq!(texts(&spec.args), ["fetch", "origin"]);
    assert!(spec.unset.is_empty() && spec.set.is_empty());
}
