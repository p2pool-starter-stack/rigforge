import os
import re
import signal
import subprocess

TIMEOUT = float(os.environ.get("SUITE_INVENTORY_TIMEOUT") or 120)
CHILD_KEEP = ("RIGFORGE_TEST_OVERRIDES",)
CONTEXT = {}
LOG_PREFIX = re.compile(r"^.*?\d{4}-\d\d-\d\dT[\d:.]+Z ")
MESSAGE_CALL = re.compile(r"""\b(?:\w+_)?(?:assert\w*|ok)\s+(?:"((?:\\.|[^"\\])*)"|'([^']*)')""")
EXPANSION = re.compile(r"\$\{[^}]*\}|\$\([^)]*\)|\$[A-Za-z_0-9@*#?]+")
ANSI = re.compile(r"(?:\x1b|\^\[)\[[0-9;]*m")
PASS_SUMMARIES = (
    re.compile(r"(\d+) passed"),
    re.compile(r"passed[= ](\d+)"),
    re.compile(r"Ran (\d+) tests?"),
)
LEADING_RECORD = re.compile(r"^\s*(?:\u2713|PASS\b|ok\b)", re.M)
TRAILING_RECORD = re.compile(r"\bPASS\s*$", re.M)

def count_passes(text):
    for pattern in PASS_SUMMARIES:
        match = pattern.search(text)
        if match:
            return int(match.group(1))
    text = ANSI.sub("", text)
    leading = len(LEADING_RECORD.findall(text))
    if leading:
        return leading
    trailing = len(TRAILING_RECORD.findall(text))
    return trailing or None


def child_environment(scratch, candidate, kind):
    env = {k: v for k, v in os.environ.items() if not k.startswith(("RIGFORGE_", "SUITE_INVENTORY_")) or k in CHILD_KEEP}
    home = os.path.join(scratch, "home")
    os.makedirs(home, exist_ok=True)
    if kind == "chained":
        env.update(
            RIGFORGE_CONTROL_LOCK=os.path.join(scratch, "control.lock"),
            RIGFORGE_REVISION_KEY=os.path.join(scratch, "revision-key"),
        )
    env.update(
        RIGFORGE_TEST_OVERRIDES="1",
        PYTHONDONTWRITEBYTECODE="1",
        PYTHONPYCACHEPREFIX=os.path.join(scratch, "pycache"),
        HOME=home,
        TMPDIR=scratch,
        SUITE_INVENTORY_FILE=candidate,
    )
    return env


