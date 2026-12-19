#![allow(
    dead_code,
    clippy::expect_used,
    clippy::panic,
    clippy::indexing_slicing
)]

use std::collections::BTreeMap;
use std::ffi::OsStr;
use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Output};

pub const BIN: &str = env!("CARGO_BIN_EXE_rigforge-rs");
pub const SECRETS: [&str; 5] = [
    "FAKETOKEN_ce7a11",
    "FAKEBENCHTOKEN_9f21",
    "FAKEPASS_b0a7",
    "FAKEHTTPTOKEN_77aa",
    "4AbCdEfGh1234567890abcdefFAKEWALLETxyz9",
];

pub fn repo() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../..")
}

pub struct Rig {
    pub root: PathBuf,
    pub entry: Option<PathBuf>,
}

impl Rig {
    pub fn new(name: &str, config: &str) -> Rig {
        let root = PathBuf::from(env!("CARGO_TARGET_TMPDIR")).join(format!("sb-{name}"));
        let _ = fs::remove_dir_all(&root);
        fs::create_dir_all(root.join("util")).expect("util dir");
        let script = fs::read_to_string(repo().join("rigforge.sh")).expect("script");
        let guarded = script.replacen(
            "\nsupport_bundle() {\n",
            "\nsupport_bundle() {\n    [ -z \"${FORBID_BASH_BUNDLE:-}\" ] || error \"the Bash support_bundle ran\"\n",
            1,
        );
        assert_ne!(script, guarded, "support_bundle() not found in rigforge.sh");
        fs::write(root.join("rigforge.sh"), guarded).expect("script copy");
        fs::set_permissions(root.join("rigforge.sh"), fs::Permissions::from_mode(0o755))
            .expect("chmod script");
        for entry in fs::read_dir(repo().join("util")).expect("util") {
            let entry = entry.expect("entry");
            if entry.file_type().expect("type").is_file() {
                let dest = root.join("util").join(entry.file_name());
                fs::copy(entry.path(), &dest).expect("util");
                if entry.file_name() == "doctor-report.sh" {
                    let body = fs::read_to_string(&dest).expect("doctor-report");
                    let fake = body.replacen(
                        "\ndoctor_command() {\n",
                        "\ndoctor_command() {\n    if [ -e \"${0%/*}/fake-doctor\" ]; then printf '\\033[1;32mdoctor-ok\\033[0m\\n'; echo warn-line >&2; return 0; fi\n",
                        1,
                    );
                    assert_ne!(body, fake, "doctor_command() not found");
                    fs::write(&dest, fake).expect("patched doctor-report");
                }
            }
        }
        fs::write(root.join("VERSION"), "9.8.7\n").expect("version");
        let root = root.canonicalize().expect("root");
        for dir in ["home/worker/xmrig/build", "systemd", "tmp", "stubs"] {
            fs::create_dir_all(root.join(dir)).expect("dir");
        }
        let text = config.replace("@ROOT@", &root.display().to_string());
        fs::write(root.join("config.json"), text).expect("config");
        Rig { root, entry: None }
    }

    pub fn put(&self, relative: &str, body: &str) {
        let path = self.root.join(relative);
        fs::create_dir_all(path.parent().expect("parent")).expect("parent dir");
        fs::write(
            path,
            body.replace("@ROOT@", &self.root.display().to_string()),
        )
        .expect("write");
    }

    pub fn stub(&self, name: &str, body: &str) {
        let path = self.root.join("stubs").join(name);
        fs::write(&path, format!("#!/bin/sh\n{body}\n")).expect("stub");
        fs::set_permissions(&path, fs::Permissions::from_mode(0o755)).expect("chmod");
    }

    pub fn run(&self, impl_name: &str, args: &[&str]) -> Output {
        self.command(impl_name, args).output().expect("bash runs")
    }

    pub fn through_link(mut self) -> Rig {
        let link = self.root.join("links").join("rigforge");
        fs::create_dir_all(link.parent().expect("links")).expect("links dir");
        std::os::unix::fs::symlink(self.root.join("rigforge.sh"), &link).expect("link");
        self.entry = Some(link);
        self
    }

    pub fn command(&self, impl_name: &str, args: &[&str]) -> Command {
        let mut command = match &self.entry {
            Some(link) => Command::new(link),
            None => {
                let mut bash = Command::new("bash");
                bash.arg(self.root.join("rigforge.sh"));
                bash
            }
        };
        let path = format!(
            "{}:{}",
            self.root.join("stubs").display(),
            std::env::var("PATH").unwrap_or_default()
        );
        let forbid = (impl_name == "rust").then_some(("FORBID_BASH_BUNDLE", "1"));
        command
            .args(args)
            .current_dir(&self.root)
            .stdin(std::process::Stdio::null())
            .env_remove("RIGFORGE_LIB")
            .env_remove("RIGFORGE_HOME")
            .env_remove("RIGFORGE_STATE")
            .env("PATH", path)
            .env("TMPDIR", self.root.join("tmp"))
            .env("NO_COLOR", "1")
            .env("RIGFORGE_TEST_OVERRIDES", "1")
            .env("SYSTEMD_DIR", self.root.join("systemd"))
            .env("RIGFORGE_IMPL", impl_name)
            .env("RIGFORGE_BIN", BIN)
            .env_remove("FORBID_BASH_BUNDLE")
            .envs(forbid);
        command
    }

    pub fn archives(&self) -> Vec<PathBuf> {
        let mut found: Vec<PathBuf> = fs::read_dir(&self.root)
            .expect("root")
            .map(|e| e.expect("entry").path())
            .filter(|p| {
                p.file_name()
                    .and_then(OsStr::to_str)
                    .is_some_and(|n| n.starts_with("rigforge-support-") && n.ends_with(".tar.gz"))
            })
            .collect();
        found.sort();
        found
    }

