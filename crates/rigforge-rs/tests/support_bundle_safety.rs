#![allow(clippy::expect_used, clippy::panic, clippy::indexing_slicing)]

mod support_common;

use support_common::*;

#[test]
fn a_symlinked_tuning_file_never_ships_the_unredacted_config() {
    use std::fs;
    use std::os::unix::fs::symlink;
    let rig = Rig::new("tune-link", FULL);
    populate(&rig);
    let worker = rig.root.join("home/worker");
    for name in ["tune-overrides.json", "rigforge-tune.json", "xmrig.log"] {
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
        let manifest = text(&bundle.members["manifest.json"]);
        for name in [
            "tune-overrides.json",
            "rigforge-tune.json",
            "xmrig.log.tail",
        ] {
            assert!(!bundle.members.contains_key(name), "{label}: {name}");
            assert!(
                manifest.contains(&format!("{name}(not-regular-file)")),
                "{label}: {manifest}"
            );
        }
    }
}

#[test]
fn a_linked_miner_config_or_benchmark_record_is_never_followed() {
    use std::fs;
    use std::os::unix::fs::symlink;
    let rig = Rig::new("record-link", FULL);
    populate(&rig);
    for name in ["xmrig/build/config.json", "rigforge-bench.json"] {
        let path = rig.root.join("home/worker").join(name);
        let outside = rig.root.join(path.file_name().expect("name"));
        let outside = outside.with_extension("outside");
        fs::rename(&path, &outside).expect("move");
        symlink(&outside, &path).expect("link");
    }
    let (_, bash, rust) = assert_same_outcome(&rig, "record-link");
    for (label, bundle) in [("bash", &bash), ("rust", &rust)] {
        let manifest = text(&bundle.members["manifest.json"]);
        for (name, why) in [
            ("xmrig-config.redacted.json", "(not-regular-file)"),
            ("xmrig-logging.json", ""),
            ("rigforge-bench.json", "(absent-or-invalid)"),
        ] {
            assert!(!bundle.members.contains_key(name), "{label}: {name}");
            if !why.is_empty() {
                assert!(
                    manifest.contains(&format!("{name}{why}")),
                    "{label}: {manifest}"
                );
            }
        }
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

fn member_modes(archive: &std::path::Path) -> Vec<String> {
    let out = std::process::Command::new("tar")
        .arg("-tvzf")
        .arg(archive)
        .output()
        .expect("tar lists");
    text(&out.stdout)
        .lines()
        .filter(|line| {
            line.ends_with("tune-overrides.json") || line.ends_with("rigforge-tune.json")
        })
        .map(|line| {
            line.split_whitespace()
                .next()
                .unwrap_or_default()
                .to_string()
        })
        .collect()
}

#[test]
fn special_permission_bits_never_reach_a_tuning_member() {
    use std::fs;
    use std::os::unix::fs::PermissionsExt;
    let rig = Rig::new("setuid-tune", FULL);
    populate(&rig);
    for name in ["tune-overrides.json", "rigforge-tune.json"] {
        let path = rig.root.join("home/worker").join(name);
        fs::set_permissions(&path, fs::Permissions::from_mode(0o7755)).expect("chmod");
    }
    let mut seen = Vec::new();
    for impl_name in ["bash", "rust"] {
        for old in rig.archives() {
            fs::remove_file(old).expect("remove");
        }
        let out = rig.run(impl_name, &["support-bundle"]);
        assert_eq!(out.status.code(), Some(0), "{impl_name}");
        let modes = member_modes(&rig.archives()[0]);
        assert_eq!(modes.len(), 2, "{impl_name}: {modes:?}");
        for mode in &modes {
            assert!(
                !mode.contains(['s', 'S', 't', 'T']),
                "{impl_name}: special bit kept in {mode}"
            );
        }
        seen.push(modes);
    }
    assert_eq!(seen[0], seen[1], "member modes differ");
}

#[test]
fn an_existing_directory_at_the_archive_name_is_left_alone() {
    use std::fs;
    let rig = Rig::new("collide-dir", FULL);
    populate(&rig);
    rig.stub("date", "echo 20000101-000000");
    rig.stub("hostname", "echo collide-host");
    let dest = rig
        .root
        .join("rigforge-support-collide-host-20000101-000000.tar.gz");
    fs::create_dir_all(&dest).expect("dir");
    let mut seen = Vec::new();
    for impl_name in ["bash", "rust"] {
        let out = rig.run(impl_name, &["support-bundle"]);
        assert_eq!(out.status.code(), Some(1), "{impl_name}");
        assert_eq!(
            fs::read_dir(&dest).expect("dir").count(),
            0,
            "{impl_name}: something was published inside the directory"
        );
        assert!(
            text(&out.stdout)
                .lines()
                .all(|l| !l.starts_with("[INFO] Bundle:")),
            "{impl_name} reported a bundle"
        );
        seen.push(text(&out.stderr));
    }
    assert_eq!(seen[0], seen[1], "stderr");
}

#[test]
fn a_terminated_run_leaves_no_partial_archive_or_staging() {
    use std::fs;
    use std::os::unix::process::CommandExt;
    use std::time::{Duration, Instant};
    let real_tar = ["/usr/bin/tar", "/bin/tar"]
        .into_iter()
        .find(|p| std::path::Path::new(p).exists())
        .expect("tar");
    for group in [false, true] {
        for impl_name in ["bash", "rust"] {
            let label = format!("{impl_name} group={group}");
            let rig = Rig::new(&format!("sigterm-{impl_name}-{group}"), FULL);
            populate(&rig);
            let marker = rig.root.join("tar-started");
            rig.stub(
                "tar",
                &format!(
                    ": >\"{}\"\nsleep 2\nexec \"{real_tar}\" \"$@\"",
                    marker.display()
                ),
            );
            let mut child = rig
                .command(impl_name, &["support-bundle"])
                .stdout(std::process::Stdio::null())
                .stderr(std::process::Stdio::null())
                .process_group(0)
                .spawn()
                .expect("spawn");
            let start = Instant::now();
            while !marker.exists() {
                assert!(
                    start.elapsed() < Duration::from_secs(60),
                    "{label}: tar never started"
                );
                std::thread::sleep(Duration::from_millis(20));
            }
            let target = if group {
                format!("-{}", child.id())
            } else {
                child.id().to_string()
            };
            let killed = std::process::Command::new("kill")
                .args(["-TERM", "--", &target])
                .status()
                .expect("kill");
            assert!(killed.success(), "{label}: kill");
            let _ = child.wait();
            std::thread::sleep(Duration::from_secs(4));
            let left: Vec<String> = fs::read_dir(&rig.root)
                .expect("root")
                .filter_map(|e| e.ok())
                .map(|e| e.file_name().to_string_lossy().into_owned())
                .filter(|n| {
                    n.starts_with(".rigforge-support") || n.starts_with("rigforge-support-")
                })
                .collect();
            assert!(left.is_empty(), "{label}: left {left:?}");
            assert_eq!(rig.staging_left(), 0, "{label}: staging left");
        }
    }
}