def run_isolated(cmd, env, scratch, cwd):
    out_path = os.path.join(scratch, "suite.out")
    with open(out_path, "w+b") as out:
        child = subprocess.Popen(cmd, cwd=cwd, env=env, stdout=out, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL, start_new_session=True)
        rc = None
        try:
            rc = child.wait(timeout=TIMEOUT)
        except subprocess.TimeoutExpired:
            pass
        finally:
            try:
                os.killpg(child.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            child.wait()
        out.seek(0)
        text = out.read().decode("utf-8", "replace")
    os.unlink(out_path)
    return rc, text


def skeleton(text):
    text = re.sub(r"\\(.)", r"\1", text)
    parts = EXPANSION.split(text)
    if len("".join(parts).strip()) < 4:
        return None
    return re.compile(".*?".join(re.escape(part) for part in parts), re.S)


def file_headers(path):
    return [m.group(1) for m in (CONTEXT["header"].match(line) for line in CONTEXT["read"](path)) if m]


def file_messages(path):
    found = []
    for line in CONTEXT["read"](path):
        if line.lstrip().startswith("#"):
            continue
        for match in MESSAGE_CALL.finditer(line):
            raw = match.group(1) if match.group(1) is not None else match.group(2)
            pattern = skeleton(raw)
            if pattern is not None:
                found.append((pattern, re.sub(r"\\(.)", r"\1", raw)))
    return found


class Matcher:
    def __init__(self, units):
        self.run_headers = [(skeleton(h) or re.compile(re.escape(h)), h) for h in file_headers("tests/run.sh")]
        self.sourced_literals = []
        self.run_messages = file_messages("tests/run.sh")
        self.sourced = {}
        self.site_of = {}
        for kind, name, _, site in units:
            if kind == "sourced":
                self.sourced[name] = {
                    "headers": [skeleton(h) or re.compile(re.escape(h)) for h in file_headers(name)],
                    "messages": file_messages(name),
                }
                self.site_of[name] = site
                self.sourced_literals += [(h, name) for h in file_headers(name)]

    def run_header(self, text):
        for pattern, literal in self.run_headers:
            if pattern.fullmatch(text):
                return literal
        return None

    def masked_header(self, text):
        masked = masked_pattern(text)
        hits = {("section", literal) for _, literal in self.run_headers if masked.fullmatch(literal)}
        hits |= {("sourced", name) for literal, name in self.sourced_literals if masked.fullmatch(literal)}
        if len(hits) != 1:
            raise SystemExit("suite-inventory: the masked header [%s] matches %d units; cannot attribute it" % (text, len(hits)))
        return hits.pop()

    def sourced_header(self, text):
        for name, info in self.sourced.items():
            if any(p.fullmatch(text) for p in info["headers"]):
                return name
        return None

    def run_message(self, text):
        return message_matches(self.run_messages, text)

    def sourced_message(self, name, text):
        return message_matches(self.sourced[name]["messages"], text)


def masked_pattern(text):
    return re.compile(".+?".join(re.escape(part) for part in text.split("***")), re.S)


def message_matches(messages, text):
    if "***" in text:
        masked = masked_pattern(text)
        return any(masked.fullmatch(raw) for _, raw in messages)
    return any(pattern.fullmatch(text) for pattern, _ in messages)


SUMMARY = re.compile(r"rigforge tests: (\d+) passed, (\d+) failed")


def clean_lines(stream_text):
    return [ANSI.sub("", LOG_PREFIX.sub("", raw)).strip() for raw in stream_text.splitlines()]


def attribute(units, stream_text, read, header):
    CONTEXT.update(read=read, header=header)
    matcher = Matcher(units)
    totals = {}
    seen = set()
    section = "(preamble)"
    active = None
    summary = None
    for line in clean_lines(stream_text):
        summary = SUMMARY.match(line)
        if summary:
            break
        header = re.fullmatch(r"== (.*) ==", line)
        if header:
            text = header.group(1)
            literal = matcher.run_header(text)
            kind = "section" if literal is not None else None
            if literal is None:
                name = matcher.sourced_header(text)
                if name is not None:
                    kind, literal = "sourced", name
                elif "***" in text:
                    kind, literal = matcher.masked_header(text)
            if kind == "section":
                section, active = literal, None
                seen.add(literal)
            elif kind == "sourced":
                active = literal
            continue
        if not line.startswith("\u2713 "):
            continue
        message = line[2:].strip()
        if active is not None:
            if matcher.sourced_message(active, message) or not matcher.run_message(message):
                key = ("sourced", active)
            else:
                active = None
                key = ("section", section)
        else:
            key = ("section", section)
            if not matcher.run_message(message):
                for name in matcher.sourced:
                    if matcher.site_of[name] == section and matcher.sourced_message(name, message):
                        active = name
                        key = ("sourced", name)
                        break
        totals[key] = totals.get(key, 0) + 1
    if summary is None or int(summary.group(2)) != 0 or int(summary.group(1)) == 0:
        raise SystemExit("suite-inventory: the output does not end in a passing 'rigforge tests: N passed, 0 failed' summary")
    if sum(totals.values()) < int(summary.group(1)):
        raise SystemExit("suite-inventory: the output carries %d tick lines for %s passes" % (sum(totals.values()), summary.group(1)))
    missing = [u[1] for u in units if u[0] == "section" and u[1] != "(preamble)" and u[1] not in seen]
    if missing:
        raise SystemExit("suite-inventory: the output never reached %d section(s) of tests/run.sh, first [%s]" % (len(missing), missing[0]))
    return totals
