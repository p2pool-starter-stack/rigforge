mod common;

use common::{TestResult, compare};
use rigforge_core::redact::redact_bytes;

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
