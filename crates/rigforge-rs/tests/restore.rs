#![allow(clippy::expect_used, clippy::panic, clippy::indexing_slicing)]

mod restore_support;

use restore_support::*;
use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::process::{Command, Stdio};

#[test]
fn a_valid_backup_restores_like_bash() {
    let mut backup = plain(BACKUP_CONFIG);
    backup
        .members
        .push(("tune-overrides.json", "{\"threads\":4}\n".into()));
    backup.members.push(("rigforge-bios.json", "{}\n".into()));
    let (out, disk) = both("valid", &backup, yes, "");
    assert_eq!(out.2, Some(0), "{out:?}");
    assert!(out.0.contains("Backup was made on host: rig-7"), "{out:?}");
    assert!(out.1.contains("is not kept"), "{out:?}");
    assert!(out.1.contains("Tuning is CPU-specific"), "{out:?}");
    assert!(disk.0.contains("\"label\": \"restored\""), "{disk:?}");
    assert!(!disk.0.contains("/data/other"), "{disk:?}");
    assert_eq!(disk.1, 1);
    assert_eq!(disk.2.as_deref(), Some(OLD_CONFIG));
    assert!(disk.3.contains("tune-overrides.json="), "{disk:?}");
}

#[test]
fn a_backup_without_tuning_or_manifest_restores_like_bash() {
    let backup = Backup {
        members: vec![(
            "config.json",
            "{\"pools\":[{\"url\":\"pool.example:3333\"}],\"HOME_DIR\":null}\n".into(),
        )],
        manifest: None,
    };
    let (out, disk) = both("bare", &backup, yes, "");
    assert_eq!(out.2, Some(0), "{out:?}");
    assert!(!out.0.contains("Backup was made on host"), "{out:?}");
    assert!(disk.3.is_empty());
}

#[test]
fn argv_errors_match_bash_and_leave_the_config() {
    let backup = plain(BACKUP_CONFIG);
    let cases: &[(&str, &[&str])] = &[
        ("unknown option", &["restore", "-x"]),
        (
            "unknown option after the archive",
            &["restore", "ARCHIVE", "--force"],
        ),
        ("lone dash", &["restore", "-"]),
        ("no archive", &["restore"]),
        ("yes only", &["restore", "-y"]),
        ("empty archive", &["restore", "-y", ""]),
        (
            "missing archive",
            &["restore", "-y", "/nonexistent/x.tar.gz"],
        ),
    ];
    for (label, template) in cases {
        let (out, disk) = both(
            &format!("argv-{}", label.replace(' ', "-")),
            &backup,
            |archive| {
                template
                    .iter()
                    .map(|a| {
                        if *a == "ARCHIVE" {
                            archive.display().to_string()
                        } else {
                            (*a).to_string()
                        }
                    })
                    .collect()
            },
            "",
        );
        assert_eq!(out.2, Some(1), "{label}: {out:?}");
        assert_eq!(disk.0, OLD_CONFIG, "{label}");
        assert_eq!(disk.1, 0, "{label}");
    }
}

#[test]
fn the_prompt_matches_bash() {
    let backup = plain(BACKUP_CONFIG);
    for (stdin, restored) in [
        ("", false),
        ("\n", false),
        ("n\n", false),
        ("no\n", false),
        ("y\n", true),
        ("Yes\n", true),
        ("  y\n", true),
        ("\ty", true),
        ("ok\n", false),
    ] {
        let (out, disk) = both(
            "prompt",
            &backup,
            |a| vec!["restore".into(), a.display().to_string()],
            stdin,
        );
        assert_eq!(out.2, Some(0), "{stdin:?}: {out:?}");
        assert_eq!(disk.0 != OLD_CONFIG, restored, "{stdin:?}");
        assert_eq!(out.0.contains("Restore cancelled."), !restored, "{stdin:?}");
        assert!(out.1.contains("Restore will OVERWRITE"), "{stdin:?}");
    }
}

#[test]
fn a_state_directory_apart_from_the_code_tree_restores_like_bash() {
    let mut seen = Vec::new();
    for impl_name in ["bash", "rust"] {
        let code = tree("apart-code");
        let state = scratch(&format!("apart-state-{impl_name}"));
        let tmp = scratch(&format!("apart-tmp-{impl_name}"));
        fs::write(state.join("config.json"), OLD_CONFIG).expect("config");
        fs::copy(repo().join("VERSION"), state.join("VERSION")).expect("VERSION");
        let archive = pack(&state, &plain(BACKUP_CONFIG), &[]);
        let out = Command::new("bash")
            .arg(code.join("rigforge.sh"))
            .args(["restore", "-y"])
            .arg(&archive)
            .current_dir(&state)
            .env_remove("RIGFORGE_LIB")
            .env_remove("RIGFORGE_STATE")
            .env("RIGFORGE_HOME", &state)
            .env("NO_COLOR", "1")
            .env("TMPDIR", &tmp)
            .env("RIGFORGE_TEST_OVERRIDES", "1")
            .env("RIGFORGE_IMPL", impl_name)
            .env("RIGFORGE_BIN", env!("CARGO_BIN_EXE_rigforge-rs"))
            .stdin(Stdio::null())
            .output()
            .expect("bash runs");
        assert_eq!(out.status.code(), Some(0), "{impl_name}: {out:?}");
        assert_eq!(fs::read_dir(&tmp).expect("tmp").count(), 0);
        seen.push((normalised(&out, &state), disk(&state)));
    }
    assert_eq!(seen[0], seen[1]);
    assert!(seen[0].1.0.contains("\"label\": \"restored\""));
}

