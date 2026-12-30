#![allow(clippy::expect_used, clippy::panic, clippy::indexing_slicing)]

use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Output};

fn repo() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../..")
}

fn scratch(name: &str) -> PathBuf {
    let dir = PathBuf::from(env!("CARGO_TARGET_TMPDIR")).join(name);
    let _ = fs::remove_dir_all(&dir);
    fs::create_dir_all(&dir).expect("scratch dir");
    dir.canonicalize().expect("canonical scratch dir")
}

fn tree(name: &str) -> PathBuf {
    let dir = scratch(name);
    fs::copy(repo().join("rigforge.sh"), dir.join("rigforge.sh")).expect("copy script");
    fs::copy(repo().join("VERSION"), dir.join("VERSION")).expect("copy VERSION");
    fs::create_dir(dir.join("util")).expect("util dir");
    for entry in fs::read_dir(repo().join("util")).expect("read util") {
        let entry = entry.expect("util entry");
        if entry.file_type().expect("type").is_file() {
            fs::copy(entry.path(), dir.join("util").join(entry.file_name())).expect("copy util");
        }
    }
    dir
}

fn stub(tree: &Path, name: &str, body: &str) {
    let path = tree.join("stubs").join(name);
    fs::create_dir_all(tree.join("stubs")).expect("stubs");
    fs::write(&path, format!("#!/bin/sh\n{body}\n")).expect("stub");
    fs::set_permissions(path, fs::Permissions::from_mode(0o755)).expect("chmod");
}

fn stubbed_path(tree: &Path) -> String {
    let path = std::env::var("PATH").expect("PATH");
    format!("{}:{path}", tree.join("stubs").display())
}

fn run(tree: &Path, impl_name: &str, tmp: &Path, args: &[&str]) -> Output {
    Command::new("bash")
        .arg(tree.join("rigforge.sh"))
        .args(args)
        .current_dir(tree)
        .env_remove("RIGFORGE_LIB")
        .env_remove("RIGFORGE_HOME")
        .env_remove("RIGFORGE_STATE")
        .env("NO_COLOR", "1")
        .env("PATH", stubbed_path(tree))
        .env("TMPDIR", tmp)
        .env("RIGFORGE_TEST_OVERRIDES", "1")
        .env("RIGFORGE_IMPL", impl_name)
        .env("RIGFORGE_BIN", env!("CARGO_BIN_EXE_rigforge-rs"))
        .output()
        .expect("bash runs")
}

fn worker_config(tree: &Path, with_tuning: bool) {
    let home = tree.join("rig");
    let worker = home.join("worker");
    fs::create_dir_all(&worker).expect("worker dir");
    fs::write(
        tree.join("config.json"),
        format!("{{\"HOME_DIR\":\"{}\",\"pools\":[]}}\n", home.display()),
    )
    .expect("config");
    if with_tuning {
        fs::write(worker.join("tune-overrides.json"), "{\"a\":1}\n").expect("tune");
        fs::set_permissions(
            worker.join("tune-overrides.json"),
            fs::Permissions::from_mode(0o644),
        )
        .expect("chmod tune");
        fs::write(worker.join("rigforge-bios.json"), "{}\n").expect("bios");
    }
}

fn archives(tree: &Path) -> Vec<PathBuf> {
    let mut found: Vec<PathBuf> = fs::read_dir(tree.join("backups"))
        .map(|d| d.map(|e| e.expect("entry").path()).collect())
        .unwrap_or_default();
    found.sort();
    found
}

fn members(archive: &Path) -> Vec<String> {
    let out = Command::new("tar")
        .arg("-tzf")
        .arg(archive)
        .output()
        .expect("tar lists");
    assert!(out.status.success());
    let mut list: Vec<String> = String::from_utf8_lossy(&out.stdout)
        .lines()
        .map(String::from)
        .collect();
    list.sort();
    list
}

fn modes(archive: &Path) -> Vec<String> {
    let out = Command::new("tar")
        .arg("-tvzf")
        .arg(archive)
        .output()
        .expect("tar lists");
    let mut list: Vec<String> = String::from_utf8_lossy(&out.stdout)
        .lines()
        .filter_map(|l| {
            let mut parts = l.split_whitespace();
            let mode = parts.next()?;
            Some(format!("{mode} {}", l.rsplit(' ').next()?))
        })
        .collect();
    list.sort();
    list
}

fn member(archive: &Path, name: &str) -> Vec<u8> {
    Command::new("tar")
        .arg("-xzOf")
        .arg(archive)
        .arg(name)
        .output()
        .expect("tar extracts")
        .stdout
}

