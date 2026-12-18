#![allow(clippy::expect_used, clippy::panic, clippy::indexing_slicing)]

mod support_common;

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
fn a_symlinked_tuning_file_never_ships_the_unredacted_config() {
    use std::fs;
    use std::os::unix::fs::symlink;
    let rig = Rig::new("tune-link", FULL);
    populate(&rig);
    let worker = rig.root.join("home/worker");
    for name in ["tune-overrides.json", "rigforge-tune.json"] {
        fs::remove_file(worker.join(name)).expect("remove");
        symlink(rig.root.join("config.json"), worker.join(name)).expect("link");
    }
    let (_, bash, rust) = assert_same_outcome(&rig, "tune-link");
    for (label, bundle) in [("bash", &bash), ("rust", &rust)] {
        for (name, body) in &bundle.members {
            for secret in SECRETS {
                assert!(
                    !text(body).contains(secret),
                    "{label}: {secret} leaked into {name}"
                );
            }
        }
        assert!(
            !bundle.members.contains_key("tune-overrides.json"),
            "{label}"
        );
        let manifest = text(&bundle.members["manifest.json"]);
        assert!(
            manifest.contains("tune-overrides.json(not-regular-file)"),
            "{label}: {manifest}"
        );
    }
}

#[test]
fn an_existing_destination_keeps_its_contents_and_permissions() {
    use std::fs;
    use std::os::unix::fs::PermissionsExt;
    let rig = Rig::new("collide", FULL);
    populate(&rig);
    rig.stub("date", "echo 20000101-000000");
    rig.stub("hostname", "echo collide-host");
    let dest = rig
        .root
        .join("rigforge-support-collide-host-20000101-000000.tar.gz");
    let mut seen = Vec::new();
    for impl_name in ["bash", "rust"] {
        fs::write(&dest, "KEEP").expect("seed");
        fs::set_permissions(&dest, fs::Permissions::from_mode(0o644)).expect("chmod");
        let out = rig.run(impl_name, &["support-bundle"]);
        assert_eq!(out.status.code(), Some(1), "{impl_name}");
        assert!(
            text(&out.stderr).contains("nothing was overwritten"),
            "{impl_name}: {}",
            text(&out.stderr)
        );
        assert_eq!(fs::read(&dest).expect("read"), b"KEEP", "{impl_name}");
        let mode = fs::metadata(&dest).expect("meta").permissions().mode() & 0o777;
        assert_eq!(mode, 0o644, "{impl_name}");
        let strays: Vec<_> = fs::read_dir(&rig.root)
            .expect("root")
            .filter_map(|e| e.ok())
            .filter(|e| {
                e.file_name()
                    .to_string_lossy()
                    .starts_with(".rigforge-support")
            })
            .collect();
        assert!(strays.is_empty(), "{impl_name}: partial archive left");
        assert_eq!(rig.staging_left(), 0, "{impl_name}");
        seen.push(text(&out.stderr));
    }
    assert_eq!(seen[0], seen[1], "stderr");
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
