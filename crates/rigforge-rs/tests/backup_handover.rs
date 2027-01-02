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

const LOGGING_CHOWN: &str = "printf 'chown %s\\n' \"$*\" >>\"$CHOWN_LOG\"";
const REFUSING_CHOWN: &str = "printf 'chown %s\\n' \"$*\" >>\"$CHOWN_LOG\"; exit 1";

fn rust_backup_as(
    tree: &Path,
    tmp: &Path,
    sudo_user: Option<&str>,
    uid: &str,
    chown_body: &str,
) -> Output {
    stub(
        tree,
        "id",
        &format!("if [ \"$1\" = -u ]; then echo {uid}; fi"),
    );
    stub(tree, "chown", chown_body);
    stub(tree, "sudo", "[ ! -e \"${CHOWN_LOG%/*}/read-refused\" ]");
    let mut cmd = Command::new(env!("CARGO_BIN_EXE_rigforge-rs"));
    cmd.arg("backup")
        .env("RIGFORGE_HOME", tree)
        .env_remove("RIGFORGE_STATE")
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
    let out = rust_backup_as(&t, &tmp, Some("rfop"), "0", LOGGING_CHOWN);
    assert!(out.status.success(), "{out:?}");
    let found = archives(&t);
    assert_eq!(found.len(), 1);
    assert_eq!(
        fs::metadata(&found[0]).expect("meta").permissions().mode() & 0o777,
        0o600
    );
    let log = fs::read_to_string(t.join("chown.log")).expect("chown log");
    assert_eq!(log, format!("chown -h rfop {}\n", found[0].display()));
    assert!(!String::from_utf8_lossy(&out.stderr).contains("warning"));
}

#[test]
fn backup_ownership_is_untouched_without_a_sudo_user() {
    let t = tree("no-sudo-handover");
    let tmp = scratch("no-sudo-handover-tmp");
    worker_config(&t, true);
    let out = rust_backup_as(&t, &tmp, None, "0", LOGGING_CHOWN);
    assert!(out.status.success(), "{out:?}");
    assert_eq!(archives(&t).len(), 1);
    assert!(!t.join("chown.log").exists());
}

#[test]
fn backup_ownership_is_untouched_for_a_non_root_invoker() {
    let t = tree("non-root-handover");
    let tmp = scratch("non-root-handover-tmp");
    worker_config(&t, true);
    let out = rust_backup_as(&t, &tmp, Some("rfop"), "1000", LOGGING_CHOWN);
    assert!(out.status.success(), "{out:?}");
    assert_eq!(archives(&t).len(), 1);
    assert!(!t.join("chown.log").exists());
}

#[test]
fn backup_ownership_is_untouched_when_sudo_user_is_root() {
    let t = tree("root-sudo-handover");
    let tmp = scratch("root-sudo-handover-tmp");
    worker_config(&t, true);
    let out = rust_backup_as(&t, &tmp, Some("root"), "0", LOGGING_CHOWN);
    assert!(out.status.success(), "{out:?}");
    assert_eq!(archives(&t).len(), 1);
    assert!(!t.join("chown.log").exists());
}

#[test]
fn a_refused_hand_over_keeps_the_backup_and_warns() {
    let t = tree("refused-handover");
    let tmp = scratch("refused-handover-tmp");
    worker_config(&t, true);
    let out = rust_backup_as(&t, &tmp, Some("rfop"), "0", REFUSING_CHOWN);
    assert!(out.status.success(), "{out:?}");
    let found = archives(&t);
    assert_eq!(found.len(), 1);
    assert_eq!(
        fs::metadata(&found[0]).expect("meta").permissions().mode() & 0o777,
        0o600
    );
    let err = String::from_utf8_lossy(&out.stderr);
    assert!(err.contains("warning: could not hand"), "{err}");
}

fn closed_dir(path: &Path) {
    fs::create_dir_all(path).expect("dir");
    fs::set_permissions(path, fs::Permissions::from_mode(0o700)).expect("chmod");
}

fn mode_of(path: &Path) -> u32 {
    fs::metadata(path).expect("meta").permissions().mode() & 0o777
}

#[test]
fn sudo_backup_opens_a_closed_backups_folder() {
    let t = tree("closed-folder");
    let tmp = scratch("closed-folder-tmp");
    worker_config(&t, true);
    closed_dir(&t.join("backups"));
    let out = rust_backup_as(&t, &tmp, Some("rfop"), "0", LOGGING_CHOWN);
    assert!(out.status.success(), "{out:?}");
    assert_eq!(mode_of(&t.join("backups")), 0o755);
}

#[test]
fn sudo_backup_leaves_a_linked_backups_folder_closed() {
    let t = tree("linked-folder");
    let tmp = scratch("linked-folder-tmp");
    worker_config(&t, true);
    closed_dir(&t.join("elsewhere"));
    std::os::unix::fs::symlink(t.join("elsewhere"), t.join("backups")).expect("link");
    let out = rust_backup_as(&t, &tmp, Some("rfop"), "0", LOGGING_CHOWN);
    assert!(out.status.success(), "{out:?}");
    assert_eq!(mode_of(&t.join("elsewhere")), 0o700);
}

#[test]
fn a_backup_the_invoking_user_cannot_read_is_reported() {
    let t = tree("unreadable-handover");
    let tmp = scratch("unreadable-handover-tmp");
    worker_config(&t, true);
    fs::write(t.join("read-refused"), "").expect("marker");
    let out = rust_backup_as(&t, &tmp, Some("rfop"), "0", LOGGING_CHOWN);
    assert!(out.status.success(), "{out:?}");
    assert!(String::from_utf8_lossy(&out.stderr).contains("warning: rfop cannot read "));
}