    pub fn bundle(&self, impl_name: &str) -> (Output, Option<Bundle>) {
        for old in self.archives() {
            fs::remove_file(old).expect("remove old archive");
        }
        let out = self.run(impl_name, &["support-bundle"]);
        let bundle = self.archives().first().map(|archive| {
            let mode = fs::metadata(archive).expect("meta").permissions().mode() & 0o777;
            let into = self.root.join(format!("out-{impl_name}"));
            let _ = fs::remove_dir_all(&into);
            fs::create_dir_all(&into).expect("extract dir");
            let status = Command::new("tar")
                .arg("-xzf")
                .arg(archive)
                .arg("-C")
                .arg(&into)
                .status()
                .expect("tar");
            assert!(status.success(), "extract {impl_name}");
            Bundle {
                mode,
                members: read_tree(&into),
            }
        });
        (out, bundle)
    }

    pub fn staging_left(&self) -> usize {
        fs::read_dir(self.root.join("tmp")).expect("tmp").count()
    }
}

pub struct Bundle {
    pub mode: u32,
    pub members: BTreeMap<String, Vec<u8>>,
}

pub fn read_tree(dir: &Path) -> BTreeMap<String, Vec<u8>> {
    let mut found = BTreeMap::new();
    let mut pending = vec![dir.to_path_buf()];
    while let Some(next) = pending.pop() {
        for entry in fs::read_dir(&next).expect("read dir") {
            let path = entry.expect("entry").path();
            if path.is_dir() {
                pending.push(path);
            } else {
                let name = path
                    .strip_prefix(dir)
                    .expect("prefix")
                    .display()
                    .to_string();
                found.insert(name, fs::read(&path).expect("read"));
            }
        }
    }
    found
}

pub fn text(bytes: &[u8]) -> String {
    String::from_utf8_lossy(bytes).into_owned()
}

pub fn stable_members(bundle: &Bundle) -> BTreeMap<String, Vec<u8>> {
    bundle
        .members
        .iter()
        .filter(|(name, _)| !matches!(name.as_str(), "doctor.txt" | "system.txt"))
        .map(|(name, body)| (name.clone(), body.clone()))
        .collect()
}

pub fn lines_without_bundle_path(out: &Output) -> Vec<String> {
    text(&out.stdout)
        .lines()
        .map(|l| {
            if l.starts_with("[INFO] Bundle: ") {
                String::from("[INFO] Bundle: <archive>")
            } else {
                l.to_string()
            }
        })
        .collect()
}

pub const FULL: &str = r#"{ "HOME_DIR": "@ROOT@/home", "ACCESS_TOKEN": "FAKETOKEN_ce7a11", "ACCESS_TOKENS": {"bench": "FAKEBENCHTOKEN_9f21"}, "pools": [{"url": "pool.lan:3333", "user": "4AbCdEfGh1234567890abcdefFAKEWALLETxyz9", "pass": "FAKEPASS_b0a7"}] }"#;

pub fn populate(rig: &Rig) {
    rig.put(
        "home/worker/xmrig/build/config.json",
        r#"{ "colors": false, "print-time": 900, "http": {"access-token": "FAKEHTTPTOKEN_77aa"}, "pools": [{"url": "pool.lan:3333", "user": "4AbCdEfGh1234567890abcdefFAKEWALLETxyz9", "pass": "FAKEPASS_b0a7"}] }"#,
    );
    let log: String = (1..=700).map(|n| format!("line {n}\n")).collect();
    rig.put("home/worker/xmrig.log", &log);
    rig.put(
        "home/worker/tune-overrides.json",
        "{\"randomx\":{\"scratchpad_prefetch_mode\":2}}\n",
    );
    rig.put("home/worker/rigforge-tune.json", "{\"tuned\":true}\n");
    rig.put(
        "home/worker/rigforge-bench.json",
        "{\"seed\":\"abc123\",\"hash\":\"0123456789abcdef\",\"verdict\":\"verified\",\"id\":\"run1\",\"extra\":\"dropped\"}\n",
    );
    rig.put("systemd/xmrig.service", "[Service]\nExecStart=/bin/true\n");
    rig.put("systemd/rigforge-autotune.timer", "[Timer]\n");
}

pub fn assert_same_outcome(rig: &Rig, label: &str) -> (Output, Bundle, Bundle) {
    let (bash_out, bash) = rig.bundle("bash");
    let (rust_out, rust) = rig.bundle("rust");
    assert_eq!(
        text(&bash_out.stderr),
        text(&rust_out.stderr),
        "{label} stderr"
    );
    assert_eq!(
        bash_out.status.code(),
        rust_out.status.code(),
        "{label} status"
    );
    assert_eq!(
        lines_without_bundle_path(&bash_out),
        lines_without_bundle_path(&rust_out),
        "{label} stdout"
    );
    let (bash, rust) = (bash.expect("bash bundle"), rust.expect("rust bundle"));
    assert_eq!(
        bash.members.keys().collect::<Vec<_>>(),
        rust.members.keys().collect::<Vec<_>>(),
        "{label} members"
    );
    assert_eq!(
        stable_members(&bash),
        stable_members(&rust),
        "{label} contents"
    );
    assert_eq!(bash.mode, 0o600, "{label} bash mode");
    assert_eq!(rust.mode, 0o600, "{label} rust mode");
    assert_eq!(rig.staging_left(), 0, "{label} staging dir removed");
    (rust_out, bash, rust)
}
