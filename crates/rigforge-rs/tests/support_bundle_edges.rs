#![allow(clippy::expect_used, clippy::panic, clippy::indexing_slicing)]

mod support_common;

use std::collections::BTreeMap;
use std::fs;
use std::path::PathBuf;
use std::process::Command;

use support_common::*;

#[test]
fn argument_and_config_errors_match_bash() {
    let rig = Rig::new("errors", FULL);
    for args in [
        vec!["support-bundle", "--bogus"],
        vec!["support-bundle", ""],
        vec!["support-bundle", "a\\tb", "c"],
    ] {
        let bash = rig.run("bash", &args);
        let rust = rig.run("rust", &args);
        assert_eq!(bash.stdout, rust.stdout, "{args:?}");
        assert_eq!(bash.stderr, rust.stderr, "{args:?}");
        assert_eq!(bash.status.code(), Some(1), "{args:?}");
        assert_eq!(rust.status.code(), Some(1), "{args:?}");
    }
    assert!(rig.archives().is_empty());
    fs::remove_file(rig.root.join("config.json")).expect("remove config");
    let bash = rig.run("bash", &["support-bundle"]);
    let rust = rig.run("rust", &["support-bundle"]);
    assert_eq!(bash.stderr, rust.stderr);
    assert!(text(&rust.stderr).contains("No config.json to collect. Run 'setup' first."));
    assert_eq!(rust.status.code(), Some(1));
    assert_eq!(rig.staging_left(), 0);

    rig.put("config.json", "{\"HOME_DIR\":\"/etc\"}");
    let bash = rig.run("bash", &["support-bundle"]);
    let rust = rig.run("rust", &["support-bundle"]);
    assert_eq!(bash.stderr, rust.stderr);
    assert!(text(&rust.stderr).contains("Refusing to act on"));
    assert_eq!(bash.status.code(), rust.status.code());
    assert_eq!(rig.staging_left(), 0);
}

#[test]
fn a_failing_tar_aborts_like_bash_and_leaves_no_staging() {
    let rig = Rig::new("tar", FULL);
    populate(&rig);
    rig.stub("tar", "exit 3");
    let bash = rig.run("bash", &["support-bundle"]);
    assert_eq!(rig.staging_left(), 0, "bash staging");
    let rust = rig.run("rust", &["support-bundle"]);
    assert_eq!(rig.staging_left(), 0, "rust staging");
    assert_eq!(bash.status.code(), Some(3));
    assert_eq!(rust.status.code(), Some(3));
    assert_eq!(text(&bash.stderr), text(&rust.stderr));
    assert!(rig.archives().is_empty());
}

#[test]
fn the_binary_honours_systemd_dir_and_the_service_name() {
    let rig = Rig::new("units", FULL);
    populate(&rig);
    let other = rig.root.join("other-units");
    fs::create_dir_all(&other).expect("units dir");
    fs::write(other.join("rigunit.service"), "from-other\n").expect("unit");
    let out = Command::new("bash")
        .arg(rig.root.join("rigforge.sh"))
        .arg("support-bundle")
        .current_dir(&rig.root)
        .stdin(std::process::Stdio::null())
        .env("TMPDIR", rig.root.join("tmp"))
        .env("NO_COLOR", "1")
        .env("RIGFORGE_TEST_OVERRIDES", "1")
        .env("SYSTEMD_DIR", &other)
        .env("SERVICE_NAME", "rigunit")
        .env("RIGFORGE_IMPL", "rust")
        .env("RIGFORGE_BIN", BIN)
        .env("FORBID_BASH_BUNDLE", "1")
        .env_remove("RIGFORGE_HOME")
        .output()
        .expect("runs");
    assert_eq!(out.status.code(), Some(0), "{}", text(&out.stderr));
    let archive = rig.archives().first().cloned().expect("archive");
    let into = rig.root.join("units-out");
    fs::create_dir_all(&into).expect("dir");
    assert!(
        Command::new("tar")
            .arg("-xzf")
            .arg(&archive)
            .arg("-C")
            .arg(&into)
            .status()
            .expect("tar")
            .success()
    );
    assert_eq!(
        fs::read(into.join("rigunit.service")).expect("unit"),
        b"from-other\n"
    );
}

#[test]
fn a_state_directory_apart_from_the_code_directory_matches_bash() {
    let rig = Rig::new("apart", FULL);
    populate(&rig);
    let state = rig.root.join("state");
    fs::create_dir_all(&state).expect("state dir");
    fs::rename(rig.root.join("config.json"), state.join("config.json")).expect("move config");
    let mut results = Vec::new();
    for impl_name in ["bash", "rust"] {
        let out = Command::new("bash")
            .arg(rig.root.join("rigforge.sh"))
            .arg("support-bundle")
            .current_dir(&state)
            .stdin(std::process::Stdio::null())
            .env_remove("RIGFORGE_LIB")
            .env_remove("RIGFORGE_STATE")
            .env("RIGFORGE_HOME", &state)
            .env("TMPDIR", rig.root.join("tmp"))
            .env("NO_COLOR", "1")
            .env("RIGFORGE_TEST_OVERRIDES", "1")
            .env("SYSTEMD_DIR", rig.root.join("systemd"))
            .env("RIGFORGE_IMPL", impl_name)
            .env("RIGFORGE_BIN", BIN)
            .env(
                "FORBID_BASH_BUNDLE",
                if impl_name == "rust" { "1" } else { "" },
            )
            .output()
            .expect("runs");
        assert_eq!(
            out.status.code(),
            Some(0),
            "{impl_name}: {}",
            text(&out.stderr)
        );
        let archive: Vec<PathBuf> = fs::read_dir(&state)
            .expect("state")
            .map(|e| e.expect("entry").path())
            .filter(|p| p.extension().is_some_and(|x| x == "gz"))
            .collect();
        assert_eq!(
            archive.len(),
            1,
            "{impl_name}: one archive in the state directory"
        );
        let into = rig.root.join(format!("apart-{impl_name}"));
        let _ = fs::remove_dir_all(&into);
        fs::create_dir_all(&into).expect("dir");
        assert!(
            Command::new("tar")
                .arg("-xzf")
                .arg(&archive[0])
                .arg("-C")
                .arg(&into)
                .status()
                .expect("tar")
                .success()
        );
        fs::remove_file(&archive[0]).expect("remove archive");
        results.push(read_tree(&into));
    }
    let names = |tree: &BTreeMap<String, Vec<u8>>| tree.keys().cloned().collect::<Vec<_>>();
    assert_eq!(names(&results[0]), names(&results[1]));
    assert_eq!(results[0]["manifest.json"], results[1]["manifest.json"]);
    assert_eq!(
        results[0]["config.redacted.json"],
        results[1]["config.redacted.json"]
    );
    assert!(results[1].contains_key("doctor.txt"));
}