fn normalised(out: &Output, tree: &Path) -> (String, String, Option<i32>) {
    let strip = |bytes: &[u8]| {
        let text = String::from_utf8_lossy(bytes).replace(tree.to_str().expect("utf8"), "TREE");
        let mut result = String::new();
        let mut rest = text.as_str();
        while let Some(at) = rest.find("rigforge-backup-") {
            result.push_str(&rest[..at]);
            result.push_str("rigforge-backup-STAMP");
            rest = &rest[at + "rigforge-backup-".len() + 15..];
        }
        result.push_str(rest);
        result
    };
    (strip(&out.stdout), strip(&out.stderr), out.status.code())
}

fn archive_facts(tree: &Path) -> (Vec<String>, u32, String, Vec<String>) {
    let all = archives(tree);
    assert_eq!(all.len(), 1, "one archive in {}", tree.display());
    let mode = fs::metadata(&all[0]).expect("meta").permissions().mode() & 0o777;
    let manifest = String::from_utf8_lossy(&member(&all[0], "./rigforge-backup.json")).into_owned();
    (members(&all[0]), mode, manifest, modes(&all[0]))
}

#[test]
fn backup_matches_bash_for_output_members_mode_and_manifest() {
    for with_tuning in [true, false] {
        let t = tree("match");
        let tmp = scratch("match-tmp");
        worker_config(&t, with_tuning);
        let bash = run(&t, "bash", &tmp, &["backup", "-y"]);
        assert!(bash.status.success(), "{bash:?}");
        let bash_facts = archive_facts(&t);
        let bash_out = normalised(&bash, &t);
        fs::remove_dir_all(t.join("backups")).expect("clear");
        let rust = run(&t, "rust", &tmp, &["backup", "--yes", "--yes"]);
        assert_eq!(bash_out, normalised(&rust, &t), "tuning {with_tuning}");
        assert_eq!(bash_facts, archive_facts(&t), "tuning {with_tuning}");
        assert_eq!(bash_facts.1, 0o600);
        assert!(bash_facts.2.contains("\"config.json\""));
        assert_eq!(
            with_tuning,
            bash_facts.0.contains(&"./tune-overrides.json".to_string())
        );
        assert_eq!(fs::read_dir(&tmp).expect("tmp").count(), 0);
    }
}

#[test]
fn backup_errors_match_bash() {
    let cases: &[(&str, &[&str])] = &[
        ("an unknown option", &["backup", "-x"]),
        ("a path-like operand", &["backup", "-y", "extra"]),
        ("an empty operand", &["backup", ""]),
        ("a backslash operand", &["backup", "a\\nb"]),
    ];
    for (label, args) in cases {
        let t = tree("errors");
        let tmp = scratch("errors-tmp");
        worker_config(&t, true);
        let bash = normalised(&run(&t, "bash", &tmp, args), &t);
        let rust = normalised(&run(&t, "rust", &tmp, args), &t);
        assert_eq!(bash, rust, "{label}");
        assert_eq!(rust.2, Some(1), "{label}");
        assert!(archives(&t).is_empty(), "{label}");
    }
}

#[test]
fn trailing_junk_after_home_dir_behaves_like_bash() {
    for (label, prefix, suffix, refused) in [
        ("extra brace", "", "}", false),
        ("trailing word", "", " x", false),
        ("unsafe home with junk", "", " x", true),
        ("non-object before home", "[1] ", "", false),
        (
            "non-object then a second home",
            "",
            " [1] {\"HOME_DIR\":\"/b\"}",
            true,
        ),
        ("home then a trailing non-object", "", " [1]", false),
    ] {
        let t = tree("junk");
        let tmp = scratch("junk-tmp");
        worker_config(&t, true);
        let home = if label == "unsafe home with junk" {
            "/etc".to_string()
        } else {
            t.join("rig").display().to_string()
        };
        fs::write(
            t.join("config.json"),
            format!("{prefix}{{\"HOME_DIR\":\"{home}\"}}{suffix}\n"),
        )
        .expect("config");
        let bash = run(&t, "bash", &tmp, &["backup", "-y"]);
        let bash_out = normalised(&bash, &t);
        let bash_facts = (!archives(&t).is_empty()).then(|| archive_facts(&t));
        let _ = fs::remove_dir_all(t.join("backups"));
        let rust = run(&t, "rust", &tmp, &["backup", "-y"]);
        assert_eq!(bash_out, normalised(&rust, &t), "{label}");
        let rust_facts = (!archives(&t).is_empty()).then(|| archive_facts(&t));
        assert_eq!(bash_facts, rust_facts, "{label}");
        assert_eq!(refused, bash.status.code() == Some(1), "{label}");
        if !refused {
            let facts = rust_facts.expect("archive");
            assert!(
                facts.0.contains(&"./tune-overrides.json".to_string()),
                "{label}"
            );
        }
    }
}

