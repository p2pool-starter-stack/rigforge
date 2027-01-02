use std::ffi::{OsStr, OsString};
use std::fs::{File, Permissions};
use std::io::Write;
use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
use std::path::Path;
use std::process::{Command, Stdio};

use crate::backup_cmd::command_text;
use crate::regular::OPEN_FLAGS;

fn sudo_user() -> Option<OsString> {
    if command_text("id", &["-u"]).as_deref() != Some(b"0") {
        return None;
    }
    std::env::var_os("SUDO_USER").filter(|user| !user.is_empty() && user != "root")
}

fn succeeds(program: &str, args: &[&OsStr]) -> bool {
    Command::new(program)
        .args(args)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .is_ok_and(|status| status.success())
}

pub fn open_to_sudo_user(dir: &Path) {
    if sudo_user().is_none() {
        return;
    }
    let Ok(opened) = File::options()
        .read(true)
        .custom_flags(OPEN_FLAGS)
        .open(dir)
    else {
        return;
    };
    if let Ok(meta) = opened.metadata()
        && meta.is_dir()
    {
        let mode = (meta.permissions().mode() & 0o7777) | 0o055;
        let _ = opened.set_permissions(Permissions::from_mode(mode));
    }
}

pub fn hand_to_sudo_user(archive: &Path) {
    let Some(user) = sudo_user() else {
        return;
    };
    let path = archive.as_os_str();
    if !succeeds("chown", &["-h".as_ref(), &user, path]) {
        let _ = writeln!(
            std::io::stderr(),
            "warning: could not hand {} to {}; it stays root-owned",
            archive.display(),
            user.to_string_lossy()
        );
        return;
    }
    let read: [&OsStr; 6] = [
        "-n".as_ref(),
        "-u".as_ref(),
        &user,
        "test".as_ref(),
        "-r".as_ref(),
        path,
    ];
    if !succeeds("sudo", &read) {
        let _ = writeln!(
            std::io::stderr(),
            "warning: {} cannot read {} without sudo; check the permissions of the folders above it",
            user.to_string_lossy(),
            archive.display()
        );
    }
}
