use crate::emit::pretty;
use crate::json::{Value, parse_all};
use crate::limits::CONFIG;
use crate::num::JqMode;
use crate::ops::{alt, raw_text};
use crate::text::{cmd_subst, jq_utf8};

pub const TUNING_FILES: [&str; 3] = [
    "tune-overrides.json",
    "rigforge-tune.json",
    "rigforge-bios.json",
];

const DYNAMIC_HOME: &str = "DYNAMIC_HOME";
const SYSTEM_ROOTS: &[&str] = &[
    "/",
    "/bin",
    "/boot",
    "/dev",
    "/etc",
    "/home",
    "/lib",
    "/lib64",
    "/media",
    "/mnt",
    "/opt",
    "/proc",
    "/root",
    "/run",
    "/sbin",
    "/srv",
    "/sys",
    "/tmp",
    "/usr",
    "/var",
    "/Applications",
    "/Library",
    "/System",
    "/Users",
    "/Volumes",
    "/private",
];

pub fn home_dir_raw(config: &[u8]) -> String {
    let Ok(docs) = parse_all(config, &CONFIG) else {
        return String::new();
    };
    let mut out = Vec::new();
    for doc in docs {
        let (Value::Obj(_) | Value::Null) = doc else {
            break;
        };
        let home = doc.get("HOME_DIR").cloned().unwrap_or(Value::Null);
        let shown = alt(home, Value::Str(String::from(DYNAMIC_HOME)));
        out.extend_from_slice(raw_text(&shown, JqMode::Literal).as_bytes());
    }
    String::from_utf8_lossy(&cmd_subst(&out)).into_owned()
}

fn is_clean_path(raw: &str) -> bool {
    raw.starts_with('/')
        && raw.len() > 1
        && raw
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'/' | b'-' | b'_'))
        && !raw.contains("..")
}

pub fn worker_root_for_home(raw: &str, state_dir: &str) -> Option<String> {
    if raw == DYNAMIC_HOME || raw.is_empty() || raw == "null" {
        return Some(format!("{state_dir}/data/worker"));
    }
    if !is_clean_path(raw) {
        return None;
    }
    let trimmed = raw.strip_suffix('/').unwrap_or(raw);
    let trimmed = if trimmed.is_empty() { "/" } else { trimmed };
    if SYSTEM_ROOTS.contains(&trimmed) {
        return None;
    }
    Some(format!("{raw}/worker"))
}

pub fn manifest(version: &[u8], host: &[u8], files: &[&str]) -> String {
    let value = Value::Obj(vec![
        (String::from("rigforge"), Value::Str(jq_utf8(version))),
        (String::from("source_host"), Value::Str(jq_utf8(host))),
        (
            String::from("files"),
            Value::Arr(files.iter().map(|f| Value::Str(String::from(*f))).collect()),
        ),
    ]);
    let mut text = pretty(&value, JqMode::Literal);
    text.push('\n');
    text
}

#[cfg(test)]
mod tests {
    use super::*;

    const STATE: &str = "/var/lib/rigforge";

    #[test]
    fn the_sentinel_empty_and_null_map_to_the_state_worker_folder() {
        for raw in ["DYNAMIC_HOME", "", "null"] {
            assert_eq!(
                worker_root_for_home(raw, STATE).as_deref(),
                Some("/var/lib/rigforge/data/worker"),
                "{raw}"
            );
        }
    }

    #[test]
    fn a_clean_absolute_path_gets_a_worker_folder_and_keeps_its_slash() {
        assert_eq!(
            worker_root_for_home("/data/rig", STATE).as_deref(),
            Some("/data/rig/worker")
        );
        assert_eq!(
            worker_root_for_home("/data/rig/", STATE).as_deref(),
            Some("/data/rig//worker")
        );
    }

    #[test]
    fn unclean_and_system_paths_fail_closed() {
        for raw in [
            "relative", "/a b", "/a/../b", "/etc", "/etc/", "/", "//", "/usr", "/Users", "/a;b",
            "/tmp/",
        ] {
            assert_eq!(worker_root_for_home(raw, STATE), None, "{raw}");
        }
        assert!(worker_root_for_home("/etc/rig", STATE).is_some());
    }

    #[test]
    fn home_dir_reads_like_jq_raw_output() {
        assert_eq!(home_dir_raw(br#"{"HOME_DIR":"/data/x"}"#), "/data/x");
        assert_eq!(home_dir_raw(br#"{}"#), "DYNAMIC_HOME");
        assert_eq!(home_dir_raw(br#"{"HOME_DIR":null}"#), "DYNAMIC_HOME");
        assert_eq!(home_dir_raw(br#"{"HOME_DIR":false}"#), "DYNAMIC_HOME");
        assert_eq!(home_dir_raw(br#"{"HOME_DIR":7}"#), "7");
        assert_eq!(home_dir_raw(br#"{"HOME_DIR":true}"#), "true");
        assert_eq!(home_dir_raw(b"null"), "DYNAMIC_HOME");
        assert_eq!(home_dir_raw(b"[1]"), "");
        assert_eq!(home_dir_raw(b"{"), "");
        assert_eq!(home_dir_raw(b""), "");
        assert_eq!(
            home_dir_raw(br#"{"HOME_DIR":"/a"} {"HOME_DIR":"/b"}"#),
            "/a\n/b"
        );
    }

    #[test]
    fn the_manifest_is_pretty_printed_like_jq() {
        assert_eq!(
            manifest(
                b"RigForge 1.2.3",
                b"rig-1",
                &["config.json", "tune-overrides.json"]
            ),
            "{\n  \"rigforge\": \"RigForge 1.2.3\",\n  \"source_host\": \"rig-1\",\n  \"files\": [\n    \"config.json\",\n    \"tune-overrides.json\"\n  ]\n}\n"
        );
    }
}
