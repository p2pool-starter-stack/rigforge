#!/usr/bin/env python3
import re
import sys

MAX_LINE = 4096
TRUNCATED = "[truncated]"
READ_LIMIT = MAX_LINE + len(TRUNCATED)
MAX_PASSES = 4
DRAIN_CHUNK = 65536
JOIN_CLASS = re.compile(rb"[A-Za-z0-9+/=._~-]")
JOIN_CHARS = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/=._~-"
SCHEME = re.compile(r"\b(?:Bearer|Basic|Token|Digest|ApiKey)(?:%20|[ \t]+)\Z", re.IGNORECASE)
PARTIAL = re.compile(r"\[(?:r(?:e(?:d(?:a(?:c(?:t(?:e(?:d[\w-]*)?)?)?)?)?)?)?)?\Z")

B58 = "[1-9A-HJ-NP-Za-km-z]"
SECRET_WORD = r"(?:pass(?:word|wd|phrase)?|pwd|secret|tokens?|api[_-]?key|(?:rpc|daemon)[_-]login)"
KEY = r"[\w-]{0,64}?" + SECRET_WORD
QUOTED = r"\"(?:[^\"\\]|\\.)*\"|'(?:[^'\\]|\\.)*'"
ESCAPED = r'(?P<q>\\+)"(?:(?P=q)\\\\"|(?!(?P=q)").)*(?P=q)"'
END = r"(?=[\s,;}\])]|\Z)"
STR = r'"(?:[^"\\]|\\.)*"|\'(?:[^\'\\]|\\.)*\''


def _brackets(depth):
    inner = r"[^\[\]{}\"']|" + STR
    pattern = ""
    for _ in range(depth):
        body = inner + ("|" + pattern if pattern else "")
        pattern = r"\[(?:" + body + r")*\]|\{(?:" + body + r")*\}"
    return pattern


BRACKETED = "(?:" + _brackets(3) + ")"
VALUE = (
    r"("
    + ESCAPED
    + END
    + r"|\\+\"[^\n]*|(?:"
    + QUOTED
    + r")"
    + END
    + r"|[\"'][^\n]*|"
    + BRACKETED
    + END
    + r"|[\[{][^\n]*|\S+)"
)
FLAGVAL = r"(?:\[redacted\]|(?:" + QUOTED + r")" + END + r"|" + ESCAPED + END + r"|\\*[\"'][^\n]*|\S+)"
MARKER = "[redacted]"
DONE = {"[redacted-token]", "[redacted-password]", '["[redacted-token]"]', '["[redacted-password]"]'}

FLAG_VALUE = re.compile(
    r"(--tls-fingerprint)(?![\w-])(?:=\S+|[ \t]+[^-\s]\S*)"
    r"|(?<![\w-])(--?" + KEY + r")(?:=|[ \t]+)" + FLAGVAL,
    re.IGNORECASE,
)
QUOTED_FLAG = re.compile(r"([\"'])(--?" + KEY + r")=(?:(?!\1).)*", re.IGNORECASE)
LIST_FLAG = re.compile(
    r"(?<!\\)(\\*[\"'])(-p|--?" + KEY + r")\1(,[ \t]*|[ \t]+)(\\*[\"'])(?:(?:(?!\4).)*\4" + END + r"|[^\n]*)",
    re.IGNORECASE,
)
SHORT_PASS = re.compile(r"(?<![\w-])(-p)(?:=|[ \t]+(?!-)|(?=[^\s=\"'\\-]))" + FLAGVAL)
WALLET_ARG = re.compile(r"(--wallet[ =])[^-\s][^\s]*")
MERGE_MINE = re.compile(r"(--merge-mine[ =]\S+\s+)[^-\s]\S*")
BEARER = re.compile(r"\b(Bearer|Basic)(%20|[ \t]+)[^\s\"']+", re.IGNORECASE)
AUTH = re.compile(
    r"\b(authorization(?:\\?[\"'])?\s*[:=]\s*[\"']?(?:(?:Bearer|Basic|Token|Digest|ApiKey)(?:%20|[ \t]+))?)[^\s\"',]+",
    re.IGNORECASE,
)
COOKIE = re.compile(r"\b((?:set-)?cookie(?:\\?[\"'])?\s*[:=]\s*)[^\n]*", re.IGNORECASE)
SECRET_KV = re.compile(
    r"(?<![\w-])((-*)([\w-]{0,64}?)(" + SECRET_WORD + r")((?:s|_\w*|(?-i:[A-Z]\w*))?)(?:\[[^\]\n]{0,32}\])?(?:\\*[\"'])?\]?\s*(?:=>|[:=]|%3[Dd])\s*)" + VALUE,
    re.IGNORECASE,
)
URL_USERINFO = re.compile(r"(://[^/\s:@\"]*:)[^/\s\"]*@")
URL_CUT = re.compile(r"(://[^/\s:@\"]*:)[^/\s\"]*\Z")
ONION = re.compile(r"[a-z2-7]{56}\.onion", re.IGNORECASE)
ADDRESS = re.compile(r"(?<![0-9A-Za-z])[48]" + B58 + r"{94}(?:" + B58 + r"{11})?(?![0-9A-Za-z])")


