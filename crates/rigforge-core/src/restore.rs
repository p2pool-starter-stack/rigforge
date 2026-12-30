use crate::emit::{compact, pretty};
use crate::error::Error;
use crate::json::{Value, parse_prefix};
use crate::limits::CONFIG;
use crate::num::JqMode;
use crate::ops::{alt, raw_text, set_key};

const HOME_KEY: &str = "HOME_DIR";

pub fn over_limit(text: &[u8]) -> bool {
    matches!(
        parse_prefix(text, &CONFIG).1,
        Some(Error::Depth | Error::Nodes | Error::Size)
    )
}

pub fn field_or_empty(text: &[u8], key: &str, mode: JqMode) -> Vec<u8> {
    let (docs, _) = parse_prefix(text, &CONFIG);
    let mut out = String::new();
    for doc in docs {
        if !matches!(doc, Value::Obj(_) | Value::Null) {
            continue;
        }
        let value = doc.get(key).cloned().unwrap_or(Value::Null);
        if matches!(value, Value::Null | Value::Bool(false)) {
            continue;
        }
        out.push_str(&raw_text(&value, mode));
    }
    out.into_bytes()
}

pub fn old_home(text: &[u8], mode: JqMode) -> Vec<u8> {
    let (docs, _) = parse_prefix(text, &CONFIG);
    let mut out = String::new();
    for doc in docs {
        if !matches!(doc, Value::Obj(_)) {
            continue;
        }
        let home = doc.get(HOME_KEY).cloned().unwrap_or(Value::Null);
        match alt(home, Value::Str(String::new())) {
            Value::Str(s) => out.push_str(&s),
            other => out.push_str(&compact(&other, mode)),
        }
    }
    out.into_bytes()
}

pub fn rewrite_home(text: &[u8], home: &str, mode: JqMode) -> Option<String> {
    let (docs, err) = parse_prefix(text, &CONFIG);
    if err.is_some() {
        return None;
    }
    let mut out = String::new();
    for doc in docs {
        let doc = match doc {
            Value::Obj(members) if home.is_empty() => {
                Value::Obj(members.into_iter().filter(|(k, _)| k != HOME_KEY).collect())
            }
            Value::Obj(members) => {
                set_key(Value::Obj(members), HOME_KEY, Value::Str(home.to_string())).ok()?
            }
            other => other,
        };
        out.push_str(&pretty(&doc, mode));
        out.push('\n');
    }
    Some(out)
}

pub fn keep_chars(text: &[u8], extra: &[u8]) -> Vec<u8> {
    text.iter()
        .copied()
        .filter(|b| b.is_ascii_alphanumeric() || extra.contains(b))
        .collect()
}

pub fn unsafe_member_path(names: &[u8]) -> bool {
    names
        .split(|&b| b == b'\n')
        .any(|line| line.first() == Some(&b'/') || line.split(|&b| b == b'/').any(|c| c == b".."))
}

