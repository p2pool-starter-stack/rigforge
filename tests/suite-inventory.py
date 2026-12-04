#!/usr/bin/env python3
import os
import re
import shlex
import shutil
import subprocess
import sys
import tempfile

ROOT = os.environ.get("SUITE_INVENTORY_ROOT") or os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
INVENTORY = os.environ.get("SUITE_INVENTORY_FILE") or os.path.join(ROOT, "docs", "dev", "suite-inventory.tsv")
SELFTEST = "tests/test-suite-inventory.sh"
HEADER = re.compile(r"""^\s*(?:echo|printf)\s+(?:-\w+\s+)?["']== (.*) ==(?:\\n)?["'](?:\s*>.*)?$""")
FOR_LOOP = re.compile(r"^\s*for (\w+) in (.*?); do\b")
COMMAND = r"(?:bash|sh|python3?|source|\.)(?:\s+-[\w-]+)*\s+"
ROOT_PREFIX = r"(?:\"?\$\{?ROOT\}?\"?/|\./)"
NAME = r"(?:([A-Za-z0-9_.-]+\.(?:sh|py))|test-(\$\w+)\.sh)"
REFERENCE = re.compile(
    r"(?:(?:^|[;&|(]|\s)" + COMMAND + ROOT_PREFIX + r"?tests/|(?:^\s*|[;&|(]\s*)" + ROOT_PREFIX + r"tests/)" + NAME
)
SOURCE_WORD = r"(?:source|\.)\s+"
PROFILE_PREFIX = "$(if $(RIGFORGE_SUITE_PROFILE),python3 tests/suite-profile.py -- )"
MAKE_COMMAND = re.compile(r"^\t(?:\w+=\S+\s+)*(?:bash|python3)\s+(?:\S+\s+)*?tests/([A-Za-z0-9_.-]+\.(?:sh|py))\s*$")
PASS_SUMMARIES = (
    re.compile(r"(\d+) passed"),
    re.compile(r"passed=(\d+)"),
    re.compile(r"Ran (\d+) tests?"),
)
PASS_LINE = re.compile(r"✓|\bPASS\b|^\s*ok[ :]", re.M)
ANSI = re.compile(r"(?:\x1b|\^\[)\[[0-9;]*m")
LOG_PREFIX = re.compile(r"^.*?\d{4}-\d\d-\d\dT[\d:.]+Z ")
MESSAGE_CALL = re.compile(r"""\b(?:\w+_)?(?:assert\w*|ok)\s+(?:"((?:\\.|[^"\\])*)"|'([^']*)')""")
EXPANSION = re.compile(r"\$\{[^}]*\}|\$\([^)]*\)|\$[A-Za-z_0-9@*#?]+")
LOOP_ALIAS = {"_f": "_sh"}
SCRIPT_ARGUMENT = set()


def read(path):
    with open(os.path.join(ROOT, path), encoding="utf-8") as handle:
        return handle.read().splitlines()


def loop_values(items):
    out = []
    for item in shlex.split(items.replace("$PATH", "").replace("$STUBS", "")):
        out.append(item.split()[0] if item.split() else item)
    return out


def run_sh_units():
    site = "(preamble)"
    units = [("section", site, "run.sh", site)]
    loops = {}
    for line in read("tests/run.sh"):
        if line.lstrip().startswith("#"):
            continue
        header = HEADER.match(line)
        if header:
            site = header.group(1)
            units.append(("section", site, "run.sh", site))
            continue
        loop = FOR_LOOP.match(line)
        if loop:
            loops[loop.group(1)] = loop_values(loop.group(2))
        for match in REFERENCE.finditer(line):
            if match.group(1):
                names = [match.group(1)]
            else:
                var = match.group(2).lstrip("$")
                names = ["test-%s.sh" % value for value in loops.get(LOOP_ALIAS.get(var, var), [])]
                if not names:
                    raise SystemExit("suite-inventory: unresolved loop variable $%s in tests/run.sh" % var)
            for name in names:
                name = "tests/" + name
                if '"$SCRIPT"' in line:
                    SCRIPT_ARGUMENT.add(name)
                if name == "tests/run.sh":
                    continue
                sourced = re.search(SOURCE_WORD + ROOT_PREFIX + r"?" + re.escape(name), line)
                units.append(("sourced" if sourced else "chained", name, "run.sh", site))
    return units


def make_units():
    units = []
    runners = 0
    in_target = False
    for line in read("Makefile"):
        if line.startswith("test-suite:"):
            in_target = True
            continue
        if in_target:
            if not line.startswith("\t"):
                break
            match = MAKE_COMMAND.match(line.replace(PROFILE_PREFIX, ""))
            if match is None:
                raise SystemExit("suite-inventory: unrecognised test-suite recipe line: %s" % line.strip())
            if match.group(1) == "run.sh":
                runners += 1
            else:
                units.append(("make", "tests/" + match.group(1), "Makefile", "test-suite"))
    return units, runners


