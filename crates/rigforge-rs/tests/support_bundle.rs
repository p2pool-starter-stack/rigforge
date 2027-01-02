#![allow(clippy::expect_used, clippy::panic, clippy::indexing_slicing)]

mod support_common;

use std::fs;
use std::os::unix::fs::PermissionsExt;

use support_common::*;

#[test]
fn a_full_bundle_matches_bash_and_hides_every_secret() {
    let rig = Rig::new("full", FULL);
    populate(&rig);
    let (out, _bash, rust) = assert_same_outcome(&rig, "full");
    assert_eq!(out.status.code(), Some(0));
    for (name, body) in &rust.members {
        for secret in SECRETS {
            assert!(!text(body).contains(secret), "{secret} leaked into {name}");
        }
    }
    let manifest = text(&rust.members["manifest.json"]);
    for member in [
        "version.txt",
        "doctor.txt",
        "config.redacted.json",
        "xmrig-config.redacted.json",
        "xmrig-logging.json",
        "xmrig.log.tail",
        "rigforge-bench.json",
        "tune-overrides.json",
        "rigforge-tune.json",
        "xmrig.service",
        "rigforge-autotune.timer",
        "system.txt",
    ] {
        assert!(rust.members.contains_key(member), "{member} missing");
        assert!(manifest.contains(member), "{member} not in the manifest");
    }
    assert_eq!(text(&rust.members["xmrig.log.tail"]).lines().count(), 500);
    assert!(text(&rust.members["config.redacted.json"]).contains("4AbC\u{2026}xyz9"));
    assert!(manifest.contains("xmrig-topology.xml(miner-not-built)"));
    assert!(
        text(&out.stdout).contains("Review the extracted contents before attaching it"),
        "closing line"
    );
}

#[test]
fn empty_and_multi_document_configs_behave_like_jq() {
    let empty = Rig::new("empty", "");
    populate(&empty);
    empty.put("config.json", "");
    let (_, _, rust) = assert_same_outcome(&empty, "empty");
    assert_eq!(rust.members["config.redacted.json"], b"");
    assert!(text(&rust.members["manifest.json"]).contains("\"config.redacted.json\""));

    let multi = Rig::new("multi", FULL);
    populate(&multi);
    multi.put(
        "home/worker/xmrig/build/config.json",
        r#"{"ACCESS_TOKEN":"FAKETOKEN_ce7a11"} {"http":{"access-token":"FAKEHTTPTOKEN_77aa"},"pools":[{"user":"4AbCdEfGh1234567890abcdefFAKEWALLETxyz9","pass":"FAKEPASS_b0a7"}]}"#,
    );
    let (_, _, rust) = assert_same_outcome(&multi, "multi");
    let body = text(&rust.members["xmrig-config.redacted.json"]);
    assert_eq!(body.matches("<redacted>").count(), 3, "{body}");
    for secret in SECRETS {
        assert!(!body.contains(secret), "{secret} leaked");
    }

    let two = Rig::new("two-main", "");
    populate(&two);
    two.put("config.json", "{} {}");
    let bash = two.run("bash", &["support-bundle"]);
    let rust = two.run("rust", &["support-bundle"]);
    assert_eq!(bash.status.code(), rust.status.code());
    assert_eq!(text(&bash.stderr), text(&rust.stderr));
    assert!(two.archives().is_empty());
}

#[test]
fn unparseable_configs_are_skipped_not_shipped() {
    for (name, body) in [
        ("garbage", "this is NOT json {{{\n"),
        ("array", "[1]"),
        ("tail", "{} {bad"),
    ] {
        let rig = Rig::new(&format!("bad-{name}"), FULL);
        populate(&rig);
        rig.put("home/worker/xmrig/build/config.json", body);
        rig.put("home/worker/rigforge-bench.json", "not json");
        let (_, _, rust) = assert_same_outcome(&rig, name);
        assert!(
            !rust.members.contains_key("xmrig-config.redacted.json"),
            "{name}"
        );
        let manifest = text(&rust.members["manifest.json"]);
        assert!(
            manifest.contains("xmrig-config.redacted.json(unparseable)"),
            "{name}"
        );
        assert!(
            manifest.contains("rigforge-bench.json(absent-or-invalid)"),
            "{name}"
        );
    }
    let rig = Rig::new("bad-main", FULL);
    populate(&rig);
    rig.put("config.json", "{\"HOME_DIR\":\"@ROOT@/home\"} garbage");
    let (_, _, rust) = assert_same_outcome(&rig, "bad main config");
    assert!(!rust.members.contains_key("config.redacted.json"));
}

