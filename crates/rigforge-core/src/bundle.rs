use crate::emit::pretty;
use crate::json::Value;
use crate::num::JqMode;

pub const NOT_COLLECTED: [&str; 4] = [
    "journalctl (system-wide)",
    "shell history",
    "unredacted configs",
    "backups/",
];

pub fn strip_ansi(input: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(input.len());
    let mut at = 0;
    while let Some(&byte) = input.get(at) {
        if byte == 0x1b
            && input.get(at + 1) == Some(&b'[')
            && let Some(end) = sgr_end(input, at + 2)
        {
            at = end;
            continue;
        }
        out.push(byte);
        at += 1;
    }
    out
}

fn sgr_end(input: &[u8], start: usize) -> Option<usize> {
    let mut at = start;
    while let Some(&byte) = input.get(at) {
        match byte {
            b'0'..=b'9' | b';' => at += 1,
            b'm' => return Some(at + 1),
            _ => return None,
        }
    }
    None
}

fn strings(items: &[String]) -> Value {
    Value::Arr(items.iter().cloned().map(Value::Str).collect())
}

pub fn manifest(version: &str, host: &str, collected: &[String], skipped: &[String]) -> String {
    let mut not_collected: Vec<String> = NOT_COLLECTED.iter().map(|s| (*s).to_string()).collect();
    not_collected.extend(skipped.iter().cloned());
    let doc = Value::Obj(vec![
        (String::from("rigforge"), Value::Str(version.to_string())),
        (String::from("source_host"), Value::Str(host.to_string())),
        (String::from("files"), strings(collected)),
        (String::from("not_collected"), strings(&not_collected)),
    ]);
    let mut text = pretty(&doc, JqMode::Literal);
    text.push('\n');
    text
}

pub fn log_line(color: bool, message: &[u8]) -> Vec<u8> {
    let (green, reset): (&[u8], &[u8]) = if color {
        (b"\\033[1;32m", b"\\033[0m")
    } else {
        (b"", b"")
    };
    let mut line = green.to_vec();
    line.extend_from_slice(b"[INFO]");
    line.extend_from_slice(reset);
    line.push(b' ');
    line.extend_from_slice(message);
    crate::echo::echo_e(&line)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn colour_sequences_are_removed_like_the_sed_expression() {
        assert_eq!(strip_ansi(b"\x1b[1;32mok\x1b[0m done"), b"ok done");
        assert_eq!(strip_ansi(b"\x1b[m"), b"");
        assert_eq!(strip_ansi(b"\x1b[2Kkeep"), b"\x1b[2Kkeep");
        assert_eq!(strip_ansi(b"\x1b[31"), b"\x1b[31");
        assert_eq!(strip_ansi(b"\x1b\x1b[0mx"), b"\x1bx");
        assert_eq!(strip_ansi(b"a\xffb"), b"a\xffb");
    }

    #[test]
    fn the_manifest_has_jq_shape() {
        let got = manifest(
            "RigForge 1.0.0",
            "rig\"1",
            &[String::from("version.txt")],
            &[String::from("rigforge-bench.json(absent-or-invalid)")],
        );
        let want = "{\n  \"rigforge\": \"RigForge 1.0.0\",\n  \"source_host\": \"rig\\\"1\",\n  \"files\": [\n    \"version.txt\"\n  ],\n  \"not_collected\": [\n    \"journalctl (system-wide)\",\n    \"shell history\",\n    \"unredacted configs\",\n    \"backups/\",\n    \"rigforge-bench.json(absent-or-invalid)\"\n  ]\n}\n";
        assert_eq!(got, want);
    }

    #[test]
    fn an_empty_collection_is_an_empty_array() {
        assert!(manifest("v", "h", &[], &[]).contains("\"files\": []"));
    }

    #[test]
    fn the_log_line_is_plain_without_colour_and_interprets_escapes_with_it() {
        assert_eq!(
            log_line(false, b"Bundle: /a\\tb"),
            b"[INFO] Bundle: /a\tb\n"
        );
        assert_eq!(
            log_line(true, b"x"),
            b"\x1b[1;32m[INFO]\x1b[0m x\n".to_vec()
        );
    }
}
