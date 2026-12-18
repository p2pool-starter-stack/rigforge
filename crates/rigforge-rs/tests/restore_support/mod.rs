#![allow(
    dead_code,
    clippy::expect_used,
    clippy::panic,
    clippy::indexing_slicing
)]

use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::process::{Command, Output, Stdio};

pub fn repo() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../..")
}

pub fn scratch(name: &str) -> PathBuf {
    let dir = PathBuf::from(env!("CARGO_TARGET_TMPDIR")).join(name);
    let _ = fs::remove_dir_all(&dir);
    fs::create_dir_all(&dir).expect("scratch dir");
    dir.canonicalize().expect("canonical scratch dir")
}

pub fn tree(name: &str) -> PathBuf {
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

pub fn run(tree: &Path, impl_name: &str, tmp: &Path, args: &[&str], stdin: &str) -> Output {
    run_path(tree, impl_name, tmp, args, stdin, None)
}

pub fn run_path(
    tree: &Path,
    impl_name: &str,
    tmp: &Path,
    args: &[&str],
    stdin: &str,
    path: Option<&Path>,
) -> Output {
    let mut cmd = Command::new("bash");
    if let Some(dir) = path {
        let old = std::env::var("PATH").expect("PATH");
        cmd.env("PATH", format!("{}:{old}", dir.display()));
    }
    let mut child = cmd
        .arg(tree.join("rigforge.sh"))
        .args(args)
        .current_dir(tree)
        .env_remove("RIGFORGE_LIB")
        .env_remove("RIGFORGE_HOME")
        .env_remove("RIGFORGE_STATE")
        .env("NO_COLOR", "1")
        .env("TMPDIR", tmp)
        .env("RIGFORGE_TEST_OVERRIDES", "1")
        .env("RIGFORGE_IMPL", impl_name)
        .env("RIGFORGE_BIN", env!("CARGO_BIN_EXE_rigforge-rs"))
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .expect("bash runs");
    child
        .stdin
        .take()
        .expect("stdin")
        .write_all(stdin.as_bytes())
        .expect("write stdin");
    child.wait_with_output().expect("bash finishes")
}

pub const BACKUP_CONFIG: &str = "{\"HOME_DIR\":\"/data/other\",\"pools\":[{\"url\":\"pool.example:3333\"}],\"label\":\"restored\"}\n";
pub const OLD_CONFIG: &str = "{\"pools\":[{\"url\":\"pool.example:3333\"}],\"label\":\"old\"}\n";

pub struct Backup {
    pub members: Vec<(&'static str, String)>,
    pub manifest: Option<String>,
}

pub fn plain(config: &str) -> Backup {
    Backup {
        members: vec![("config.json", config.to_string())],
        manifest: Some("{\"source_host\":\"rig-7\"}\n".to_string()),
    }
}

pub fn pack(dir: &Path, backup: &Backup, extra: &[&str]) -> PathBuf {
    let src = dir.join("src");
    fs::create_dir_all(&src).expect("src");
    let mut names: Vec<&str> = Vec::new();
    for (name, body) in &backup.members {
        fs::write(src.join(name), body).expect("member");
        names.push(name);
    }
    if let Some(m) = &backup.manifest {
        fs::write(src.join("rigforge-backup.json"), m).expect("manifest");
        names.push("rigforge-backup.json");
    }
    let archive = dir.join("in.tar.gz");
    let status = Command::new("tar")
        .args(extra)
        .arg("-czf")
        .arg(&archive)
        .arg("-C")
        .arg(&src)
        .args(&names)
        .status()
        .expect("tar");
    assert!(status.success());
    archive
}

pub fn setup(name: &str) -> (PathBuf, PathBuf) {
    let t = tree(name);
    fs::write(t.join("config.json"), OLD_CONFIG).expect("config");
    let tmp = scratch(&format!("{name}-tmp"));
    (t, tmp)
}

pub fn normalised(out: &Output, tree: &Path) -> Out {
    let strip = |bytes: &[u8]| {
        let text = String::from_utf8_lossy(bytes).replace(tree.to_str().expect("utf8"), "TREE");
        let mut result = String::new();
        for l in text.lines().filter(|l| !l.starts_with("jq: ")) {
            let l = match l.find("-restore-") {
                Some(at) => format!("{}-restore-PID.json", &l[..at]),
                None => l.to_string(),
            };
            let l = match l.find("/config-2") {
                Some(at) => format!("{}/config-STAMP", &l[..at]),
                None => l,
            };
            result.push_str(&l);
            result.push('\n');
        }
        result
    };
    (strip(&out.stdout), strip(&out.stderr), out.status.code())
}

pub type Out = (String, String, Option<i32>);
pub type Disk = (String, usize, Option<String>, String);

pub fn disk(t: &Path) -> Disk {
    let config = fs::read_to_string(t.join("config.json")).unwrap_or_default();
    let snaps = fs::read_dir(t.join("config-backups")).map_or(0, Iterator::count);
    let snap = fs::read_dir(t.join("config-backups"))
        .ok()
        .and_then(|mut d| d.next())
        .and_then(|e| fs::read_to_string(e.ok()?.path()).ok());
    let tuning = [
        "tune-overrides.json",
        "rigforge-tune.json",
        "rigforge-bios.json",
    ]
    .iter()
    .filter_map(|n| {
        let p = t.join("data/worker").join(n);
        fs::read_to_string(&p).ok().map(|b| format!("{n}={b}"))
    })
    .collect::<Vec<_>>()
    .join("|");
    (config, snaps, snap, tuning)
}

pub fn both(
    name: &str,
    backup: &Backup,
    args_for: impl Fn(&Path) -> Vec<String>,
    stdin: &str,
) -> (Out, Disk) {
    let mut seen = Vec::new();
    for impl_name in ["bash", "rust"] {
        let (t, tmp) = setup(&format!("{name}-{impl_name}"));
        let archive = pack(&t, backup, &[]);
        let args = args_for(&archive);
        let argv: Vec<&str> = args.iter().map(String::as_str).collect();
        let out = run(&t, impl_name, &tmp, &argv, stdin);
        assert_eq!(
            fs::read_dir(&tmp).expect("tmp").count(),
            0,
            "{name} {impl_name} left staging"
        );
        seen.push((normalised(&out, &t), disk(&t)));
    }
    assert_eq!(seen[0], seen[1], "{name}");
    seen.remove(0)
}

pub fn yes(archive: &Path) -> Vec<String> {
    vec!["restore".into(), "-y".into(), archive.display().to_string()]
}

pub fn both_raw(name: &str, make: impl Fn(&Path) -> PathBuf) -> (Out, Disk) {
    let mut seen = Vec::new();
    for impl_name in ["bash", "rust"] {
        let (t, tmp) = setup(&format!("{name}-{impl_name}"));
        let archive = make(&t);
        let arg = archive.display().to_string();
        let out = run(&t, impl_name, &tmp, &["restore", "-y", &arg], "");
        assert_eq!(
            fs::read_dir(&tmp).expect("tmp").count(),
            0,
            "{name} {impl_name} left staging"
        );
        seen.push((normalised(&out, &t), disk(&t)));
    }
    assert_eq!(seen[0], seen[1], "{name}");
    seen.remove(0)
}
