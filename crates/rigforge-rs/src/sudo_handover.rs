use std::path::Path;
use std::process::{Command, Stdio};

use crate::backup_cmd::command_text;

pub fn hand_to_sudo_user(archive: &Path) {
    if command_text("id", &["-u"]).as_deref() != Some(b"0") {
        return;
    }
    let Some(user) = std::env::var_os("SUDO_USER") else {
        return;
    };
    if user.is_empty() || user == "root" {
        return;
    }
    let _ = Command::new("chown")
        .arg("-h")
        .arg(user)
        .arg(archive)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status();
}