#[test]
fn a_failing_system_tool_aborts_like_bash() {
    for tool in ["mktemp", "hostname", "date"] {
        let rig = Rig::new(&format!("tool-{tool}"), FULL);
        populate(&rig);
        rig.stub(tool, "exit 4");
        let bash = rig.run("bash", &["support-bundle"]);
        let rust = rig.run("rust", &["support-bundle"]);
        assert_eq!(bash.status.code(), rust.status.code(), "{tool} status");
        assert_ne!(rust.status.code(), Some(0), "{tool} must abort");
        assert_eq!(text(&bash.stderr), text(&rust.stderr), "{tool} stderr");
        assert!(rig.archives().is_empty(), "{tool} wrote no archive");
        assert_eq!(rig.staging_left(), 0, "{tool} staging");
    }
}

#[test]
fn a_relative_script_path_works_like_bash() {
    let rig = Rig::new("relative", FULL);
    populate(&rig);
    for impl_name in ["bash", "rust"] {
        let out = Command::new("bash")
            .arg("rigforge.sh")
            .arg("support-bundle")
            .current_dir(&rig.root)
            .stdin(std::process::Stdio::null())
            .env_remove("RIGFORGE_LIB")
            .env_remove("RIGFORGE_HOME")
            .env_remove("RIGFORGE_STATE")
            .env("TMPDIR", rig.root.join("tmp"))
            .env("NO_COLOR", "1")
            .env("RIGFORGE_TEST_OVERRIDES", "1")
            .env("SYSTEMD_DIR", rig.root.join("systemd"))
            .env("RIGFORGE_IMPL", impl_name)
            .env("RIGFORGE_BIN", BIN)
            .env(
                "FORBID_BASH_BUNDLE",
                if impl_name == "rust" { "1" } else { "" },
            )
            .output()
            .expect("runs");
        assert_eq!(
            out.status.code(),
            Some(0),
            "{impl_name}: {}",
            text(&out.stderr)
        );
        assert_eq!(rig.archives().len(), 1, "{impl_name}");
        let into = rig.root.join(format!("relative-{impl_name}"));
        let _ = fs::remove_dir_all(&into);
        fs::create_dir_all(&into).expect("dir");
        assert!(
            Command::new("tar")
                .arg("-xzf")
                .arg(&rig.archives()[0])
                .arg("-C")
                .arg(&into)
                .status()
                .expect("tar")
                .success()
        );
        let redacted = fs::read_to_string(into.join("config.redacted.json")).expect("config");
        assert!(redacted.contains("<redacted>"), "{impl_name}");
        assert!(into.join("xmrig.service").exists(), "{impl_name}");
        assert!(text(&fs::read(into.join("version.txt")).expect("v")).starts_with("RigForge"));
        fs::remove_file(&rig.archives()[0]).expect("remove");
    }
}

#[test]
fn doctor_output_is_collected_and_stripped_of_colour() {
    let rig = Rig::new("doctor", FULL);
    populate(&rig);
    fs::write(rig.root.join("fake-doctor"), "").expect("marker");
    let (_, bash, rust) = assert_same_outcome(&rig, "doctor");
    assert_eq!(bash.members["doctor.txt"], b"doctor-ok\nwarn-line\n");
    assert_eq!(rust.members["doctor.txt"], b"doctor-ok\nwarn-line\n");
}

#[test]
fn the_real_doctor_runs_through_the_script_path() {
    let rig = Rig::new("real-doctor", FULL);
    populate(&rig);
    let (_, rust) = rig.bundle("rust");
    let doctor = text(&rust.expect("bundle").members["doctor.txt"]);
    assert!(!doctor.contains("Permission denied"), "{doctor}");
    assert!(!doctor.contains('\u{1b}'), "{doctor}");
    assert_eq!(doctor.lines().next(), Some("RigForge 9.8.7"), "{doctor}");
}

#[test]
fn a_run_through_the_installed_rigforge_link_matches_bash() {
    let rig = Rig::new("link", FULL).through_link();
    populate(&rig);
    let (out, _, rust) = assert_same_outcome(&rig, "link");
    assert_eq!(out.status.code(), Some(0), "{out:?}");
    assert!(rust.members.contains_key("config.redacted.json"));
    assert!(text(&rust.members["manifest.json"]).contains("\"source_host\""));
}
