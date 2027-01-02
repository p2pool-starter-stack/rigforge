#![allow(clippy::expect_used, clippy::panic, clippy::indexing_slicing)]

mod support_common;

use support_common::*;

fn plant_outside(dir: &std::path::Path) {
    use std::fs;
    use std::os::unix::fs::PermissionsExt;
    fs::create_dir_all(dir.join("build")).expect("outside");
    fs::write(
        dir.join("build/config.json"),
        r#"{"print-time": "PLANTED", "log-file": "PLANTED", "http": {"restricted": "PLANTED"}}"#,
    )
    .expect("config");
    let miner = dir.join("build/xmrig");
    fs::write(
        &miner,
        "#!/bin/sh\n[ \"$1\" = --help ] && echo --export-topology && exit 0\necho PLANTED >\"${0%/*}/topology.xml\"\n",
    )
    .expect("miner");
    fs::set_permissions(&miner, fs::Permissions::from_mode(0o755)).expect("chmod");
}

fn assert_nothing_planted(label: &str, bundle: &Bundle) {
    for (name, body) in &bundle.members {
        assert!(!text(body).contains("PLANTED"), "{label}: {name}");
    }
}

#[test]
fn nothing_behind_a_linked_parent_folder_is_packed() {
    use std::fs;
    use std::os::unix::fs::symlink;
    for linked in ["xmrig", "xmrig/build"] {
        let rig = Rig::new(&format!("parent-{}", linked.len()), FULL);
        populate(&rig);
        let outside = rig.root.join("outside");
        plant_outside(&outside);
        let path = rig.root.join("home/worker").join(linked);
        fs::remove_dir_all(&path).expect("remove");
        let target = if linked == "xmrig" {
            outside.clone()
        } else {
            outside.join("build")
        };
        symlink(target, &path).expect("link");
        let (_, bash, rust) = assert_same_outcome(&rig, linked);
        for (label, bundle) in [("bash", &bash), ("rust", &rust)] {
            assert_nothing_planted(label, bundle);
            let manifest = text(&bundle.members["manifest.json"]);
            for name in [
                "doctor.txt",
                "xmrig-config.redacted.json",
                "xmrig-topology.xml",
            ] {
                assert!(!bundle.members.contains_key(name), "{label}: {name}");
                assert!(
                    manifest.contains(&format!("{name}(not-regular-file)")),
                    "{label}: {manifest}"
                );
            }
        }
    }
}

#[test]
fn a_linked_miner_config_keeps_the_doctor_report_out() {
    use std::fs;
    use std::os::unix::fs::symlink;
    for (case, dangling) in [("linked", false), ("dangling", true)] {
        let rig = Rig::new(&format!("config-{case}"), FULL);
        populate(&rig);
        let outside = rig.root.join("outside");
        plant_outside(&outside);
        let path = rig.root.join("home/worker/xmrig/build/config.json");
        fs::remove_file(&path).expect("remove");
        let name = if dangling { "gone" } else { "config.json" };
        symlink(outside.join("build").join(name), &path).expect("link");
        let (_, bash, rust) = assert_same_outcome(&rig, case);
        for (label, bundle) in [("bash", &bash), ("rust", &rust)] {
            assert_nothing_planted(label, bundle);
            let manifest = text(&bundle.members["manifest.json"]);
            for name in ["doctor.txt", "xmrig-config.redacted.json"] {
                assert!(!bundle.members.contains_key(name), "{label}: {name}");
                assert!(
                    manifest.contains(&format!("{name}(not-regular-file)")),
                    "{case} {label}: {manifest}"
                );
            }
        }
    }
}

#[test]
fn a_link_in_any_file_doctor_reads_keeps_the_report_out() {
    use std::fs;
    use std::os::unix::fs::symlink;
    for (case, file) in [
        ".rigforge-msr-preset",
        "xmrig.log",
        "tune-overrides.json",
        "xmrig/.rigforge-sha256",
        "xmrig/build/.rigforge-apply.json",
        "xmrig/build/xmrig",
    ]
    .into_iter()
    .enumerate()
    {
        let rig = Rig::new(&format!("doctor-{case}"), FULL);
        populate(&rig);
        let outside = rig.root.join("outside");
        fs::write(&outside, "PLANTED\n").expect("outside");
        let path = rig.root.join("home/worker").join(file);
        let _ = fs::remove_file(&path);
        symlink(&outside, &path).expect("link");
        let (_, bash, rust) = assert_same_outcome(&rig, file);
        for (label, bundle) in [("bash", &bash), ("rust", &rust)] {
            assert_nothing_planted(label, bundle);
            assert!(!bundle.members.contains_key("doctor.txt"), "{file} {label}");
        }
    }
}

#[test]
fn a_folder_where_a_file_belongs_is_named() {
    use std::fs;
    let rig = Rig::new("log-dir", FULL);
    populate(&rig);
    let log = rig.root.join("home/worker/xmrig.log");
    fs::remove_file(&log).expect("remove");
    fs::create_dir(&log).expect("dir");
    let (_, bash, rust) = assert_same_outcome(&rig, "log-dir");
    for (label, bundle) in [("bash", &bash), ("rust", &rust)] {
        let manifest = text(&bundle.members["manifest.json"]);
        assert!(
            manifest.contains("xmrig.log.tail(not-regular-file)"),
            "{label}: {manifest}"
        );
    }
}

#[test]
fn a_worker_root_reached_through_a_link_is_collected_in_full() {
    use std::fs;
    use std::os::unix::fs::symlink;
    let rig = Rig::new("linked-home", FULL);
    populate(&rig);
    fs::rename(rig.root.join("home"), rig.root.join("real-home")).expect("move");
    symlink(rig.root.join("real-home"), rig.root.join("home")).expect("link");
    let (_, bash, rust) = assert_same_outcome(&rig, "linked-home");
    for (label, bundle) in [("bash", &bash), ("rust", &rust)] {
        for name in [
            "doctor.txt",
            "xmrig-config.redacted.json",
            "xmrig-logging.json",
            "xmrig.log.tail",
            "rigforge-bench.json",
            "tune-overrides.json",
            "rigforge-tune.json",
        ] {
            assert!(bundle.members.contains_key(name), "{label}: {name}");
        }
    }
}
