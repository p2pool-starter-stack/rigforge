use std::io::Read;

use crate::emit::pretty;
use crate::error::{Error, Result};
use crate::json::{Value, parse_all};
use crate::limits::CONFIG;
use crate::num::JqMode;
use crate::ops::{alt, jq_len, set_key};

const REDACTED: &str = "<redacted>";
const ELLIPSIS: char = '\u{2026}';
const MASK_LIMIT: f64 = 12.0;

fn redacted() -> Value {
    Value::Str(String::from(REDACTED))
}

fn access(value: &Value, key: &str) -> Result<Value> {
    match value {
        Value::Obj(_) => match value.get(key) {
            Some(found) => Ok(found.clone()),
            None => Ok(Value::Null),
        },
        Value::Null => Ok(Value::Null),
        _ => Err(Error::Type),
    }
}

fn present_and_not_blank(v: &Value) -> bool {
    if matches!(v, Value::Null | Value::Bool(false)) {
        return false;
    }
    !matches!(v, Value::Str(text) if text.is_empty())
}

fn mask(value: &Value) -> Result<String> {
    let count = match jq_len(value, JqMode::Literal)? {
        Value::Num(number) => number.f64(),
        _ => return Err(Error::Type),
    };
    if count > MASK_LIMIT {
        return match value {
            Value::Str(text) => {
                let chars: Vec<char> = text.chars().collect();
                let head: String = chars.iter().take(4).collect();
                let tail_at = chars.len().saturating_sub(4);
                let tail: String = chars.iter().skip(tail_at).collect();
                Ok(format!("{head}{ELLIPSIS}{tail}"))
            }
            _ => Err(Error::Type),
        };
    }
    Ok(String::from(REDACTED))
}

fn map_values_redact(value: &Value) -> Result<Value> {
    match value {
        Value::Obj(members) => Ok(Value::Obj(
            members
                .iter()
                .map(|(key, _)| (key.clone(), redacted()))
                .collect(),
        )),
        Value::Arr(items) => Ok(Value::Arr(items.iter().map(|_| redacted()).collect())),
        _ => Err(Error::Type),
    }
}

fn pool_items(pools: &Value) -> Vec<&Value> {
    match pools {
        Value::Arr(items) => items.iter().collect(),
        Value::Obj(members) => members.iter().map(|(_, value)| value).collect(),
        _ => Vec::new(),
    }
}

fn redact_pool(pool: &Value) -> Result<Value> {
    let mut item = pool.clone();
    let pass = access(&item, "pass")?;
    if present_and_not_blank(&pass) {
        item = set_key(item, "pass", redacted())?;
    }
    let user = access(&item, "user")?;
    if present_and_not_blank(&user) {
        let masked = mask(&user)?;
        item = set_key(item, "user", Value::Str(masked))?;
    }
    Ok(item)
}

fn redact_value(value: Value) -> Result<Value> {
    let mut current = value;

    let token = access(&current, "ACCESS_TOKEN")?;
    if present_and_not_blank(&token) {
        current = set_key(current, "ACCESS_TOKEN", redacted())?;
    }

    let tokens = alt(access(&current, "ACCESS_TOKENS")?, Value::Obj(Vec::new()));
    match &tokens {
        Value::Obj(members) if members.is_empty() => {}
        Value::Obj(_) | Value::Arr(_) => {
            let mapped = map_values_redact(&tokens)?;
            current = set_key(current, "ACCESS_TOKENS", mapped)?;
        }
        _ => return Err(Error::Type),
    }

    let http = access(&current, "http")?;
    match &http {
        Value::Obj(_) => {
            let token = access(&http, "access-token")?;
            if !matches!(token, Value::Null) {
                let replaced = set_key(http.clone(), "access-token", redacted())?;
                current = set_key(current, "http", replaced)?;
            }
        }
        Value::Null => {}
        _ => return Err(Error::Type),
    }

    let pools = access(&current, "pools")?;
    if !matches!(pools, Value::Null | Value::Bool(false)) {
        match &pools {
            Value::Arr(_) | Value::Obj(_) => {
                let mut mapped = Vec::new();
                for pool in pool_items(&pools) {
                    mapped.push(redact_pool(pool)?);
                }
                current = set_key(current, "pools", Value::Arr(mapped))?;
            }
            _ => return Err(Error::Type),
        }
    }

    Ok(current)
}

pub fn redact_bytes(input: &[u8]) -> Result<Vec<u8>> {
    let mut out = String::new();
    let mut last = Ok(());
    for doc in parse_all(input, &CONFIG)? {
        last = redact_value(doc).map(|redacted| {
            out.push_str(&pretty(&redacted, JqMode::Literal));
            out.push('\n');
        });
    }
    last?;
    Ok(out.into_bytes())
}

const CHUNK: usize = 64 * 1024;

fn is_json_space(byte: u8) -> bool {
    matches!(byte, b' ' | b'\t' | b'\n' | b'\r')
}

pub fn redact_reader<R: Read>(mut reader: R) -> Result<Vec<u8>> {
    let mut compact: Vec<u8> = Vec::new();
    let mut chunk = vec![0u8; CHUNK];
    let mut in_string = false;
    let mut escaped = false;
    let mut spaced = false;
    loop {
        let read = reader.read(&mut chunk).map_err(|_| Error::Syntax)?;
        if read == 0 {
            break;
        }
        for &byte in chunk.iter().take(read) {
            if in_string {
                compact.push(byte);
                if escaped {
                    escaped = false;
                } else if byte == b'\\' {
                    escaped = true;
                } else if byte == b'"' {
                    in_string = false;
                }
            } else if is_json_space(byte) {
                if !spaced {
                    compact.push(b' ');
                }
                spaced = true;
            } else {
                spaced = false;
                in_string = byte == b'"';
                compact.push(byte);
            }
            if compact.len() > CONFIG.bytes {
                return Err(Error::Size);
            }
        }
    }
    redact_bytes(&compact)
}
