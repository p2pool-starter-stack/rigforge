#![allow(clippy::expect_used, clippy::panic, clippy::indexing_slicing)]

use std::ffi::OsStr;
use std::fs;
use std::os::unix::ffi::OsStrExt;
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

fn tree(name: &str, version: Option<&str>) -> PathBuf {
    let dir = scratch(name);
    fs::copy(repo().join("rigforge.sh"), dir.join("rigforge.sh")).expect("copy script");
    fs::create_dir(dir.join("util")).expect("util dir");
    for entry in fs::read_dir(repo().join("util")).expect("read util") {
        let entry = entry.expect("util entry");
        if entry.file_type().expect("type").is_file() {
            fs::copy(entry.path(), dir.join("util").join(entry.file_name())).expect("copy util");
        }
    }
    if let Some(text) = version {
        fs::write(dir.join("VERSION"), text).expect("write VERSION");
    }
    dir
}

fn run(tree: &Path, impl_name: &str, bin: &OsStr, args: &[&OsStr]) -> Output {
    Command::new("bash")
        .arg(tree.join("rigforge.sh"))
        .args(args)
        .current_dir(tree)
        .env_remove("RIGFORGE_LIB")
        .env_remove("RIGFORGE_HOME")
        .env("NO_COLOR", "1")
        .env("RIGFORGE_TEST_OVERRIDES", "1")
        .env("RIGFORGE_IMPL", impl_name)
        .env("RIGFORGE_BIN", bin)
        .output()
        .expect("bash runs")
}

fn same(tree: &Path, args: &[&OsStr]) {
    let bin = OsStr::new(env!("CARGO_BIN_EXE_rigforge-rs"));
    let bash = run(tree, "bash", bin, args);
    let rust = run(tree, "rust", bin, args);
    let label = format!("{args:?}");
    assert_eq!(bash.stdout, rust.stdout, "stdout for {label}");
    assert_eq!(bash.stderr, rust.stderr, "stderr for {label}");
    assert_eq!(bash.status.code(), rust.status.code(), "status for {label}");
}

