#![allow(clippy::expect_used, clippy::panic, clippy::indexing_slicing)]

mod restore_support;

use restore_support::*;
use std::fs;
use std::os::unix::fs::{PermissionsExt, symlink};
use std::process::Command;

#[test]
fn an_archive_that_is_not_a_backup_is_refused_like_bash() {
    let (out, disk) = both_raw("garbage", |t| {
        let p = t.join("junk.tar.gz");
        fs::write(&p, "not an archive").expect("junk");
        p
    });
    assert_eq!(out.2, Some(1), "{out:?}");
    assert!(out.1.contains("is it a RigForge backup?"), "{out:?}");
    assert_eq!(disk.0, OLD_CONFIG);
}

#[test]
fn an_archive_without_config_json_is_refused_like_bash() {
    let (out, disk) = both_raw("noconfig", |t| {
        pack(
            t,
            &Backup {
                members: vec![("other.json", "{}\n".into())],
                manifest: None,
            },
            &[],
        )
    });
    assert_eq!(out.2, Some(1), "{out:?}");
    assert!(out.1.contains("Archive has no config.json"), "{out:?}");
    assert_eq!(disk.0, OLD_CONFIG);
}

#[test]
fn unsafe_members_are_refused_like_bash() {
    let plain_backup = || plain(BACKUP_CONFIG);
    let (out, disk) = both_raw("dotdot", |t| {
        pack(
            t,
            &plain_backup(),
            &["--transform=s|^config.json|../config.json|"],
        )
    });
    assert_eq!(out.2, Some(1), "{out:?}");
    assert!(out.1.contains("absolute or contains '..'"), "{out:?}");
    assert_eq!(disk.0, OLD_CONFIG);

    let (out, _) = both_raw("absolute", |t| {
        let abs = t.join("abs.json");
        fs::write(&abs, "{}\n").expect("abs");
        let archive = t.join("abs.tar.gz");
        let status = Command::new("tar")
            .args(["-czPf"])
            .arg(&archive)
            .arg(&abs)
            .status()
            .expect("tar");
        assert!(status.success());
        archive
    });
    assert_eq!(out.2, Some(1), "{out:?}");
    assert!(out.1.contains("absolute or contains '..'"), "{out:?}");

    let (out, disk) = both_raw("symlink", |t| {
        let src = t.join("src");
        fs::create_dir_all(&src).expect("src");
        fs::write(src.join("config.json"), BACKUP_CONFIG).expect("config");
        symlink("/etc/passwd", src.join("tune-overrides.json")).expect("link");
        let archive = t.join("link.tar.gz");
        let status = Command::new("tar")
            .arg("-czf")
            .arg(&archive)
            .arg("-C")
            .arg(&src)
            .args(["config.json", "tune-overrides.json"])
            .status()
            .expect("tar");
        assert!(status.success());
        archive
    });
    assert_eq!(out.2, Some(1), "{out:?}");
    assert!(out.1.contains("not a regular file or directory"), "{out:?}");
    assert_eq!(disk.0, OLD_CONFIG);

    let (out, disk) = both_raw("hardlink", |t| {
        let src = t.join("src");
        fs::create_dir_all(&src).expect("src");
        fs::write(src.join("config.json"), BACKUP_CONFIG).expect("config");
        fs::hard_link(src.join("config.json"), src.join("tune-overrides.json")).expect("hard");
        let archive = t.join("hard.tar.gz");
        let status = Command::new("tar")
            .arg("-czf")
            .arg(&archive)
            .arg("-C")
            .arg(&src)
            .args(["config.json", "tune-overrides.json"])
            .status()
            .expect("tar");
        assert!(status.success());
        archive
    });
    assert_eq!(out.2, Some(1), "{out:?}");
    assert!(out.1.contains("not a regular file or directory"), "{out:?}");
    assert_eq!(disk.0, OLD_CONFIG);
}

#[test]
fn an_invalid_backup_config_leaves_the_existing_config_like_bash() {
    for (label, content, message) in [
        (
            "truncated",
            "{\n",
            "Could not read the backup's config.json",
        ),
        ("array", "[1]\n", "failed validation"),
        (
            "not json",
            "hello\n",
            "Could not read the backup's config.json",
        ),
        ("empty", "", "failed validation"),
        (
            "pools not a list",
            "{\"pools\":\"x\"}\n",
            "failed validation",
        ),
    ] {
        let (out, disk) = both(
            &format!("invalid-{}", label.replace(' ', "-")),
            &plain(content),
            yes,
            "",
        );
        assert_eq!(out.2, Some(1), "{label}: {out:?}");
        assert!(out.1.contains(message), "{label}: {out:?}");
        assert_eq!(disk.0, OLD_CONFIG, "{label}");
        assert_eq!(disk.1, 0, "{label}");
    }
}

#[test]
fn the_backup_home_dir_is_replaced_and_the_formatting_matches_jq() {
    for (label, content) in [
        (
            "home string",
            "{\"HOME_DIR\":\"/data/other\",\"pools\":[{\"url\":\"pool.example:3333\"}],\"n\":1.50,\"big\":100000000000000000000}\n",
        ),
        (
            "home number",
            "{\"HOME_DIR\":7,\"pools\":[{\"url\":\"pool.example:3333\"}]}\n",
        ),
        (
            "home multiline",
            "{\"HOME_DIR\":{\"a\":1},\"pools\":[{\"url\":\"pool.example:3333\"}]}\n",
        ),
        (
            "two documents",
            "{\"pools\":[{\"url\":\"pool.example:3333\"}]} {\"pools\":[{\"url\":\"pool.example:3333\"}],\"x\":2}\n",
        ),
        (
            "unicode",
            "{\"pools\":[{\"url\":\"pool.example:3333\"}],\"label\":\"caf\\u00e9 \\ud83d\\ude00\"}\n",
        ),
    ] {
        let (out, disk) = both(
            &format!("format-{}", label.replace(' ', "-")),
            &plain(content),
            yes,
            "",
        );
        if label == "two documents" {
            assert_eq!(out.2, Some(1), "{label}: {out:?}");
            continue;
        }
        assert_eq!(out.2, Some(0), "{label}: {out:?}");
        assert!(!disk.0.contains("/data/other"), "{label}: {disk:?}");
    }
}