#[test]
fn malformed_configs_behave_like_bash() {
    for content in ["{\n", "[1]\n", "{\"HOME_DIR\":\n", "1 2\n"] {
        let t = tree("malformed");
        let tmp = scratch("malformed-tmp");
        worker_config(&t, true);
        fs::write(t.join("config.json"), content).expect("config");
        let bash = run(&t, "bash", &tmp, &["backup", "-y"]);
        let bash_out = normalised(&bash, &t);
        let bash_facts = (!archives(&t).is_empty()).then(|| archive_facts(&t));
        let _ = fs::remove_dir_all(t.join("backups"));
        let rust = run(&t, "rust", &tmp, &["backup", "-y"]);
        assert_eq!(bash_out, normalised(&rust, &t), "{content:?}");
        let rust_facts = (!archives(&t).is_empty()).then(|| archive_facts(&t));
        assert_eq!(bash_facts, rust_facts, "{content:?}");
    }
}

#[test]
fn a_missing_config_is_the_bash_error_and_leaves_nothing_behind() {
    let t = tree("noconfig");
    let tmp = scratch("noconfig-tmp");
    let bash = normalised(&run(&t, "bash", &tmp, &["backup"]), &t);
    let rust = normalised(&run(&t, "rust", &tmp, &["backup"]), &t);
    assert_eq!(bash, rust);
    assert_eq!(
        rust.1,
        "[ERROR] No config.json to back up. Run 'setup' first.\n"
    );
    assert_eq!(rust.2, Some(1));
    assert!(!t.join("backups").exists());
    assert_eq!(fs::read_dir(&tmp).expect("tmp").count(), 0);
}

#[test]
fn an_unsafe_home_dir_is_refused_before_anything_is_staged() {
    let t = tree("badhome");
    let tmp = scratch("badhome-tmp");
    fs::write(t.join("config.json"), "{\"HOME_DIR\":\"/etc\"}\n").expect("config");
    let bash = run(&t, "bash", &tmp, &["backup"]);
    let rust = run(&t, "rust", &tmp, &["backup"]);
    assert_eq!(normalised(&bash, &t), normalised(&rust, &t));
    let text = String::from_utf8_lossy(&rust.stderr).into_owned();
    assert!(
        text.contains("HOME_DIR ('/etc') is not a clean absolute path"),
        "{text}"
    );
    assert_eq!(rust.status.code(), Some(1));
    assert!(!t.join("backups").exists());
    assert_eq!(fs::read_dir(&tmp).expect("tmp").count(), 0);
}

#[test]
fn the_staging_directory_is_removed_when_the_archive_cannot_be_written() {
    let t = tree("cleanup");
    let tmp = scratch("cleanup-tmp");
    worker_config(&t, true);
    fs::write(t.join("backups"), "not a directory").expect("blocker");
    let rust = run(&t, "rust", &tmp, &["backup"]);
    assert_eq!(rust.status.code(), Some(1), "{rust:?}");
    assert_eq!(fs::read_dir(&tmp).expect("tmp").count(), 0);

    fs::remove_file(t.join("backups")).expect("unblock");
    stub(&t, "tar", "exit 3");
    let failed = Command::new(env!("CARGO_BIN_EXE_rigforge-rs"))
        .arg("backup")
        .env("RIGFORGE_HOME", &t)
        .env("PATH", stubbed_path(&t))
        .env("TMPDIR", &tmp)
        .env("NO_COLOR", "1")
        .output()
        .expect("runs");
    assert_eq!(failed.status.code(), Some(1), "{failed:?}");
    assert_eq!(fs::read_dir(&tmp).expect("tmp").count(), 0);
    assert!(archives(&t).is_empty(), "{failed:?}");
}

#[test]
fn an_existing_name_is_kept_and_root_is_told_to_restore_with_sudo() {
    let t = tree("taken");
    let tmp = scratch("taken-tmp");
    worker_config(&t, true);
    stub(&t, "date", "echo 20260101-000000");
    let outside = t.join("outside");
    fs::write(&outside, "keep\n").expect("outside");
    fs::create_dir(t.join("backups")).expect("backups");
    let archive = t.join("backups/rigforge-backup-20260101-000000.tar.gz");
    std::os::unix::fs::symlink(&outside, &archive).expect("link");
    let [bash, rust] = ["bash", "rust"].map(|i| normalised(&run(&t, i, &tmp, &["backup"]), &t));
    assert_eq!(bash, rust);
    assert_eq!(rust.2, Some(1));
    assert!(rust.1.contains("nothing was overwritten"));
    assert_eq!(fs::read_to_string(&outside).expect("outside"), "keep\n");
    assert_eq!(fs::read_dir(t.join("backups")).expect("dir").count(), 1);

    fs::remove_file(&archive).expect("unlink");
    stub(&t, "id", "echo 0");
    let hints = ["bash", "rust"].map(|i| {
        let out = normalised(&run(&t, i, &tmp, &["backup"]), &t);
        fs::remove_file(&archive).expect("archive written");
        out
    });
    assert_eq!(hints[0], hints[1]);
    assert!(hints[1].0.contains("Restore with: sudo "));
}

