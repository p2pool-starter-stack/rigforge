#!/usr/bin/env python3
import re
import sys

MAX_LINE = 4096
TRUNCATED = "[truncated]"
READ_LIMIT = MAX_LINE * 4
MAX_PASSES = 4
DRAIN_CHUNK = 65536
JOIN_CLASS = re.compile(rb"[A-Za-z0-9+/=._~-]")
TAIL_RUN = re.compile(r"[A-Za-z0-9+/=._~-]+\Z")

B58 = "[1-9A-HJ-NP-Za-km-z]"
SECRET_WORD = r"(?:pass(?:word|wd|phrase)?|pwd|secret|tokens?|api[_-]?key)"
QUOTED = r"\"(?:[^\"\\]|\\.)*\"|'(?:[^'\\]|\\.)*'"
VALUE = r"(" + QUOTED + r"|\[(?:[^\[\]]|\[[^\]]*\])*\]|\[[^\n]*|\{[^}]*\}|[\"'][^\n]*|[^\s\",}]+)"
MARKER = "[redacted]"
DONE = {"[redacted-token]", "[redacted-password]", '["[redacted-token]"]', '["[redacted-password]"]'}

FLAG_VALUE = re.compile(
    r"(--rpc-login|--tls-fingerprint)(?![\w-])(?:=\S+|[ \t]+[^-\s]\S*)"
    r"|(?<!\S)(--?[\w-]*?" + SECRET_WORD + r")(?:=|[ \t]+(?!--))(?:" + QUOTED + r"|\S+)",
    re.IGNORECASE,
)
SHORT_PASS = re.compile(r"(?<!\S)(-p)(?:[ \t]+(?!-)|(?=[^\s=-]))(?:" + QUOTED + r"|\S+)")
WALLET_ARG = re.compile(r"(--wallet[ =])[^-\s][^\s]*")
MERGE_MINE = re.compile(r"(--merge-mine[ =]\S+\s+)[^-\s]\S*")
BEARER = re.compile(r"\b(Bearer|Basic)([ \t]+)\S+", re.IGNORECASE)
SECRET_KV = re.compile(
    r"(?<![\w-])([\w-]*?" + SECRET_WORD + r"(?:_\w+)?[\"']?\s*(?:=>|[:=]|%3[Dd])\s*)" + VALUE,
    re.IGNORECASE,
)
URL_USERINFO = re.compile(r"(://[^/\s:@\"]*:)[^/\s\"]*@")
URL_CUT = re.compile(r"(://[^/\s:@\"]*:)[^/\s\"]*\Z")
ONION = re.compile(r"[a-z2-7]{56}\.onion")
ADDRESS = re.compile(r"(?<![0-9A-Za-z])[48]" + B58 + r"{94}(?:" + B58 + r"{11})?(?![0-9A-Za-z])")


def _flag(m):
    return (m.group(1) or m.group(2)) + " " + MARKER


def _kv(m):
    head, value = m.group(1), m.group(2)
    token = re.search(r"token|api", head, re.IGNORECASE) is not None
    marker = "[redacted-token]" if token else "[redacted-password]"
    if value in DONE:
        return m.group(0)
    if value.startswith("["):
        return head + '["' + marker + '"]'
    if value[0] in "\"'":
        return head + value[0] + marker + value[0]
    return head + marker


def _once(text, cut):
    text = FLAG_VALUE.sub(_flag, text)
    text = SHORT_PASS.sub(r"\1 [redacted]", text)
    text = WALLET_ARG.sub(r"\1[redacted-address]", text)
    text = MERGE_MINE.sub(r"\1[redacted-address]", text)
    text = BEARER.sub(r"\1\2[redacted-token]", text)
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
    marked = TRUNCATED.encode()
    if raw.endswith(marked) and len(raw) <= READ_LIMIT:
        return redact(raw[: -len(marked)].decode("utf-8", "replace")) + TRUNCATED
    if len(raw) <= MAX_LINE:
        return redact(raw.decode("utf-8", "replace"))
    kept = raw[:MAX_LINE].decode("utf-8", "replace")
    if JOIN_CLASS.match(raw[MAX_LINE : MAX_LINE + 1]):
        kept = TAIL_RUN.sub("", kept)
    return redact(kept, cut=True) + TRUNCATED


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