#[test]
fn a_bad_archive_is_refused_before_bash_is_needed() {
    let (t, tmp) = setup("nobash");
    let archive = t.join("junk.tar.gz");
    fs::write(&archive, "junk").expect("junk");
    let bin = scratch("nobash-bin");
    for tool in ["tar", "mktemp"] {
        let found = Command::new("sh")
            .args(["-c", &format!("command -v {tool}")])
            .output()
            .expect("which");
        let path = String::from_utf8_lossy(&found.stdout).trim().to_string();
        std::os::unix::fs::symlink(path, bin.join(tool)).expect("link tool");
    }
    let out = Command::new(env!("CARGO_BIN_EXE_rigforge-rs"))
        .args(["restore", "-y"])
        .arg(&archive)
        .env("RIGFORGE_HOME", &t)
        .env("RIGFORGE_SCRIPT", "/nonexistent/rigforge.sh")
        .env("PATH", &bin)
        .env("TMPDIR", &tmp)
        .env("NO_COLOR", "1")
        .output()
        .expect("runs");
    assert_eq!(out.status.code(), Some(1), "{out:?}");
    assert!(String::from_utf8_lossy(&out.stderr).contains("is it a RigForge backup?"));
    assert_eq!(fs::read_dir(&tmp).expect("tmp").count(), 0);
}

#[test]
fn a_failing_tuning_write_names_the_file_like_bash() {
    let mut seen = Vec::new();
    for impl_name in ["bash", "rust"] {
        let (t, tmp) = setup(&format!("footer-{impl_name}"));
        fs::write(t.join("data"), "a file where the worker folder should be").expect("blocker");
        let bin = scratch(&format!("footer-bin-{impl_name}"));
        fs::write(bin.join("sudo"), "#!/bin/sh\nexit 1\n").expect("sudo stub");
        fs::set_permissions(bin.join("sudo"), fs::Permissions::from_mode(0o755)).expect("chmod");
        let mut backup = plain(BACKUP_CONFIG);
        backup
            .members
            .push(("tune-overrides.json", "{\"threads\":4}\n".into()));
        let archive = pack(&t, &backup, &[]);
        let arg = archive.display().to_string();
        let out = run_path(
            &t,
            impl_name,
            &tmp,
            &["restore", "-y", &arg],
            "",
            Some(&bin),
        );
        assert_eq!(
            fs::read_dir(&tmp).expect("tmp").count(),
            0,
            "{impl_name} left staging"
        );
        seen.push((normalised(&out, &t), disk(&t)));
    }
    assert_eq!(seen[0], seen[1]);
    assert_eq!(seen[0].0.2, Some(1), "{:?}", seen[0]);
    assert!(
        seen[0]
            .0
            .1
            .contains("tune-overrides.json; config.json is restored, the tuning is not."),
        "{:?}",
        seen[0]
    );
}

#[test]
fn a_live_config_beyond_the_native_limit_is_refused_instead_of_misread() {
    let size = format!(
        "{{\"HOME_DIR\":\"/srv/h\",\"pad\":\"{}\"}}\n",
        "a".repeat(1_100_000)
    );
    let depth = format!(
        "{{\"HOME_DIR\":\"/srv/h\",\"x\":{}{}}}\n",
        "[".repeat(300),
        "]".repeat(300)
    );
    for (label, live) in [("size", size), ("depth", depth)] {
        let (t, tmp) = setup(&format!("oversize-{label}"));
        fs::write(t.join("config.json"), &live).expect("config");
        let archive = pack(&t, &plain(BACKUP_CONFIG), &[]);
        let arg = archive.display().to_string();
        let out = run(&t, "rust", &tmp, &["restore", "-y", &arg], "");
        assert_eq!(out.status.code(), Some(1), "{label}: {out:?}");
        assert!(
            String::from_utf8_lossy(&out.stderr).contains("too large for the native restore"),
            "{label}"
        );
        assert_eq!(
            fs::read_to_string(t.join("config.json")).expect("config"),
            live,
            "{label}"
        );
        assert_eq!(fs::read_dir(&tmp).expect("tmp").count(), 0, "{label}");
    }
}

#[test]
fn a_missing_script_variable_is_refused_before_anything_is_staged() {
    let (t, tmp) = setup("noscript");
    let archive = pack(&t, &plain(BACKUP_CONFIG), &[]);
    let out = Command::new(env!("CARGO_BIN_EXE_rigforge-rs"))
        .args(["restore", "-y"])
        .arg(&archive)
        .env("RIGFORGE_HOME", &t)
        .env_remove("RIGFORGE_SCRIPT")
        .env("TMPDIR", &tmp)
        .env("NO_COLOR", "1")
        .output()
        .expect("runs");
    assert_eq!(out.status.code(), Some(1), "{out:?}");
    assert!(String::from_utf8_lossy(&out.stderr).contains("RIGFORGE_SCRIPT is not set"));
    assert_eq!(
        fs::read_to_string(t.join("config.json")).expect("config"),
        OLD_CONFIG
    );
    assert_eq!(fs::read_dir(&tmp).expect("tmp").count(), 0);
}
