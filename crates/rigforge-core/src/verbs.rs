use crate::echo::echo_e;

const USAGE: &str = include_str!("verbs/usage.txt");
const COMPLETION: &str = include_str!("verbs/completion.bash");
const ZSH_PRELUDE: &str = "autoload -U +X bashcompinit && bashcompinit\n";

pub const NATIVE_VERBS: &[&str] = &[
    "version",
    "--version",
    "-v",
    "help",
    "-h",
    "--help",
    "completion",
];

const NO_EXTRA_ARGUMENT: &[&str] = &["version", "--version", "-v", "help", "-h", "--help"];

pub struct Context<'a> {
    pub argv0: &'a [u8],
    pub color: bool,
    pub version_file: Option<&'a [u8]>,
}

#[derive(Debug, PartialEq, Eq)]
pub struct Outcome {
    pub stdout: Vec<u8>,
    pub stderr: Vec<u8>,
    pub status: u8,
}

impl Outcome {
    fn ok(stdout: Vec<u8>) -> Self {
        Outcome {
            stdout,
            stderr: Vec::new(),
            status: 0,
        }
    }
}

pub fn use_color(stdout_is_terminal: bool, no_color: Option<&[u8]>) -> bool {
    stdout_is_terminal && no_color.is_none_or(<[u8]>::is_empty)
}

pub fn is_native(verb: &[u8]) -> bool {
    NATIVE_VERBS.iter().any(|v| v.as_bytes() == verb)
}

pub fn run(ctx: &Context<'_>, args: &[Vec<u8>]) -> Option<Outcome> {
    let verb = args.first()?;
    if !is_native(verb) {
        return None;
    }
    if NO_EXTRA_ARGUMENT
        .iter()
        .any(|v| v.as_bytes() == verb.as_slice())
        && let Some(extra) = args.get(1)
        && !extra.is_empty()
    {
        let mut msg = b"Unexpected argument for ".to_vec();
        msg.extend_from_slice(verb);
        msg.extend_from_slice(b": '");
        msg.extend_from_slice(extra);
        msg.extend_from_slice(b"'. Run '");
        msg.extend_from_slice(ctx.argv0);
        msg.extend_from_slice(b" help'.");
        return Some(error(ctx, &msg));
    }
    Some(match verb.as_slice() {
        b"version" | b"--version" | b"-v" => version(ctx),
        b"completion" => completion(ctx, args.get(1).map(Vec::as_slice).unwrap_or(b"")),
        _ => Outcome::ok(usage(ctx.argv0)),
    })
}

pub fn error(ctx: &Context<'_>, msg: &[u8]) -> Outcome {
    let (red, reset): (&[u8], &[u8]) = if ctx.color {
        (b"\\033[1;31m", b"\\033[0m")
    } else {
        (b"", b"")
    };
    let mut line = red.to_vec();
    line.extend_from_slice(b"[ERROR]");
    line.extend_from_slice(reset);
    line.push(b' ');
    line.extend_from_slice(msg);
    Outcome {
        stdout: Vec::new(),
        stderr: echo_e(&line),
        status: 1,
    }
}

fn usage(argv0: &[u8]) -> Vec<u8> {
    let (head, tail) = USAGE.split_once("$0").unwrap_or((USAGE, ""));
    let mut out = head.as_bytes().to_vec();
    out.extend_from_slice(argv0);
    out.extend_from_slice(tail.as_bytes());
    out
}

pub fn version_text(version_file: Option<&[u8]>) -> Vec<u8> {
    let mut out = b"RigForge ".to_vec();
    match version_file {
        None => out.extend_from_slice(b"unknown"),
        Some(text) => out.extend(text.iter().copied().filter(|b| !is_space(*b))),
    }
    out.push(b'\n');
    out
}

fn version(ctx: &Context<'_>) -> Outcome {
    Outcome::ok(version_text(ctx.version_file))
}

fn is_space(b: u8) -> bool {
    b == 0 || matches!(b, b' ' | b'\t' | b'\n' | 0x0b | 0x0c | b'\r')
}