fn strs<'a>(list: &'a [&'a str]) -> Vec<&'a OsStr> {
    list.iter().map(OsStr::new).collect()
}

#[test]
fn native_verbs_match_bash_byte_for_byte() {
    let t = tree("match", Some("9.8.7\n"));
    let cases: &[&[&str]] = &[
        &["help"],
        &["-h"],
        &["--help"],
        &["version"],
        &["--version"],
        &["-v"],
        &["completion", "bash"],
        &["completion", "zsh"],
        &["completion", "bash", "extra"],
        &["completion"],
        &["completion", ""],
        &["completion", "fish"],
        &["completion", "BASH"],
        &["help", ""],
        &["version", ""],
        &["help", "extra"],
        &["-h", "extra words"],
        &["--help", "-x"],
        &["version", "extra"],
        &["--version", "extra"],
        &["-v", "extra"],
        &["help", "a\\tb"],
        &["help", "\\033[1mred"],
        &["help", "x\\cy"],
        &["help", "\\0101\\x41\\x4\\q\\"],
        &["help", "\\\\n"],
        &["help", "it's"],
        &["version", "--"],
    ];
    for case in cases {
        same(&t, &strs(case));
    }
}

#[test]
fn arguments_that_are_not_utf8_match_bash() {
    let t = tree("bytes", Some("9.8.7\n"));
    let bad = OsStr::from_bytes(b"a\xffb\xc3");
    same(&t, &[OsStr::new("help"), bad]);
    same(&t, &[OsStr::new("completion"), bad]);
}

#[test]
fn version_reads_the_version_file_like_bash() {
    for (name, text) in [
        ("v-spaced", Some(" 1 . 2\t.3\r\n\n")),
        ("v-empty", Some("")),
        ("v-newline", Some("\n")),
        ("v-multiline", Some("1.0.0\n2.0.0\n")),
        ("v-missing", None),
    ] {
        let t = tree(name, text);
        for verb in ["version", "--version", "-v"] {
            same(&t, &strs(&[verb]));
        }
    }
}

#[test]
fn a_version_directory_is_not_a_file_like_in_bash() {
    let t = tree("v-dir", None);
    fs::create_dir(t.join("VERSION")).expect("VERSION dir");
    same(&t, &strs(&["version"]));
}

#[test]
fn rigforge_lib_names_the_version_file_like_bash() {
    let t = tree("lib", Some("1.1.1\n"));
    let lib = tree("lib-other", Some("2.2.2\n"));
    let bin = OsStr::new(env!("CARGO_BIN_EXE_rigforge-rs"));
    for impl_name in ["bash", "rust"] {
        let out = Command::new("bash")
            .arg(t.join("rigforge.sh"))
            .arg("version")
            .current_dir(&t)
            .env("RIGFORGE_LIB", &lib)
            .env_remove("RIGFORGE_HOME")
            .env("RIGFORGE_TEST_OVERRIDES", "1")
            .env("RIGFORGE_IMPL", impl_name)
            .env("RIGFORGE_BIN", bin)
            .output()
            .expect("bash runs");
        assert_eq!(out.stdout, b"RigForge 2.2.2\n", "{impl_name}");
    }
}

#[test]
fn the_binary_is_really_the_one_that_runs_in_rust_mode() {
    let t = tree("sentinel", Some("9.8.7\n"));
    let stand_in = t.join("stand-in");
    fs::write(&stand_in, "#!/bin/sh\necho native-ran \"$@\"\n").expect("write stand-in");
    let mut perms = fs::metadata(&stand_in).expect("meta").permissions();
    std::os::unix::fs::PermissionsExt::set_mode(&mut perms, 0o755);
    fs::set_permissions(&stand_in, perms).expect("chmod");
    for verb in [
        "version",
        "--version",
        "-v",
        "help",
        "-h",
        "--help",
        "completion",
        "backup",
        "restore",
        "support-bundle",
    ] {
        let out = run(&t, "rust", stand_in.as_os_str(), &strs(&[verb, "bash"]));
        assert_eq!(
            String::from_utf8_lossy(&out.stdout),
            format!("native-ran {verb} bash\n"),
            "{verb}"
        );
    }
    let list = fs::read_to_string(repo().join("util/impl-handover.sh")).expect("read handover");
    let line = list
        .lines()
        .find_map(|l| l.strip_prefix("_IMPL_NATIVE_VERBS=\""))
        .expect("native list");
    let mut native: Vec<&str> = line.trim_end_matches('"').split(' ').collect();
    native.sort_unstable();
    assert_eq!(
        native,
        [
            "--help",
            "--version",
            "-h",
            "-v",
            "backup",
            "completion",
            "help",
            "restore",
            "support-bundle",
            "version"
        ]
    );
    let out = run(&t, "rust", stand_in.as_os_str(), &strs(&["bogus-verb"]));
    assert!(!String::from_utf8_lossy(&out.stdout).contains("native-ran"));
}

#[test]
fn the_binary_run_directly_keeps_its_own_version_flag() {
    let out = Command::new(env!("CARGO_BIN_EXE_rigforge-rs"))
        .arg("--version")
        .env_remove("RIGFORGE_HOME")
        .output()
        .expect("runs");
    assert!(String::from_utf8_lossy(&out.stdout).starts_with("rigforge-rs "));
}

#[test]
fn a_verb_that_is_not_native_is_refused_by_the_binary() {
    let out = Command::new(env!("CARGO_BIN_EXE_rigforge-rs"))
        .arg("status")
        .env("RIGFORGE_HOME", repo())
        .output()
        .expect("runs");
    assert_eq!(out.status.code(), Some(2));
    assert!(out.stdout.is_empty());
}

#[test]
fn an_extra_argument_is_refused_before_an_unreadable_version_file_is_read() {
    use std::os::unix::fs::PermissionsExt;
    let t = tree("v-unreadable", Some("1.0.0\n"));
    let path = t.join("VERSION");
    fs::set_permissions(&path, fs::Permissions::from_mode(0o000)).expect("chmod");
    if fs::File::open(&path).is_ok() {
        return;
    }
    same(&t, &strs(&["version", "x"]));
    same(&t, &strs(&["-v", "x"]));
}
