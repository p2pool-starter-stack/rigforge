use std::ffi::{OsStr, OsString};
use std::fs::{self, File, OpenOptions};
use std::io;
use std::os::unix::ffi::{OsStrExt, OsStringExt};
use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

use rigforge_core::bundle::strip_ansi;
use rigforge_core::redact::redact_reader;
use rigforge_core::verbs::Context;

use crate::support_cmd::Paths;

const FACTS: &str = r#"f=$1; a=$2; out=$3; set --
source "$f" || exit
on_abort() {
    local ec=$?
    echo -e "${C_RED}[ERROR]${C_RESET} rigforge aborted while running 'support-bundle' (exit $ec)." >&2
    echo "  Re-run with 'bash -x $a' to trace the exact command." >&2
}
trap on_abort ERR
wr=$(_worker_root_from_config)
printf '%s\0' "$OS_TYPE" "$SYSTEMD_DIR" "$SERVICE_NAME" "$wr" >"$out""#;
const HELPER: &str = "f=$1; fn=$2; shift 2; args=(\"$@\"); set --; source \"$f\" || exit; set +e; \"$fn\" ${args[@]+\"${args[@]}\"}";
const HELPER_NAME: &str = "rigforge-support-helper";
const DOCTOR: &str = "\"$0\" doctor </dev/null 2>&1 || true";
const LOG_TAIL_LINES: &str = "500";
const SERVICE_FILES: [&str; 2] = ["rigforge-autotune.service", "rigforge-autotune.timer"];

#[derive(Default)]
pub(crate) struct Ledger {
    pub(crate) collected: Vec<String>,
    pub(crate) skipped: Vec<String>,
}

impl Ledger {
    fn take(&mut self, name: &str) {
        self.collected.push(name.to_string());
    }

    fn skip(&mut self, name: &str) {
        self.skipped.push(name.to_string());
    }
}

pub(crate) struct Facts {
    os: String,
    systemd_dir: PathBuf,
    service: String,
    worker_root: PathBuf,
}

pub(crate) fn lossy(bytes: &[u8]) -> String {
    String::from_utf8_lossy(bytes).into_owned()
}

pub(crate) fn trim_newlines(mut bytes: Vec<u8>) -> Vec<u8> {
    while bytes.last() == Some(&b'\n') {
        bytes.pop();
    }
    bytes
}

pub(crate) fn exit_code(status: std::process::ExitStatus) -> u8 {
    use std::os::unix::process::ExitStatusExt;
    status
        .code()
        .or_else(|| status.signal().map(|signal| 128 + signal))
        .and_then(|c| u8::try_from(c).ok())
        .filter(|c| *c != 0)
        .unwrap_or(1)
}

pub(crate) fn script_arg(script: &Path) -> OsString {
    if script.as_os_str().as_bytes().contains(&b'/') {
        script.as_os_str().to_os_string()
    } else {
        Path::new(".").join(script).into_os_string()
    }
}

pub(crate) fn facts(argv0: &[u8], script: &Path, out: &Path) -> Result<Facts, u8> {
    let status = Command::new("bash")
        .arg("-c")
        .arg(FACTS)
        .arg(HELPER_NAME)
        .arg(script_arg(script))
        .arg(OsStr::from_bytes(argv0))
        .arg(out)
        .stdin(Stdio::null())
        .status()
        .map_err(|_| 1u8)?;
    if !status.success() {
        return Err(exit_code(status));
    }
    let bytes = fs::read(out).map_err(|_| 1u8)?;
    let _ = fs::remove_file(out);
    let mut fields = bytes.split(|b| *b == 0);
    let mut next = || fields.next().unwrap_or_default().to_vec();
    Ok(Facts {
        os: lossy(&next()),
        systemd_dir: PathBuf::from(OsString::from_vec(next())),
        service: lossy(&next()),
        worker_root: PathBuf::from(OsString::from_vec(next())),
    })
}

fn helper(script: &Path, name: &str, args: &[&OsStr]) -> Command {
    let mut command = Command::new("bash");
    command
        .arg("-c")
        .arg(HELPER)
        .arg(HELPER_NAME)
        .arg(script_arg(script))
        .arg(name)
        .args(args);
    command
}

fn redact_into(source: &Path, dest: &Path) -> bool {
    let Ok(input) = File::open(source) else {
        return false;
    };
    let written = redact_reader(input).is_ok_and(|out| fs::write(dest, out).is_ok());
    if !written {
        let _ = fs::remove_file(dest);
    }
    written
}

fn copy_regular(source: &Path, dest: &Path, before: &fs::Metadata) -> bool {
    let Ok(mut input) = File::open(source) else {
        return false;
    };
    let Ok(opened) = input.metadata() else {
        return false;
    };
    if !opened.is_file() || opened.dev() != before.dev() || opened.ino() != before.ino() {
        return false;
    }
    let Ok(mut output) = OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(opened.mode() & 0o7777)
        .open(dest)
    else {
        return false;
    };
    let copied = io::copy(&mut input, &mut output).is_ok();
    if !copied {
        let _ = fs::remove_file(dest);
    }
    copied
}

pub(crate) fn command_text(program: &str, args: &[&str], stderr: Stdio) -> Result<Vec<u8>, u8> {
    let out = Command::new(program)
        .args(args)
        .stdin(Stdio::null())
        .stderr(stderr)
        .output()
        .map_err(|_| 127u8)?;
    if out.status.success() {
        Ok(trim_newlines(out.stdout))
    } else {
        Err(exit_code(out.status))
    }
}