pub fn answer_is_yes(line: &[u8]) -> bool {
    let line: Vec<u8> = line.iter().copied().filter(|&b| b != 0).collect();
    let trimmed = line
        .iter()
        .position(|&b| b != b' ' && b != b'\t')
        .and_then(|at| line.get(at..))
        .unwrap_or_default();
    matches!(trimmed.first(), Some(b'y' | b'Y'))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::num::JqMode;

    #[test]
    fn field_or_empty_skips_null_false_and_non_objects() {
        assert_eq!(
            field_or_empty(br#"{"a":"x"}"#, "a", JqMode::Literal),
            b"x\n"
        );
        assert_eq!(field_or_empty(br#"{"a":null}"#, "a", JqMode::Literal), b"");
        assert_eq!(field_or_empty(br#"{"a":false}"#, "a", JqMode::Literal), b"");
        assert_eq!(field_or_empty(br#"{"a":0}"#, "a", JqMode::Literal), b"0\n");
        assert_eq!(
            field_or_empty(br#"[1] {"a":"y"}"#, "a", JqMode::Literal),
            b"y\n"
        );
        assert_eq!(field_or_empty(b"{", "a", JqMode::Literal), b"");
        assert_eq!(
            field_or_empty(br#"{"a":"p"} {"a":"q"}"#, "a", JqMode::Literal),
            b"p\nq\n"
        );
    }

    #[test]
    fn old_home_is_tostring_of_the_value_or_empty() {
        assert_eq!(
            old_home(br#"{"HOME_DIR":"/d/r"}"#, JqMode::Literal),
            b"/d/r"
        );
        assert_eq!(old_home(br#"{}"#, JqMode::Literal), b"");
        assert_eq!(old_home(br#"{"HOME_DIR":null}"#, JqMode::Literal), b"");
        assert_eq!(old_home(br#"{"HOME_DIR":7}"#, JqMode::Literal), b"7");
        assert_eq!(
            old_home(br#"{"HOME_DIR":[1,"a"]}"#, JqMode::Literal),
            br#"[1,"a"]"#
        );
        assert_eq!(old_home(b"[1]", JqMode::Literal), b"");
        assert_eq!(
            old_home(br#"{"HOME_DIR":"/a"} {"HOME_DIR":"/b"}"#, JqMode::Literal),
            b"/a/b"
        );
    }

    #[test]
    fn rewrite_home_sets_deletes_and_passes_non_objects_through() {
        assert_eq!(
            rewrite_home(br#"{"HOME_DIR":"/old","a":1}"#, "/new", JqMode::Literal).as_deref(),
            Some("{\n  \"HOME_DIR\": \"/new\",\n  \"a\": 1\n}\n")
        );
        assert_eq!(
            rewrite_home(br#"{"a":1}"#, "/new", JqMode::Literal).as_deref(),
            Some("{\n  \"a\": 1,\n  \"HOME_DIR\": \"/new\"\n}\n")
        );
        assert_eq!(
            rewrite_home(br#"{"HOME_DIR":"/old","a":1}"#, "", JqMode::Literal).as_deref(),
            Some("{\n  \"a\": 1\n}\n")
        );
        assert_eq!(
            rewrite_home(b"[1,2]", "/x", JqMode::Literal).as_deref(),
            Some("[\n  1,\n  2\n]\n")
        );
        assert_eq!(
            rewrite_home(b"", "/x", JqMode::Literal).as_deref(),
            Some("")
        );
        assert_eq!(rewrite_home(b"{", "/x", JqMode::Literal), None);
        assert_eq!(rewrite_home(br#"{"a":1} x"#, "/x", JqMode::Literal), None);
    }

    #[test]
    fn only_a_limit_error_counts_as_over_the_limit() {
        assert!(!over_limit(b"{"));
        assert!(!over_limit(br#"{"a":1}"#));
        assert!(over_limit(&vec![b'['; 300]));
        assert!(over_limit(&vec![b' '; 1_048_577]));
    }

    #[test]
    fn keep_chars_is_tr_cd() {
        assert_eq!(keep_chars(b"a b_c/d.e-f\n", b"._/-"), b"ab_c/d.e-f");
        assert_eq!(keep_chars(b"h:o_s q", b"._:-"), b"h:o_sq");
    }

    #[test]
    fn member_paths_with_a_parent_component_or_a_leading_slash_are_unsafe() {
        for bad in ["/etc/x", "../x", "a/../b", "a/..", "..", "./ok\n../x"] {
            assert!(unsafe_member_path(bad.as_bytes()), "{bad}");
        }
        for good in ["./config.json", "a/..b/c", "a/b..", "...", "./", ""] {
            assert!(!unsafe_member_path(good.as_bytes()), "{good}");
        }
    }

    #[test]
    fn only_a_leading_y_after_blanks_confirms() {
        for yes in ["y", "Y", "yes", "  y", "\tYes", "y\0"] {
            assert!(answer_is_yes(yes.as_bytes()), "{yes:?}");
        }
        for no in ["", "n", "N", " n", "ok", "  ", "\ny"] {
            assert!(!answer_is_yes(no.as_bytes()), "{no:?}");
        }
    }
}
