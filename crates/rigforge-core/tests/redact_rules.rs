mod common;

use common::{TestResult, compare};
use rigforge_core::redact::{redact_bytes, redact_reader};

const SECRET_CONFIG: &[u8] = b"{\"ACCESS_TOKEN\":\"supersecrettoken\",\"ACCESS_TOKENS\":{\"bench\":\"btok\"},\"http\":{\"access-token\":\"htok\"},\"pools\":[{\"url\":\"p:3333\",\"user\":\"4AbCdefGHiJklMnOpQrStUvWxYz0123456789ABCD\",\"pass\":\"poolpass\"},{\"user\":\"worker1\"},{\"user\":\"9ZyXwVuTsRqPoNmLkJiHgFeDcBa9876543210ZYXW\",\"pass\":\"secondpoolpass\"}]}";

#[test]
fn redact_matches_jq() -> TestResult {
    let (accepted, rejected) = compare("redact-config", redact_bytes)?;
    if accepted < 32 || rejected < 7 {
        return Err(format!(
            "redact-config: only {accepted} accepted and {rejected} rejected rows"
        ));
    }
    Ok(())
}

#[test]
fn the_streaming_redactor_matches_jq_on_every_vector() -> TestResult {
    let (accepted, rejected) = compare("redact-config", |bytes| redact_reader(bytes))?;
    if accepted < 32 || rejected < 7 {
        return Err(format!(
            "redact-config: only {accepted} accepted and {rejected} rejected rows"
        ));
    }
    Ok(())
}

#[test]
fn the_streaming_redactor_keeps_strings_and_separators_intact() -> TestResult {
    let cases: [&[u8]; 5] = [
        b"{ \"pools\" : [ { \"user\" : \"a  b\\\" \\\\ c\" ,\n\t\"pass\" : \"x\" } ] }",
        b"1 \n\r\t 2   true\n false",
        b"  {}  {  }  ",
        b"{\"a\":\"\\\\\"} {\"b\":\" \"}",
        b"\n\n",
    ];
    for case in cases {
        let streamed = redact_reader(case).map_err(|e| e.to_string());
        let whole = redact_bytes(case).map_err(|e| e.to_string());
        if streamed != whole {
            return Err(format!(
                "{}: {streamed:?} != {whole:?}",
                String::from_utf8_lossy(case)
            ));
        }
    }
    let mut long = b"{\"note\":\"".to_vec();
    let mut kept = Vec::new();
    for spaces in [65_526, 65_534, 40_000] {
        kept.extend(std::iter::repeat_n(b' ', spaces));
        kept.extend_from_slice(b"\\\"\\t \\\\x");
    }
    if long.len() + 65_526 != 65_535 {
        return Err(String::from("the first escape must end the first chunk"));
    }
    long.extend_from_slice(&kept);
    long.extend_from_slice(b"\"}");
    let out = redact_reader(&long[..]).map_err(|e| e.to_string())?;
    let mut expected = b"{\n  \"note\": \"".to_vec();
    expected.extend_from_slice(&kept);
    expected.extend_from_slice(b"\"\n}\n");
    if out != expected {
        return Err(String::from("a string spanning chunk boundaries changed"));
    }
    let mut secret = b"{\"pools\":[{\"pass\":\"".to_vec();
    secret.extend(std::iter::repeat_n(b' ', 70_000));
    secret.extend_from_slice(b"FAKEPASS_b0a7\"}]}");
    let out = redact_reader(&secret[..]).map_err(|e| e.to_string())?;
    if String::from_utf8_lossy(&out).contains("FAKEPASS") || Ok(out) != redact_bytes(&secret) {
        return Err(String::from(
            "a padded secret spanning chunks was not redacted",
        ));
    }
    let mut padded = b"{}".to_vec();
    padded.extend(std::iter::repeat_n(b' ', 1_048_575));
    let out = redact_reader(&padded[..]).map_err(|e| e.to_string())?;
    if out != b"{}\n" {
        return Err(format!("padded document: {out:?}"));
    }
    Ok(())
}

#[test]
fn redact_hides_every_secret_shape() -> TestResult {
    let out = redact_bytes(SECRET_CONFIG).map_err(|e| e.to_string())?;
    let text = String::from_utf8(out).map_err(|e| e.to_string())?;
    for secret in [
        "supersecrettoken",
        "btok",
        "htok",
        "poolpass",
        "secondpoolpass",
        "9ZyXwVuTsRqPoNmLkJiHgFeDcBa9876543210ZYXW",
        "4AbCdefGHiJklMnOpQrStUvWxYz0123456789ABCD",
    ] {
        if text.contains(secret) {
            return Err(format!("secret {secret} survived redaction: {text}"));
        }
    }
    if !text.contains("4AbC\u{2026}ABCD") {
        return Err(format!("wallet not masked to first-four…last-four: {text}"));
    }
    if !text.contains("9ZyX\u{2026}ZYXW") {
        return Err(format!("second pool wallet not masked: {text}"));
    }
    if !text.contains("<redacted>") {
        return Err(format!("no <redacted> marker in output: {text}"));
    }
    Ok(())
}

#[test]
fn golden_program_is_the_one_in_rigforge_sh() -> TestResult {
    let script = std::path::PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../rigforge.sh");
    let text = std::fs::read_to_string(&script).map_err(|e| e.to_string())?;
    let mut lines = text
        .lines()
        .skip_while(|line| *line != "_redact_config() {");
    lines.next();
    let line = lines.next().ok_or("no _redact_config body")?;
    let program = line
        .trim_start()
        .strip_prefix("jq '")
        .and_then(|rest| rest.strip_suffix('\''))
        .ok_or("unexpected _redact_config shape")?;
    let golden = common::load("redact-config")?;
    if golden.args.first().map(String::as_str) != Some(program) {
        return Err(String::from(
            "golden program differs from _redact_config in rigforge.sh",
        ));
    }
    Ok(())
}

#[test]
fn empty_input_is_accepted_with_no_output() -> TestResult {
    for input in [&b""[..], b" \n\t"] {
        let out = redact_bytes(input).map_err(|e| e.to_string())?;
        if !out.is_empty() {
            return Err(format!("{input:?} produced {out:?}"));
        }
    }
    Ok(())
}

#[test]
fn every_document_of_a_stream_is_redacted() -> TestResult {
    let out =
        redact_bytes(b"{\"ACCESS_TOKEN\":\"first\"} {\"http\":{\"access-token\":\"second\"}}")
            .map_err(|e| e.to_string())?;
    let text = String::from_utf8(out).map_err(|e| e.to_string())?;
    if text.contains("first") || text.contains("second") {
        return Err(format!("a document of the stream leaked: {text}"));
    }
    if text.matches("<redacted>").count() != 2 {
        return Err(format!("expected both documents redacted: {text}"));
    }
    Ok(())
}

#[test]
fn a_failing_middle_document_is_dropped_and_the_last_decides() -> TestResult {
    let kept = redact_bytes(b"5 {\"ACCESS_TOKEN\":\"t\"}").map_err(|e| e.to_string())?;
    if kept != b"{\n  \"ACCESS_TOKEN\": \"<redacted>\"\n}\n" {
        return Err(format!(
            "unexpected output {:?}",
            String::from_utf8_lossy(&kept)
        ));
    }
    if redact_bytes(b"{} 5").is_ok() {
        return Err(String::from("a failing last document must fail the stream"));
    }
    if redact_bytes(b"{} {bad").is_ok() {
        return Err(String::from("a syntax error anywhere must fail the stream"));
    }
    Ok(())
}