fn append_system(file: &File, program: &str, args: &[&str]) {
    if let Ok(copy) = file.try_clone() {
        let _ = Command::new(program)
            .args(args)
            .stdin(Stdio::null())
            .stdout(copy)
            .stderr(Stdio::null())
            .status();
    }
}

fn collect_system(os: &str, stage: &Path, ledger: &mut Ledger) {
    let Ok(file) = File::create(stage.join("system.txt")) else {
        return;
    };
    append_system(&file, "uname", &["-a"]);
    if os == "Linux" {
        append_system(&file, "lscpu", &[]);
        append_system(&file, "free", &["-h"]);
    } else {
        append_system(&file, "sysctl", &["-n", "machdep.cpu.brand_string"]);
        append_system(&file, "sysctl", &["-n", "hw.memsize"]);
    }
    ledger.take("system.txt");
}

pub(crate) fn collect(
    ctx: &Context<'_>,
    paths: &Paths<'_>,
    version: &[u8],
    facts: &Facts,
    stage: &Path,
) -> Ledger {
    let script = paths.script;
    let wr = &facts.worker_root;
    let mut ledger = Ledger::default();

    if fs::write(stage.join("version.txt"), version).is_ok() {
        ledger.take("version.txt");
    }

    let doctor = Command::new("bash")
        .arg("-c")
        .arg(DOCTOR)
        .arg(OsStr::from_bytes(ctx.argv0))
        .stdin(Stdio::null())
        .output();
    if let Ok(doctor) = doctor
        && fs::write(stage.join("doctor.txt"), strip_ansi(&doctor.stdout)).is_ok()
    {
        ledger.take("doctor.txt");
    }

    if redact_into(
        &paths.state.join("config.json"),
        &stage.join("config.redacted.json"),
    ) {
        ledger.take("config.redacted.json");
    } else {
        ledger.skip("config.redacted.json(unparseable)");
    }

    let built = wr.join("xmrig/build/config.json");
    if !wr.as_os_str().is_empty() && built.is_file() {
        if redact_into(&built, &stage.join("xmrig-config.redacted.json")) {
            ledger.take("xmrig-config.redacted.json");
        } else {
            ledger.skip("xmrig-config.redacted.json(unparseable)");
        }
        if let Ok(input) = File::open(&built)
            && let Ok(output) = File::create(stage.join("xmrig-logging.json"))
            && helper(script, "_xmrig_logging_in_effect", &[])
                .stdin(input)
                .stdout(output)
                .stderr(Stdio::null())
                .status()
                .is_ok_and(|s| s.success())
        {
            ledger.take("xmrig-logging.json");
        }
    }

    let log = wr.join("xmrig.log");
    if !wr.as_os_str().is_empty()
        && log.is_file()
        && let Ok(output) = File::create(stage.join("xmrig.log.tail"))
        && Command::new("tail")
            .args(["-n", LOG_TAIL_LINES])
            .arg(&log)
            .stdout(output)
            .stderr(Stdio::null())
            .status()
            .is_ok_and(|s| s.success())
    {
        ledger.take("xmrig.log.tail");
    }

    let bench = wr.join("rigforge-bench.json");
    let bench_out = stage.join("rigforge-bench.json");
    let bench_ok = bench.is_file()
        && File::create(&bench_out).is_ok_and(|output| {
            helper(script, "_bench_bundle", &[bench.as_os_str()])
                .stdout(output)
                .status()
                .is_ok_and(|s| s.success())
        });
    if bench_ok {
        ledger.take("rigforge-bench.json");
    } else {
        let _ = fs::remove_file(&bench_out);
        ledger.skip("rigforge-bench.json(absent-or-invalid)");
    }

    for name in ["tune-overrides.json", "rigforge-tune.json"] {
        let source = wr.join(name);
        if wr.as_os_str().is_empty() {
            continue;
        }
        match fs::symlink_metadata(&source) {
            Ok(meta) if meta.file_type().is_symlink() => {
                ledger.skip(&format!("{name}(not-regular-file)"));
            }
            Ok(meta) if meta.is_file() && copy_regular(&source, &stage.join(name), &meta) => {
                ledger.take(name);
            }
            _ => {}
        }
    }

    let service = format!("{}.service", facts.service);
    for name in std::iter::once(service.as_str()).chain(SERVICE_FILES) {
        let source = facts.systemd_dir.join(name);
        if source.is_file()
            && Command::new("cp")
                .arg(&source)
                .arg(stage.join(name))
                .stderr(Stdio::null())
                .status()
                .is_ok_and(|s| s.success())
        {
            ledger.take(name);
        }
    }

    match topology(script, wr, &stage.join("xmrig-topology.xml")) {
        None => ledger.take("xmrig-topology.xml"),
        Some(why) => ledger.skip(&format!("xmrig-topology.xml({why})")),
    }
    collect_system(&facts.os, stage, &mut ledger);
    ledger
}

fn topology(script: &Path, wr: &Path, dest: &Path) -> Option<String> {
    const NONE: &str = "no-worker-root";
    if wr.as_os_str().is_empty() {
        return Some(String::from(NONE));
    }
    let out = helper(
        script,
        "_bundle_topology",
        &[wr.as_os_str(), dest.as_os_str()],
    )
    .stdout(Stdio::piped())
    .stderr(Stdio::inherit())
    .output();
    let Ok(out) = out else {
        return Some(String::from("helper-unavailable"));
    };
    if out.status.success() {
        return None;
    }
    let why = lossy(&trim_newlines(out.stdout));
    Some(if why.is_empty() {
        String::from(NONE)
    } else {
        why
    })
}