#[test]
fn the_non_linux_branch_collects_system_info_like_bash() {
    let rig = Rig::new("darwin", FULL);
    populate(&rig);
    rig.stub(
        "uname",
        "if [ \"$1\" = -s ]; then echo Darwin; else echo Darwin-stub; fi",
    );
    rig.stub("sysctl", "echo \"sysctl $*\"");
    let (_, bash, rust) = assert_same_outcome(&rig, "darwin");
    assert_eq!(bash.members["system.txt"], rust.members["system.txt"]);
    assert!(text(&rust.members["system.txt"]).contains("sysctl -n hw.memsize"));
}

#[test]
fn an_unreadable_build_config_ships_nothing_that_bash_would_not() {
    use std::fs;
    use std::os::unix::fs::PermissionsExt;
    let rig = Rig::new("unreadable", FULL);
    populate(&rig);
    let built = rig.root.join("home/worker/xmrig/build/config.json");
    fs::set_permissions(&built, fs::Permissions::from_mode(0o000)).expect("chmod");
    let (bash_out, bash) = rig.bundle("bash");
    let (rust_out, rust) = rig.bundle("rust");
    assert_eq!(bash_out.status.code(), rust_out.status.code());
    let (bash, rust) = (bash.expect("bash bundle"), rust.expect("rust bundle"));
    assert_eq!(
        bash.members.keys().collect::<Vec<_>>(),
        rust.members.keys().collect::<Vec<_>>()
    );
    assert_eq!(stable_members(&bash), stable_members(&rust));
    for (name, body) in &rust.members {
        for secret in SECRETS {
            assert!(!text(body).contains(secret), "{secret} leaked into {name}");
        }
    }
    fs::set_permissions(&built, fs::Permissions::from_mode(0o600)).expect("chmod back");
}

#[test]
fn a_valid_config_padded_past_the_parser_limit_is_redacted_like_bash() {
    let rig = Rig::new("padded", FULL);
    populate(&rig);
    let padded = format!("{{}}{}", " ".repeat(1_048_575));
    assert_eq!(padded.len(), 1_048_577);
    rig.put("config.json", &padded);
    let (_, _, rust) = assert_same_outcome(&rig, "padded");
    assert_eq!(rust.members["config.redacted.json"], b"{}\n");
    let manifest = text(&rust.members["manifest.json"]);
    assert!(manifest.contains("\"config.redacted.json\""), "{manifest}");
    assert!(!manifest.contains("config.redacted.json(unparseable)"));
}

#[test]
fn the_exported_topology_is_collected_like_bash() {
    let rig = Rig::new("topology", FULL);
    populate(&rig);
    rig.put(
        "home/worker/xmrig/build/xmrig",
        "#!/bin/sh\n[ \"$1\" = --help ] && echo \"  --export-topology\" && exit 0\nout=\"$(cd \"$(dirname \"$0\")\" && pwd)/topology.xml\"\necho \"<topology/>\" >\"$out\"\n",
    );
    {
        use std::os::unix::fs::PermissionsExt;
        let miner = rig.root.join("home/worker/xmrig/build/xmrig");
        std::fs::set_permissions(&miner, std::fs::Permissions::from_mode(0o755)).expect("chmod");
    }
    let (_, _, rust) = assert_same_outcome(&rig, "topology");
    assert_eq!(rust.members["xmrig-topology.xml"], b"<topology/>\n");
    let manifest = text(&rust.members["manifest.json"]);
    assert!(manifest.contains("\"xmrig-topology.xml\""), "{manifest}");
    assert!(!manifest.contains("xmrig-topology.xml("), "{manifest}");
}

const LOGGING_CHOWN: &str = "printf 'chown %s\\n' \"$*\" >>\"$CHOWN_LOG\"";
const REFUSING_CHOWN: &str = "printf 'chown %s\\n' \"$*\" >>\"$CHOWN_LOG\"; exit 1";