#[test]
fn the_staging_directory_comes_from_the_mktemp_on_the_path() {
    let t = tree("mktemp");
    let tmp = scratch("mktemp-tmp");
    worker_config(&t, false);
    let log = t.join("mktemp.log");
    let to = log.display();
    let body = format!("p=$(/usr/bin/mktemp \"$@\")\necho \"$p\" >> {to}\nprintf '%s' \"$p\"");
    stub(&t, "mktemp", &body);
    stub(&t, "tar", "exit 1");
    let out = Command::new(env!("CARGO_BIN_EXE_rigforge-rs"))
        .arg("backup")
        .env("RIGFORGE_HOME", &t)
        .env("PATH", stubbed_path(&t))
        .env("TMPDIR", &tmp)
        .output()
        .expect("runs");
    assert_eq!(out.status.code(), Some(1), "{out:?}");
    let logged = fs::read_to_string(&log).expect("mktemp was called");
    let stage = logged.lines().last().expect("a staging path");
    assert!(stage.starts_with(tmp.to_str().expect("utf8")), "{stage}");
    assert!(!Path::new(stage).exists());
}

#[test]
fn the_state_directory_holds_the_archive_when_it_differs_from_the_home() {
    let t = tree("state");
    let tmp = scratch("state-tmp");
    let state = scratch("state-dir");
    worker_config(&t, true);
    fs::rename(t.join("config.json"), state.join("config.json")).expect("move config");
    let out = Command::new(env!("CARGO_BIN_EXE_rigforge-rs"))
        .arg("backup")
        .env("RIGFORGE_HOME", &t)
        .env("RIGFORGE_STATE", &state)
        .env("TMPDIR", &tmp)
        .env("NO_COLOR", "1")
        .output()
        .expect("runs");
    assert!(out.status.success(), "{out:?}");
    assert_eq!(archives(&state).len(), 1);
    assert!(!t.join("backups").exists());
}

fn rust_backup_with_sudo(tree: &Path, tmp: &Path, sudo_user: Option<&str>) -> Output {
    stub(tree, "id", "if [ \"$1\" = -u ]; then echo 0; fi");
    stub(
        tree,
        "chown",
        "printf 'chown %s\\n' \"$*\" >>\"$CHOWN_LOG\"",
    );
    let mut cmd = Command::new(env!("CARGO_BIN_EXE_rigforge-rs"));
    cmd.arg("backup")
        .env("RIGFORGE_HOME", tree)
        .env("PATH", stubbed_path(tree))
        .env("TMPDIR", tmp)
        .env("NO_COLOR", "1")
        .env("CHOWN_LOG", tree.join("chown.log"));
    if let Some(user) = sudo_user {
        cmd.env("SUDO_USER", user);
    } else {
        cmd.env_remove("SUDO_USER");
    }
    cmd.output().expect("rust runs")
}

#[test]
fn sudo_backup_is_handed_to_the_invoking_user() {
    let t = tree("sudo-handover");
    let tmp = scratch("sudo-handover-tmp");
    worker_config(&t, true);
    let out = rust_backup_with_sudo(&t, &tmp, Some("rfop"));
    assert!(out.status.success(), "{out:?}");
    let found = archives(&t);
    assert_eq!(found.len(), 1);
    assert_eq!(
        fs::metadata(&found[0]).expect("meta").permissions().mode() & 0o777,
        0o600
    );
    let log = fs::read_to_string(t.join("chown.log")).expect("chown log");
    assert_eq!(log, format!("chown rfop {}\n", found[0].display()));
}

#[test]
fn backup_ownership_is_untouched_without_a_sudo_user() {
    let t = tree("no-sudo-handover");
    let tmp = scratch("no-sudo-handover-tmp");
    worker_config(&t, true);
    let out = rust_backup_with_sudo(&t, &tmp, None);
    assert!(out.status.success(), "{out:?}");
    assert_eq!(archives(&t).len(), 1);
    assert!(!t.join("chown.log").exists());
}
