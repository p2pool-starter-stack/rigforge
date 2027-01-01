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

#[test]
fn a_symlinked_tuning_file_is_skipped() {
    let t = tree("linked-tune");
    let tmp = scratch("linked-tune-tmp");
    worker_config(&t, true);
    let outside = t.join("outside-tune.json");
    fs::write(&outside, "{\"attacker\": true}\n").expect("outside tune");
    let linked = t.join("rig/worker/tune-overrides.json");
    fs::remove_file(&linked).expect("remove regular tune");
    std::os::unix::fs::symlink(&outside, &linked).expect("link tune");
    let out = run(&t, "rust", &tmp, &["backup"]);
    assert!(out.status.success(), "{out:?}");
    let found = archives(&t);
    assert_eq!(found.len(), 1, "{out:?}");
    let names = members(&found[0]);
    assert!(!names.contains(&"./tune-overrides.json".to_string()));
    assert_eq!(
        fs::read_to_string(&outside).expect("outside tune"),
        "{\"attacker\": true}\n"
    );
}

#[test]
fn a_symlinked_config_is_refused() {
    let t = tree("linked-config");
    let tmp = scratch("linked-config-tmp");
    worker_config(&t, false);
    let real = t.join("real-config.json");
    fs::rename(t.join("config.json"), &real).expect("move config");
    std::os::unix::fs::symlink(&real, t.join("config.json")).expect("link config");
    let out = run(&t, "rust", &tmp, &["backup"]);
    assert_eq!(out.status.code(), Some(1), "{out:?}");
    assert!(
        String::from_utf8_lossy(&out.stderr).contains("Could not stage config.json"),
        "{out:?}"
    );
    assert!(archives(&t).is_empty(), "{out:?}");
}

#[test]
fn a_killed_backup_leaves_no_file_under_the_final_name() {
    let t = tree("killed");
    let tmp = scratch("killed-tmp");
    worker_config(&t, true);
    stub(&t, "date", "echo 20260101-000000");
    stub(&t, "tar", "sleep 10");
    let mut child = Command::new(env!("CARGO_BIN_EXE_rigforge-rs"))
        .arg("backup")
        .env("RIGFORGE_HOME", &t)
        .env("PATH", stubbed_path(&t))
        .env("TMPDIR", &tmp)
        .env("NO_COLOR", "1")
        .spawn()
        .expect("spawn");
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(5);
    loop {
        let present = fs::read_dir(t.join("backups"))
            .map(|entries| {
                entries.filter_map(|entry| entry.ok()).any(|entry| {
                    entry
                        .file_name()
                        .to_string_lossy()
                        .starts_with(".rigforge-backup.")
                })
            })
            .unwrap_or(false);
        if present || std::time::Instant::now() >= deadline {
            break;
        }
        std::thread::sleep(std::time::Duration::from_millis(25));
    }
    child.kill().expect("kill");
    let _ = child.wait();
    let entries: Vec<_> = fs::read_dir(t.join("backups"))
        .expect("backups dir")
        .map(|e| e.expect("entry").file_name().to_string_lossy().into_owned())
        .collect();
    assert!(
        !entries
            .iter()
            .any(|name| name.starts_with("rigforge-backup-") && name.ends_with(".tar.gz")),
        "final name present after kill: {entries:?}"
    );
    assert!(
        entries.len() <= 1
            && entries
                .iter()
                .all(|name| name.starts_with(".rigforge-backup.")),
        "unexpected leftovers after kill: {entries:?}"
    );
}

#[test]
fn a_publish_without_hard_links_falls_back_to_a_rename() {
    let t = tree("no-hard-links");
    let tmp = scratch("no-hard-links-tmp");
    worker_config(&t, true);
    stub(&t, "date", "echo 20260101-000000");
    let shim = t.join("stubs").join("no-hard-links.so");
    let shim_c = t.join("stubs").join("no-hard-links.c");
    fs::write(
        &shim_c,
        r#"#include <errno.h>
#include <string.h>
int linkat(int olddirfd, const char *oldpath, int newdirfd, const char *newpath, int flags) {
    (void)olddirfd; (void)oldpath; (void)newdirfd; (void)flags;
    if (newpath && strstr(newpath, "rigforge-backup-")) {
        errno = EOPNOTSUPP;
        return -1;
    }
    errno = EOPNOTSUPP;
    return -1;
}
"#,
    )
    .expect("shim source");
    let compiled = Command::new("cc")
        .args(["-shared", "-fPIC", "-o"])
        .arg(&shim)
        .arg(&shim_c)
        .output()
        .expect("cc runs");
    assert!(compiled.status.success(), "{compiled:?}");
    let out = Command::new(env!("CARGO_BIN_EXE_rigforge-rs"))
        .arg("backup")
        .env("RIGFORGE_HOME", &t)
        .env("PATH", stubbed_path(&t))
        .env("TMPDIR", &tmp)
        .env("NO_COLOR", "1")
        .env("LD_PRELOAD", &shim)
        .output()
        .expect("runs");
    assert!(out.status.success(), "{out:?}");
    let found = archives(&t);
    assert_eq!(found.len(), 1, "{out:?}");
    assert!(members(&found[0]).contains(&"./config.json".to_string()));
    assert!(
        !fs::read_dir(t.join("backups"))
            .expect("backups dir")
            .filter_map(|entry| entry.ok())
            .any(|entry| entry
                .file_name()
                .to_string_lossy()
                .starts_with(".rigforge-backup.")),
        "temporary file left after rename publish"
    );
}