def _flag(m):
    return (m.group(1) or m.group(2)) + " " + MARKER


NOT_KEYS = {"bypass", "compass", "overpass", "underpass", "surpass", "trespass", "encompass", "impass"}


def _real_key(prefix, word, rest, value, head):
    if (prefix + word).lower() in NOT_KEYS:
        return False
    if prefix or re.match(r"\w*(?:\[[^\]]*\])?\\*[\"']", rest):
        return True
    if word.isupper() and word.lower() in ("pass", "token", "tokens"):
        return "=" in head or value[0] in "\"'[{"
    return True


def _kv(m):
    head, prefix, word, value = m.group(1), m.group(3), m.group(4), m.group(6)
    rest = head[len(m.group(2)) + len(prefix) + len(word) :]
    if not _real_key(prefix, word, rest, value, head):
        return head + SECRET_KV.sub(_kv, value)
    marker = "[redacted-token]" if re.search(r"token|api", word, re.IGNORECASE) else "[redacted-password]"
    if value in DONE:
        return m.group(0)
    if value.startswith("["):
        return head + '["' + marker + '"]'
    escaped = re.match(r'\\+"', value)
    if escaped:
        return head + escaped.group(0) + marker + escaped.group(0)
    if value[0] in "\"'":
        return head + value[0] + marker + value[0]
    return head + marker


def _once(text, cut):
    text = QUOTED_FLAG.sub(r"\1\2 [redacted]", text)
    text = FLAG_VALUE.sub(_flag, text)
    text = LIST_FLAG.sub(r"\1\2\1\3\4[redacted]\4", text)
    text = SHORT_PASS.sub(r"\1 [redacted]", text)
    text = WALLET_ARG.sub(r"\1[redacted-address]", text)
    text = MERGE_MINE.sub(r"\1[redacted-address]", text)
    text = BEARER.sub(r"\1\2[redacted-token]", text)
    text = AUTH.sub(r"\1[redacted-token]", text)
    text = COOKIE.sub(r"\1[redacted-password]", text)
    text = SECRET_KV.sub(_kv, text)
    text = URL_USERINFO.sub(r"\1[redacted-password]@", text)
    if cut:
        text = URL_CUT.sub(r"\1[redacted-password]", text)
    text = ONION.sub("[redacted].onion", text)
    for _ in range(2):
        text = ADDRESS.sub("[redacted-address]", text)
    return text


def redact(text, cut=False):
    for _ in range(MAX_PASSES):
        done = _once(text, cut)
        if done == text:
            break
        text = done
    return text


def redact_line(raw):
    marker = TRUNCATED.encode()
    cut = False
    if raw.endswith(marker) and len(raw) <= READ_LIMIT:
        raw = raw[: -len(marker)]
        truncated = True
    else:
        truncated = False
    kept = raw[:MAX_LINE].decode("utf-8", "replace")
    if len(raw) > MAX_LINE:
        truncated = True
        cut = not raw[MAX_LINE : MAX_LINE + 1].isspace()
        if JOIN_CLASS.match(raw[MAX_LINE : MAX_LINE + 1]):
            kept = kept.rstrip(JOIN_CHARS)
    out = redact(kept, cut).encode("utf-8")
    if len(out) > MAX_LINE:
        truncated = True
        out = SCHEME.sub("", PARTIAL.sub("", out[:MAX_LINE].decode("utf-8", "ignore"))).encode("utf-8")
    return out.decode("utf-8") + (TRUNCATED if truncated else "")


def read_lines(stream):
    while True:
        chunk = stream.readline(READ_LIMIT + 2)
        if not chunk:
            return
        if chunk.endswith(b"\n"):
            yield chunk[:-1]
            continue
        if len(chunk) <= READ_LIMIT + 1:
            yield chunk
            return
        yield chunk[: READ_LIMIT + 1]
        while True:
            rest = stream.readline(DRAIN_CHUNK)
            if not rest or rest.endswith(b"\n"):
                break


def main():
    out = sys.stdout.buffer
    for raw in read_lines(sys.stdin.buffer):
        out.write(redact_line(raw).encode("utf-8") + b"\n")
        out.flush()
    return 0


if __name__ == "__main__":
    sys.exit(main())
