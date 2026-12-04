#!/usr/bin/env python3
import os
import re
import shlex
import subprocess
import sys

ROOT = os.environ.get("SUITE_INVENTORY_ROOT") or os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
INVENTORY = os.path.join(ROOT, "docs", "dev", "suite-inventory.tsv")
HEADER = re.compile(r"""^\s*(?:echo|printf)\s+(?:-\w+\s+)?["']== (.*) ==(?:\\n)?["'](?:\s*>.*)?$""")
FOR_LOOP = re.compile(r"^\s*for (\w+) in (.*?); do\b")
INVOKE = r"(?:(?:^|[;&|(]|\s)(?:bash|sh|python3?|source|\.)(?:\s+-[\w-]+)*\s+|(?:^\s*|[;&|(]\s*))"
ROOT_DIR = r"\"?\$\{?ROOT\}?\"?/tests/"
REFERENCE = re.compile(INVOKE + ROOT_DIR + r"(?:([A-Za-z0-9_.-]+\.(?:sh|py))|test-(\$\w+)\.sh)")
PROFILE_PREFIX = "$(if $(RIGFORGE_SUITE_PROFILE),python3 tests/suite-profile.py -- )"
MAKE_COMMAND = re.compile(r"^\t(?:\w+=\S+\s+)*(?:bash|python3)\s+(?:\S+\s+)*?tests/([A-Za-z0-9_.-]+\.(?:sh|py))\s*$")
PASS_SUMMARIES = (
    re.compile(r"(\d+) passed"),
    re.compile(r"passed=(\d+)"),
    re.compile(r"Ran (\d+) tests?"),
)
PASS_LINE = re.compile(r"✓|PASS|^ok ", re.M)
LOOP_ALIAS = {"_f": "_sh"}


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
            names = []
            if match.group(1):
                names = [match.group(1)]
            else:
                var = match.group(2).lstrip("$")
                names = ["test-%s.sh" % value for value in loops.get(LOOP_ALIAS.get(var, var), [])]
                if not names:
                    raise SystemExit("suite-inventory: unresolved loop variable $%s in tests/run.sh" % var)
            for name in names:
                if not name.startswith("tests/"):
                    name = "tests/" + name
                if name == "tests/run.sh":
                    continue
                kind = "sourced" if re.search(r"(?:source|\.)\s+" + ROOT_DIR + re.escape(name[len("tests/"):]), line) else "chained"
                row = (kind, name, "run.sh", site)
                if row not in units:
                    units.append(row)
    return units


def make_units():
    units = []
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
            if match.group(1) != "run.sh":
                units.append(("make", "tests/" + match.group(1), "Makefile", "test-suite"))
    return units


def scan():
    return run_sh_units() + make_units()


def suite_headers():
    found = {}
    for name in sorted(os.listdir(os.path.join(ROOT, "tests"))):
        if name.endswith(".sh"):
            for line in read("tests/" + name):
                match = HEADER.match(line)
                if match:
                    found.setdefault(match.group(1), "tests/" + name)
    return found


def count_passes(text):
    for pattern in PASS_SUMMARIES:
        match = pattern.search(text)
        if match:
            return int(match.group(1))
    return len(PASS_LINE.findall(text))


def parse_profile(path):
    rows = []
    with open(path, encoding="utf-8", errors="replace") as handle:
        for line in handle:
            parts = line.rstrip("\n").split("\t")
            if line.startswith("suite-profile: ") and len(parts) == 3 and parts[0] != "suite-profile: seconds":
                rows.append((parts[2], int(parts[1])))
    return rows


def attribute(units, profile_rows):
    run_headers = {u[1] for u in units if u[0] == "section"}
    owner_of = suite_headers()
    totals = {}
    current = None
    for header, passes in profile_rows:
        if header in run_headers:
            current = ("section", header)
        elif header in owner_of and ("sourced", owner_of[header]) in {(u[0], u[1]) for u in units}:
            current = ("sourced", owner_of[header])
        if current is not None:
            totals[current] = totals.get(current, 0) + passes
    return totals


def measure_standalone(units):
    counts = {}
    for kind, name, _, _ in units:
        if kind == "section" or name in counts:
            continue
        if name.endswith(".py"):
            cmd = ["python3", name]
            if name == "tests/test-control-spool-cap.py":
                cmd.append("util/control-server.py")
        else:
            cmd = ["bash", name]
            if kind != "make":
                cmd.append(os.path.join(ROOT, "rigforge.sh"))
        env = dict(os.environ, RIGFORGE_TEST_OVERRIDES="1", PYTHONDONTWRITEBYTECODE="1")
        try:
            result = subprocess.run(cmd, cwd=ROOT, env=env, capture_output=True, text=True, timeout=120, stdin=subprocess.DEVNULL)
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
            mid = str(stream.get((kind, name), "-"))
        last = "-" if standalone is None or kind == "section" else str(standalone.get(name, "-"))
        lines.append("\t".join((kind, name, caller, site, mid, last)))
    return lines


def stripped(lines):
    return [line.rsplit("\t", 2)[0] for line in lines if line and not line.startswith("#")]


def committed():
    with open(INVENTORY, encoding="utf-8") as handle:
        return handle.read().splitlines()


def check():
    units = scan()
    problems = []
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
    have = stripped(committed())
    want = stripped(render(units))
    for line in want:
        if line not in have:
            problems.append("missing from docs/dev/suite-inventory.tsv: %s" % line.replace("\t", " | "))
    for line in have:
        if line not in want:
            problems.append("stale in docs/dev/suite-inventory.tsv: %s" % line.replace("\t", " | "))
    if have != want and not problems:
        problems.append("docs/dev/suite-inventory.tsv is in a different order than the suite calls")
    for line in committed():
        if line and not line.startswith("#") and not all(re.fullmatch(r"-|\d+", f) for f in line.split("\t")[-2:]):
            problems.append("bad pass count in docs/dev/suite-inventory.tsv: %s" % line.replace("\t", " | "))
    return problems


def generate(profile_path):
    units = scan()
    stream = attribute(units, parse_profile(profile_path))
    standalone = measure_standalone(units)
    head = [
        "# Generated by tests/suite-inventory.py --generate <suite-profile stderr file>. Columns: kind, unit, caller, call site (the run.sh section header above the call, or the make target), stream passes, standalone passes.",
        "# kind: section = a run.sh '== ... ==' header; sourced = a suite sourced into run.sh; chained = a suite run as a subprocess by run.sh; make = a suite run by 'make test-suite' after run.sh.",
        "# stream passes: tick lines run.sh prints under the unit (sections and sourced suites partition them); '-' = folded into the enclosing section. standalone passes: the suite's own count when run alone; '-' = it needs run.sh's fixtures or failed on the generating host. See docs/dev/suite-profile.md.",
    ]
    return head + render(units, stream, standalone)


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
        with open(INVENTORY, "w", encoding="utf-8") as handle:
            handle.write("\n".join(generate(argv[2])) + "\n")
        return 0
    sys.stderr.write("usage: suite-inventory.py --check | --generate PROFILE_STDERR\n")
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