fn completion(ctx: &Context<'_>, shell: &[u8]) -> Outcome {
    match shell {
        b"bash" => Outcome::ok(COMPLETION.as_bytes().to_vec()),
        b"zsh" => {
            let mut out = ZSH_PRELUDE.as_bytes().to_vec();
            out.extend_from_slice(COMPLETION.as_bytes());
            Outcome::ok(out)
        }
        _ => {
            let mut msg = b"Usage: ".to_vec();
            msg.extend_from_slice(ctx.argv0);
            msg.extend_from_slice(b" completion bash|zsh");
            error(ctx, &msg)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn args(list: &[&str]) -> Vec<Vec<u8>> {
        list.iter().map(|s| s.as_bytes().to_vec()).collect()
    }

    fn ctx(version_file: Option<&[u8]>, color: bool) -> Context<'_> {
        Context {
            argv0: b"./rigforge.sh",
            color,
            version_file,
        }
    }

    #[test]
    fn a_verb_that_is_not_native_is_not_handled() {
        assert_eq!(run(&ctx(None, false), &args(&["status"])), None);
        assert_eq!(run(&ctx(None, false), &args(&[])), None);
        assert_eq!(run(&ctx(None, false), &args(&["help2"])), None);
    }

    #[test]
    fn every_alias_of_version_prints_the_trimmed_file() {
        for verb in ["version", "--version", "-v"] {
            let got = run(&ctx(Some(b" 1.2.3\n"), false), &args(&[verb]));
            assert_eq!(
                got,
                Some(Outcome::ok(b"RigForge 1.2.3\n".to_vec())),
                "{verb}"
            );
        }
    }

    #[test]
    fn version_removes_every_whitespace_byte_like_tr_does() {
        let got = run(
            &ctx(Some(b"1 .\t2\x0b\x0c\r\n.3\n"), false),
            &args(&["version"]),
        );
        assert_eq!(got, Some(Outcome::ok(b"RigForge 1.2.3\n".to_vec())));
    }

    #[test]
    fn version_drops_nul_bytes_like_a_shell_variable() {
        let got = run(&ctx(Some(b"1.2\x00.3\n"), false), &args(&["version"]));
        assert_eq!(got, Some(Outcome::ok(b"RigForge 1.2.3\n".to_vec())));
    }

    #[test]
    fn colour_needs_a_terminal_and_an_empty_no_color() {
        assert!(use_color(true, None));
        assert!(use_color(true, Some(b"")));
        assert!(!use_color(true, Some(b"1")));
        assert!(!use_color(false, None));
        assert!(!use_color(false, Some(b"")));
    }

    #[test]
    fn version_without_a_file_is_unknown_and_an_empty_file_is_empty() {
        assert_eq!(
            run(&ctx(None, false), &args(&["version"])),
            Some(Outcome::ok(b"RigForge unknown\n".to_vec()))
        );
        assert_eq!(
            run(&ctx(Some(b"\n"), false), &args(&["version"])),
            Some(Outcome::ok(b"RigForge \n".to_vec()))
        );
    }

    #[test]
    fn help_prints_the_usage_with_the_name_it_was_called_by() {
        for verb in ["help", "-h", "--help"] {
            let got = run(&ctx(None, false), &args(&[verb])).map(|o| o.stdout);
            let text = String::from_utf8(got.unwrap_or_default()).unwrap_or_default();
            assert!(text.contains("Usage: ./rigforge.sh [command]\n"), "{verb}");
            assert!(text.starts_with("RigForge — provision"), "{verb}");
            assert!(!text.contains("$0"), "{verb}");
        }
    }

    #[test]
    fn an_extra_argument_is_refused_for_version_and_help_but_an_empty_one_is_not() {
        for verb in ["version", "--version", "-v", "help", "-h", "--help"] {
            let got = run(&ctx(None, false), &args(&[verb, "x y"]));
            let want = format!(
                "[ERROR] Unexpected argument for {verb}: 'x y'. Run './rigforge.sh help'.\n"
            );
            assert_eq!(
                got,
                Some(Outcome {
                    stdout: Vec::new(),
                    stderr: want.into_bytes(),
                    status: 1
                }),
                "{verb}"
            );
            let empty = run(&ctx(Some(b"1\n"), false), &args(&[verb, ""]));
            assert_eq!(empty.map(|o| o.status), Some(0), "{verb}");
        }
    }

    #[test]
    fn errors_get_color_only_when_asked_and_escape_codes_in_arguments_are_interpreted() {
        let got = run(&ctx(None, true), &args(&["help", "a\\tb"])).map(|o| o.stderr);
        assert_eq!(
            got,
            Some(b"\x1b[1;31m[ERROR]\x1b[0m Unexpected argument for help: 'a\tb'. Run './rigforge.sh help'.\n".to_vec())
        );
    }

    #[test]
    fn completion_prints_bash_and_zsh_scripts() {
        let bash = run(&ctx(None, false), &args(&["completion", "bash"])).map(|o| o.stdout);
        let zsh = run(&ctx(None, false), &args(&["completion", "zsh"])).map(|o| o.stdout);
        let bash = bash.unwrap_or_default();
        let zsh = zsh.unwrap_or_default();
        assert!(bash.starts_with(b"_rigforge_verbs="));
        assert!(bash.ends_with(b"./rigforge.sh\n"));
        assert!(zsh.starts_with(b"autoload -U +X bashcompinit && bashcompinit\n_rigforge_verbs="));
        assert!(zsh.ends_with(&bash));
    }

    #[test]
    fn completion_ignores_extra_arguments_and_rejects_other_shells() {
        let extra = run(&ctx(None, false), &args(&["completion", "bash", "zsh"]));
        assert_eq!(extra.map(|o| o.status), Some(0));
        for shell in [
            &["completion"][..],
            &["completion", ""],
            &["completion", "fish"],
            &["completion", "BASH"],
        ] {
            let got = run(&ctx(None, false), &args(shell));
            assert_eq!(
                got,
                Some(Outcome {
                    stdout: Vec::new(),
                    stderr: b"[ERROR] Usage: ./rigforge.sh completion bash|zsh\n".to_vec(),
                    status: 1
                }),
                "{shell:?}"
            );
        }
    }
}
