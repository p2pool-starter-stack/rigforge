mod common;

use common::{TestResult, compare};
use rigforge_core::redact::redact_bytes;

const SECRET_CONFIG: &[u8] = b"{\"ACCESS_TOKEN\":\"supersecrettoken\",\"ACCESS_TOKENS\":{\"bench\":\"btok\"},\"http\":{\"access-token\":\"htok\"},\"pools\":[{\"url\":\"p:3333\",\"user\":\"4AbCdefGHiJklMnOpQrStUvWxYz0123456789ABCD\",\"pass\":\"poolpass\"},{\"user\":\"worker1\"}]}";

#[test]
fn redact_matches_jq() -> TestResult {
    let (accepted, rejected) = compare("redact-config", redact_bytes)?;
    if accepted < 20 || rejected < 6 {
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
        "4AbCdefGHiJklMnOpQrStUvWxYz0123456789ABCD",
    ] {
        if text.contains(secret) {
            return Err(format!("secret {secret} survived redaction: {text}"));
        }
    }
    if !text.contains("4AbC\u{2026}ABCD") {
        return Err(format!("wallet not masked to first-four…last-four: {text}"));
    }
    if !text.contains("<redacted>") {
        return Err(format!("no <redacted> marker in output: {text}"));
    }
    Ok(())
}