def scan():
    return run_sh_units() + make_units()[0]


def skeleton(text):
    text = re.sub(r"\\(.)", r"\1", text)
    parts = EXPANSION.split(text)
    if len("".join(parts).strip()) < 4:
        return None
    return re.compile(".*?".join(re.escape(part) for part in parts), re.S)


def file_headers(path):
    return [m.group(1) for m in (HEADER.match(line) for line in read(path)) if m]


def file_messages(path):
    found = []
    for line in read(path):
        if line.lstrip().startswith("#"):
            continue
        for match in MESSAGE_CALL.finditer(line):
            pattern = skeleton(match.group(1) if match.group(1) is not None else match.group(2))
            if pattern is not None:
                found.append(pattern)
    return found


class Matcher:
    def __init__(self, units):
        self.run_headers = [(skeleton(h) or re.compile(re.escape(h)), h) for h in file_headers("tests/run.sh")]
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

    def run_header(self, text):
        for pattern, literal in self.run_headers:
            if pattern.fullmatch(text):
                return literal
        return None

    def sourced_header(self, text):
        for name, info in self.sourced.items():
            if any(p.fullmatch(text) for p in info["headers"]):
                return name
        return None

    def run_message(self, text):
        return any(p.fullmatch(text) for p in self.run_messages)

    def sourced_message(self, name, text):
        return any(p.fullmatch(text) for p in self.sourced[name]["messages"])


def attribute(units, stream_text):
    matcher = Matcher(units)
    totals = {}
    section = "(preamble)"
    active = None
    for raw in stream_text.splitlines():
        line = ANSI.sub("", LOG_PREFIX.sub("", raw)).strip()
        if re.match(r"rigforge tests: \d+ passed", line):
            break
        header = re.fullmatch(r"== (.*) ==", line)
        if header:
            literal = matcher.run_header(header.group(1))
            if literal is not None:
                section, active = literal, None
                continue
            name = matcher.sourced_header(header.group(1))
            if name is not None:
                active = name
            continue
        if not line.startswith("✓ "):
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
    return totals


def count_passes(text):
    for pattern in PASS_SUMMARIES:
        match = pattern.search(text)
        if match:
            return int(match.group(1))
    return len(PASS_LINE.findall(text))


def standalone_command(kind, name):
    if name.endswith(".py"):
        cmd = ["python3", "-B", name]
        if name == "tests/test-control-spool-cap.py":
            cmd.append("util/control-server.py")
        return cmd
    cmd = ["bash", name]
    if kind == "chained" and name in SCRIPT_ARGUMENT:
        cmd.append(os.path.join(ROOT, "rigforge.sh"))
    return cmd


def measure_standalone(units, candidate):
    counts = {}
    scratch = tempfile.mkdtemp(prefix="suite-inventory-")
    try:
        return measure_in(units, candidate, scratch, counts)
    finally:
        shutil.rmtree(scratch, ignore_errors=True)


def measure_in(units, candidate, scratch, counts):
    for kind, name, _, _ in units:
        if kind not in ("make", "chained") or name in counts or name == SELFTEST:
            continue
        env = dict(
            os.environ,
            RIGFORGE_TEST_OVERRIDES="1",
            PYTHONDONTWRITEBYTECODE="1",
            HOME=scratch,
            TMPDIR=scratch,
            SUITE_INVENTORY_FILE=candidate,
        )
        try:
            result = subprocess.run(
                standalone_command(kind, name),
                cwd=ROOT,
                env=env,
                capture_output=True,
                text=True,
                timeout=120,
                stdin=subprocess.DEVNULL,
            )
        except subprocess.TimeoutExpired:
            continue
        if result.returncode == 0:
            counts[name] = count_passes(result.stdout + result.stderr)
        else:
            sys.stderr.write("suite-inventory: %s exited %d standalone; its standalone count stays '-'\n" % (name, result.returncode))
    return counts


def render(units, stream=None, standalone=None):
    lines = []
    for kind, name, caller, site in units:
        if stream is None or kind in ("chained", "make"):
            mid = "-"
        else:
            mid = str(stream.get((kind, name), 0 if kind == "section" else "-"))
        last = "-" if standalone is None or kind in ("section", "sourced") else str(standalone.get(name, "-"))
        lines.append("\t".join((kind, name, caller, site, mid, last)))
    return lines


def stripped(lines):
    return [line.rsplit("\t", 2)[0] for line in lines if line and not line.startswith("#")]


def committed(path=None):
    with open(path or INVENTORY, encoding="utf-8") as handle:
        return handle.read().splitlines()