#[test]
fn the_not_kept_warning_follows_the_single_trailing_slash_strip_of_bash() {
    for (label, live, backup, warns) in [
        ("backup doubled", "{t}/live", "{t}/live//", true),
        ("live doubled", "{t}/live//", "{t}/live/", true),
        ("single against bare", "{t}/live", "{t}/live/", false),
        ("same", "{t}/live", "{t}/live", false),
    ] {
        let mut seen = Vec::new();
        for impl_name in ["bash", "rust"] {
            let (t, tmp) = setup(&format!("slash-{impl_name}"));
            let base = t.display().to_string();
            fs::write(
                t.join("config.json"),
                format!(
                    "{{\"HOME_DIR\":\"{}\",\"pools\":[{{\"url\":\"pool.example:3333\"}}]}}\n",
                    live.replace("{t}", &base)
                ),
            )
            .expect("config");
            let config = format!(
                "{{\"HOME_DIR\":\"{}\",\"pools\":[{{\"url\":\"pool.example:3333\"}}]}}\n",
                backup.replace("{t}", &base)
            );
            let archive = pack(&t, &plain(&config), &[]);
            let arg = archive.display().to_string();
            let out = run(&t, impl_name, &tmp, &["restore", "-y", &arg], "");
            assert_eq!(out.status.code(), Some(0), "{label} {impl_name}: {out:?}");
            seen.push(normalised(&out, &t));
        }
        assert_eq!(seen[0], seen[1], "{label}");
        assert_eq!(
            seen[0].1.contains("is not kept"),
            warns,
            "{label}: {:?}",
            seen[0]
        );
    }
}

#[test]
fn a_read_only_config_member_restores_like_bash() {
    let mut seen = Vec::new();
    for impl_name in ["bash", "rust"] {
        let (t, tmp) = setup(&format!("readonly-{impl_name}"));
        let src = t.join("src");
        fs::create_dir_all(&src).expect("src");
        fs::write(src.join("config.json"), BACKUP_CONFIG).expect("config");
        fs::set_permissions(src.join("config.json"), fs::Permissions::from_mode(0o400))
            .expect("chmod");
        let archive = t.join("ro.tar.gz");
        let status = Command::new("tar")
            .arg("-czf")
            .arg(&archive)
            .arg("-C")
            .arg(&src)
            .arg("config.json")
            .status()
            .expect("tar");
        assert!(status.success());
        let arg = archive.display().to_string();
        let out = run(&t, impl_name, &tmp, &["restore", "-y", &arg], "");
        assert_eq!(out.status.code(), Some(0), "{impl_name}: {out:?}");
        assert_eq!(fs::read_dir(&tmp).expect("tmp").count(), 0);
        seen.push((normalised(&out, &t), disk(&t)));
    }
    assert_eq!(seen[0], seen[1]);
    assert!(seen[0].1.0.contains("\"label\": \"restored\""));
}

#[test]
fn a_restore_through_the_installed_rigforge_link_matches_bash() {
    let mut seen = Vec::new();
    for impl_name in ["bash", "rust"] {
        let (t, tmp) = setup(&format!("link-{impl_name}"));
        let link = t.join("links").join("rigforge");
        fs::create_dir_all(link.parent().expect("links")).expect("links dir");
        std::os::unix::fs::symlink(t.join("rigforge.sh"), &link).expect("link");
        let archive = pack(&t, &plain(BACKUP_CONFIG), &[]);
        let out = Command::new(&link)
            .args(["restore", "-y"])
            .arg(&archive)
            .current_dir(&t)
            .env_remove("RIGFORGE_LIB")
            .env_remove("RIGFORGE_HOME")
            .env_remove("RIGFORGE_STATE")
            .env("NO_COLOR", "1")
            .env("TMPDIR", &tmp)
            .env("RIGFORGE_TEST_OVERRIDES", "1")
            .env("RIGFORGE_IMPL", impl_name)
            .env("RIGFORGE_BIN", env!("CARGO_BIN_EXE_rigforge-rs"))
            .stdin(Stdio::null())
            .output()
            .expect("link runs");
        assert_eq!(out.status.code(), Some(0), "{impl_name}: {out:?}");
        assert_eq!(fs::read_dir(&tmp).expect("tmp").count(), 0);
        seen.push((normalised(&out, &t), disk(&t)));
    }
    assert_eq!(seen[0], seen[1]);
    assert!(seen[0].1.0.contains("\"label\": \"restored\""));
}