fn handover_run(
    name: &str,
    sudo_user: Option<&str>,
    ln_blocked: bool,
    uid: &str,
    chown_body: &str,
) -> (u32, String, String) {
    let rig = Rig::new(name, FULL);
    populate(&rig);
    rig.stub("id", &format!("if [ \"$1\" = -u ]; then echo {uid}; fi"));
    rig.stub("chown", chown_body);
    rig.stub("sudo", "true");
    if ln_blocked {
        rig.stub("ln", "exit 1");
    }
    let mut cmd = rig.command("rust", &["support-bundle"]);
    cmd.env("CHOWN_LOG", rig.root.join("chown.log"));
    match sudo_user {
        Some(user) => cmd.env("SUDO_USER", user),
        None => cmd.env_remove("SUDO_USER"),
    };
    let out = cmd.output().expect("rust runs");
    assert!(out.status.success(), "{out:?}");
    let archives = rig.archives();
    assert_eq!(archives.len(), 1);
    let mode = fs::metadata(&archives[0])
        .expect("meta")
        .permissions()
        .mode()
        & 0o777;
    let log = fs::read_to_string(rig.root.join("chown.log")).unwrap_or_default();
    (
        mode,
        log.replace(&rig.root.display().to_string(), "ROOT"),
        String::from_utf8_lossy(&out.stderr).into_owned(),
    )
}

#[test]
fn sudo_bundle_is_handed_to_the_invoking_user() {
    let (mode, log, err) = handover_run("handover", Some("rfop"), false, "0", LOGGING_CHOWN);
    assert_eq!(mode, 0o600);
    assert!(
        log.starts_with("chown -h rfop ROOT/rigforge-support-") && log.lines().count() == 1,
        "{log:?}"
    );
    assert!(!err.contains("warning"), "{err}");
}

#[test]
fn sudo_bundle_is_handed_to_the_invoking_user_when_ln_is_blocked() {
    let (mode, log, _) = handover_run("handover-mv", Some("rfop"), true, "0", LOGGING_CHOWN);
    assert_eq!(mode, 0o600);
    assert!(
        log.starts_with("chown -h rfop ROOT/rigforge-support-") && log.lines().count() == 1,
        "{log:?}"
    );
}

#[test]
fn bundle_ownership_is_untouched_without_a_sudo_user() {
    assert_eq!(
        handover_run("handover-none", None, false, "0", LOGGING_CHOWN).1,
        ""
    );
    assert_eq!(
        handover_run("handover-root", Some("root"), false, "0", LOGGING_CHOWN).1,
        ""
    );
}

#[test]
fn bundle_ownership_is_untouched_for_a_non_root_invoker() {
    assert_eq!(
        handover_run("handover-user", Some("rfop"), false, "1000", LOGGING_CHOWN).1,
        ""
    );
}

#[test]
fn a_refused_bundle_hand_over_keeps_the_bundle_and_warns() {
    let (mode, log, err) =
        handover_run("handover-refused", Some("rfop"), false, "0", REFUSING_CHOWN);
    assert_eq!(mode, 0o600);
    assert!(
        log.starts_with("chown -h rfop ROOT/rigforge-support-"),
        "{log:?}"
    );
    assert!(err.contains("warning: could not hand"), "{err}");
}

#[test]
fn a_refused_bundle_hand_over_on_the_mv_path_keeps_the_bundle() {
    let (mode, log, err) = handover_run(
        "handover-mv-refused",
        Some("rfop"),
        true,
        "0",
        REFUSING_CHOWN,
    );
    assert_eq!(mode, 0o600);
    assert!(
        log.starts_with("chown -h rfop ROOT/rigforge-support-"),
        "{log:?}"
    );
    assert!(err.contains("warning: could not hand"), "{err}");
}

#[test]
fn a_bundle_the_invoking_user_cannot_read_is_reported() {
    let (mode, _, err) = handover_run(
        "handover-unreadable",
        Some("rfop"),
        false,
        "0",
        "printf '#!/bin/sh\\nexit 1\\n' >\"${0%/*}/sudo\"",
    );
    assert_eq!(mode, 0o600);
    assert!(err.contains("warning: rfop cannot read "), "{err}");
}