def check(path=None):
    units = scan()
    problems = []
    runners = make_units()[1]
    if runners != 1:
        problems.append("the test-suite recipe runs tests/run.sh %d times; it must run once" % runners)
    run_files = {u[1] for u in units if u[0] in ("sourced", "chained")}
    make_files = {u[1] for u in units if u[0] == "make"}
    for name in sorted(run_files & make_files):
        problems.append("%s runs from both tests/run.sh and make test-suite" % name)
    names = [u[1] for u in units if u[0] != "section"]
    for name in sorted({n for n in names if names.count(n) > 1}):
        problems.append("%s is called %d times; a suite must run once" % (name, names.count(name)))
    for name in sorted(run_files | make_files):
        if not os.path.exists(os.path.join(ROOT, name)):
            problems.append("%s is called but does not exist" % name)
    lines = committed(path)
    have = stripped(lines)
    want = stripped(render(units))
    for line in want:
        if have.count(line) < want.count(line):
            problems.append("missing from docs/dev/suite-inventory.tsv: %s" % line.replace("\t", " | "))
    for line in have:
        if line not in want:
            problems.append("stale in docs/dev/suite-inventory.tsv: %s" % line.replace("\t", " | "))
    if have != want and not problems:
        problems.append("docs/dev/suite-inventory.tsv is in a different order than the suite calls")
    for line in lines:
        if line and not line.startswith("#") and not all(re.fullmatch(r"-|\d+", f) for f in line.split("\t")[-2:]):
            problems.append("bad pass count in docs/dev/suite-inventory.tsv: %s" % line.replace("\t", " | "))
    return problems


HEAD = [
    "# Generated by tests/suite-inventory.py --generate <suite stdout file>. Columns: kind, unit, caller, call site (the run.sh section header above the call, or the make target), stream passes, standalone passes.",
    "# kind: section = a run.sh '== ... ==' header; sourced = a suite sourced into run.sh; chained = a suite run as a subprocess by run.sh; make = a suite run by 'make test-suite' after run.sh.",
    "# stream passes: tick lines run.sh printed for the unit in one run (sections and sourced suites partition them; a sourced suite keeps the ticks of its own assertions only). standalone passes: a chained or make suite's own count when run alone; '-' = it needs run.sh's fixtures or failed on the generating host. See docs/dev/suite-profile.md.",
]


def generate(stream_path):
    try:
        with open(stream_path, encoding="utf-8", errors="replace") as handle:
            stream_text = handle.read()
    except OSError as error:
        raise SystemExit("suite-inventory: cannot read the suite output: %s" % error)
    if not re.search(r"^rigforge tests: \d+ passed", "\n".join(ANSI.sub("", LOG_PREFIX.sub("", row)) for row in stream_text.splitlines()), re.M):
        raise SystemExit("suite-inventory: %s is not a finished tests/run.sh output" % stream_path)
    units = scan()
    stream = attribute(units, stream_text)
    directory = os.path.dirname(INVENTORY)
    handle, candidate = tempfile.mkstemp(prefix=".suite-inventory-", suffix=".tsv", dir=directory)
    os.close(handle)
    try:
        standalone = measure_standalone(units, candidate)

        def write(extra):
            with open(candidate, "w", encoding="utf-8") as out:
                out.write("\n".join(HEAD + render(units, stream, dict(standalone, **extra))) + "\n")

        write({})
        selftest = subprocess.run(
            ["bash", SELFTEST],
            cwd=ROOT,
            env=dict(os.environ, RIGFORGE_TEST_OVERRIDES="1", SUITE_INVENTORY_FILE=candidate),
            capture_output=True,
            text=True,
            stdin=subprocess.DEVNULL,
        )
        if selftest.returncode != 0:
            raise SystemExit("suite-inventory: the selftest fails on the new inventory:\n%s%s" % (selftest.stdout, selftest.stderr))
        write({SELFTEST: count_passes(selftest.stdout + selftest.stderr)})
        problems = check(candidate)
        if problems:
            raise SystemExit("suite-inventory: the new inventory does not pass --check:\n" + "\n".join(problems))
        os.replace(candidate, INVENTORY)
    finally:
        if os.path.exists(candidate):
            os.unlink(candidate)


def main(argv):
    if len(argv) == 2 and argv[1] == "--check":
        problems = check()
        for problem in problems:
            sys.stderr.write("suite-inventory: %s\n" % problem)
        if problems:
            return 1
        print("suite-inventory: %d units match the run.sh and Makefile calls" % len(scan()))
        return 0
    if len(argv) == 3 and argv[1] == "--generate":
        generate(argv[2])
        return 0
    sys.stderr.write("usage: suite-inventory.py --check | --generate SUITE_STDOUT_FILE\n")
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
