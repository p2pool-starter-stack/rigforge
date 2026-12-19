#!/usr/bin/env python3
import re
import sys

MAX_LINE = 4096
TRUNCATED = "[truncated]"
READ_LIMIT = MAX_LINE * 4
DRAIN_CHUNK = 65536
JOIN_CLASS = re.compile(rb"[A-Za-z0-9+/=._~-]")
TAIL_RUN = re.compile(r"[A-Za-z0-9+/=._~-]+\Z")

B58 = "[1-9A-HJ-NP-Za-km-z]"
KEY_PREFIX = r"(?<![A-Za-z0-9])(?:[A-Za-z0-9]+[_-])*"
VALUE = r"""(\[(?:\s*"[^"]*"\s*,?)*\s*\]|"[^"]*"|[^\s",}]+)"""

FLAG_VALUE = re.compile(
    r"(--rpc-login|--http-access-token|--tls-fingerprint|--access-token|--pass|--password)(?![\w-])"
    r"(?:=\S+|[ \t]+[^-\s]\S*)"
)
SHORT_PASS = re.compile(r"(?<!\S)(-p)[ \t]+[^-\s]\S*")
WALLET_ARG = re.compile(r"(--wallet[ =])[^-\s][^\s]*")
MERGE_MINE = re.compile(r"(--merge-mine[ =]\S+\s+)[^-\s]\S*")
BEARER = re.compile(r"\b(Bearer|Basic)([ \t]+)[A-Za-z0-9._~+/=-]+", re.IGNORECASE)
TOKEN_KV = re.compile(KEY_PREFIX + r"(tokens?)(\"?\s*[:=]\s*)" + VALUE, re.IGNORECASE)
PASS_KV = re.compile(KEY_PREFIX + r"(pass(?:word|wd)?)(\"?\s*[:=]\s*)" + VALUE, re.IGNORECASE)
URL_USERINFO = re.compile(r"(://[^/\s:@\"]+:)[^/\s@\"]+(@)")
ONION = re.compile(r"[a-z2-7]{56}\.onion")
ADDRESS = re.compile(
    r"(?<![0-9A-Za-z])[48]" + B58 + r"{94}(?:" + B58 + r"{11})?(?![0-9A-Za-z])"
)


def _kv(marker):
    def sub(m):
        head = m.group(0)[: m.start(3) - m.start(0)]
        value = m.group(3)
        if value.startswith('["') or value.startswith('"'):
            return head + ('["' + marker + '"]' if value.startswith("[") else '"' + marker + '"')
        return head + marker

    return sub


def redact(text):
    text = FLAG_VALUE.sub(r"\1 [redacted]", text)
    text = SHORT_PASS.sub(r"\1 [redacted]", text)
    text = WALLET_ARG.sub(r"\1[redacted-address]", text)
    text = MERGE_MINE.sub(r"\1[redacted-address]", text)
    text = BEARER.sub(r"\1\2[redacted-token]", text)
    text = TOKEN_KV.sub(_kv("[redacted-token]"), text)
    text = PASS_KV.sub(_kv("[redacted-password]"), text)
    text = URL_USERINFO.sub(r"\1[redacted-password]\2", text)
    text = ONION.sub("[redacted].onion", text)
    for _ in range(2):
        text = ADDRESS.sub("[redacted-address]", text)
    return text


def redact_line(raw):
    if len(raw) <= MAX_LINE or (len(raw) <= READ_LIMIT and raw.endswith(TRUNCATED.encode())):
        return redact(raw.decode("utf-8", "replace"))
    kept = raw[:MAX_LINE].decode("utf-8", "replace")
    if JOIN_CLASS.match(raw[MAX_LINE : MAX_LINE + 1]):
        kept = TAIL_RUN.sub("", kept)
    return redact(kept) + TRUNCATED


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
