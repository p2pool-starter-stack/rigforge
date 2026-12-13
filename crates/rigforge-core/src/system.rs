use std::ffi::{OsStr, OsString};
use std::path::PathBuf;
use std::process::Command;

pub const DEFAULT_SYSTEMD_DIR: &str = "/etc/systemd/system";

pub fn systemd_dir(var: Option<OsString>) -> PathBuf {
    match var {
        Some(dir) if !dir.is_empty() => PathBuf::from(dir),
        _ => PathBuf::from(DEFAULT_SYSTEMD_DIR),
    }
}

pub fn systemctl<I, S>(args: I) -> Command
where
    I: IntoIterator<Item = S>,
    S: AsRef<OsStr>,
{
    let mut command = Command::new("systemctl");
    command.args(args);
    command
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn systemd_dir_defaults_when_unset_or_empty() {
        assert_eq!(systemd_dir(None), PathBuf::from("/etc/systemd/system"));
        assert_eq!(
            systemd_dir(Some(OsString::new())),
            PathBuf::from("/etc/systemd/system")
        );
    }

    #[test]
    fn systemd_dir_honours_the_override() {
        assert_eq!(
            systemd_dir(Some(OsString::from("/tmp/units"))),
            PathBuf::from("/tmp/units")
        );
    }

    #[test]
    fn systemctl_is_started_by_name_so_path_decides() {
        let command = systemctl(["is-active", "x.service"]);
        assert_eq!(command.get_program(), "systemctl");
        let args: Vec<&OsStr> = command.get_args().collect();
        assert_eq!(args, ["is-active", "x.service"]);
    }
}
