#!/usr/bin/env python3
import os
import re
import shlex
import importlib.util
import shutil
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
_SPEC = importlib.util.spec_from_file_location("suite_counts", os.path.join(HERE, "suite_counts.py"))
tally = importlib.util.module_from_spec(_SPEC)
_SPEC.loader.exec_module(tally)
ROOT = os.environ.get("SUITE_INVENTORY_ROOT") or os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
INVENTORY = os.environ.get("SUITE_INVENTORY_FILE") or os.path.join(ROOT, "docs", "dev", "suite-inventory.tsv")
SELFTEST = "tests/test-suite-inventory.sh"
HEADER = re.compile(r"""^\s*(?:echo|printf)\s+(?:-\w+\s+)?["']== (.*) ==(?:\\n)?["'](?:\s*>.*)?$""")
FOR_LOOP = re.compile(r"^\s*for (\w+) in (.*?); do\b")
COMMAND = r"(?:bash|sh|python3?|source|\.)(?:\s+-[\w-]+)*\s+"
ROOT_PREFIX = r"(?:\"?\$\{?ROOT\}?\"?/|\./)"
CALL_PREFIX = r"(?:\"?\$\{?ROOT\}?\"?/|\"?(?:\./)?)"
NAME = r"(?:([A-Za-z0-9_.-]+\.(?:sh|py))|test-(\$\w+)\.sh)"
REFERENCE = re.compile(
    r"(?:(?:^|[;&|(]|\s)" + COMMAND + CALL_PREFIX + r"tests/|(?:^\s*|[;&|(]\s*)" + ROOT_PREFIX + r"tests/)" + NAME
)
SOURCE_WORD = r"(?:source|\.)\s+"
PROFILE_PREFIX = "$(if $(RIGFORGE_SUITE_PROFILE),python3 tests/suite-profile.py -- )"
MAKE_COMMAND = re.compile(r"^\t(?:(?:PYTHON[A-Z_]*|LC_[A-Z]+|LANG|TZ)=[\w./:-]*\s+)*(?:bash|python3)\s+(?:-[A-Za-z]+\s+)*tests/([A-Za-z0-9_.-]+\.(?:sh|py))\s*$")
CONDITIONAL = re.compile(r"^\s*(?:ifeq|ifneq|ifdef|ifndef|else|endif)\b")
RULE = re.compile(r"^([^\t#:=][^:=#]*?)\s*::?(?!=)(.*)$")
DRY_RUN_CLEARED = ("MAKEFLAGS", "MFLAGS", "GNUMAKEFLAGS", "MAKELEVEL", "MAKEOVERRIDES", "MAKEFILES", "RIGFORGE_SUITE_PROFILE")
LOOP_ALIAS = {"_f": "_sh"}
ARGUMENTS = {}
REDIRECTION = re.compile(r"\s\d*[<>]+&?\S*")


def read(path):
    with open(os.path.join(ROOT, path), encoding="utf-8") as handle:
        return handle.read().splitlines()


def loop_values(items):
    out = []
    for item in shlex.split(items.replace("$PATH", "").replace("$STUBS", "")):
        out.append(item.split()[0] if item.split() else item)
    return out


def call_arguments(rest):
    rest = REDIRECTION.sub(" ", rest[1:] if rest.startswith('"') else rest)
    lexer = shlex.shlex(rest, posix=True, punctuation_chars=True)
    lexer.whitespace_split = True
    out = []
    try:
        for token in lexer:
            if token and set(token) <= set(";&|()<>"):
                break
            token = token.replace("${SCRIPT}", "$SCRIPT").replace("$SCRIPT", os.path.join(ROOT, "rigforge.sh"))
            token = token.replace("${ROOT}", "$ROOT").replace("$ROOT", ROOT)
            if "$" in token or "`" in token:
                return None
            out.append(token)
    except ValueError:
        return None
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
            arguments = call_arguments(line[match.end():])
            if re.search(r"\b\w+=\S*\$\S*\s+$", line[: match.start() + 1]):
                arguments = None
            for name in names:
                name = "tests/" + name
                ARGUMENTS[name] = arguments
                if name == "tests/run.sh":
                    continue
                sourced = re.search(SOURCE_WORD + CALL_PREFIX + re.escape(name), line)
                units.append(("sourced" if sourced else "chained", name, "run.sh", site))
    return units


def make_units():
    units = []
    runners = 0
    commands = []
    profiled = []
    in_target = False
    conditional = None
    for line in read("Makefile"):
        if line.startswith("test-suite:"):
            in_target = True
            continue
        if in_target:
            if not line.strip() or line.lstrip().startswith("#"):
                continue
            if CONDITIONAL.match(line):
                conditional = conditional or line.strip()
                continue
            if not line.startswith("\t"):
                break
            if conditional:
                raise SystemExit("suite-inventory: unrecognised test-suite recipe line: %s" % conditional)
            wrapper = ""
            if line.startswith("\t" + PROFILE_PREFIX):
                line = "\t" + line[len(PROFILE_PREFIX) + 1 :]
                wrapper = "python3 tests/suite-profile.py -- "
            match = MAKE_COMMAND.match(line)
            if match is None:
                raise SystemExit("suite-inventory: unrecognised test-suite recipe line: %s" % line.strip())
            commands.append(line.strip())
            profiled.append(wrapper + line.strip())
            if match.group(1) == "run.sh":
                runners += 1
            else:
                units.append(("make", "tests/" + match.group(1), "Makefile", "test-suite"))
    return units, runners, commands, profiled


def rule_problems():
    rules = []
    for line in read("Makefile"):
        match = RULE.match(line)
        if match and "test-suite" in match.group(1).split():
            rules.append((match.group(1).strip(), match.group(2).split("#", 1)[0].strip(), line.strip()))
    if len(rules) != 1:
        return ["the Makefile has %d rules for test-suite; it must have one" % len(rules)]
    targets, prerequisites, line = rules[0]
    if targets != "test-suite" or prerequisites:
        return ["the test-suite rule [%s] has other targets or prerequisites; a suite must be a recipe line" % line]
    return []


def dry_run(profile):
    env = {k: v for k, v in os.environ.items() if k not in DRY_RUN_CLEARED}
    if profile:
        env["RIGFORGE_SUITE_PROFILE"] = "1"
    try:
        result = subprocess.run(
            ["make", "--no-print-directory", "-n", "-C", ROOT, "test-suite"],
            env=env,
            capture_output=True,
            text=True,
            stdin=subprocess.DEVNULL,
            timeout=60,
        )
    except (OSError, subprocess.TimeoutExpired) as error:
        return None, str(error)
    if result.returncode != 0:
        return None, result.stderr.strip()
    return [line.strip() for line in result.stdout.splitlines() if line.strip() and not line.strip().startswith("#")], None


def scan():
    return run_sh_units() + make_units()[0]


def standalone_command(kind, name):
    interpreter = ["python3", "-B"] if name.endswith(".py") else ["bash"]
    if kind == "make":
        return interpreter + [name]
    arguments = ARGUMENTS.get(name)
    if arguments is None:
        return None
    return interpreter + [name] + arguments


def measure_standalone(units, candidate):
    counts = {}
    scratch = tempfile.mkdtemp(prefix="suite-inventory-")
    try:
        for kind, name, _, _ in units:
            if kind not in ("make", "chained") or name in counts or name == SELFTEST:
                continue
            cmd = standalone_command(kind, name)
            if cmd is None:
                sys.stderr.write("suite-inventory: %s takes run.sh fixtures as arguments; its standalone count stays '-'\n" % name)
                continue
            rc, text = tally.run_isolated(cmd, tally.child_environment(scratch, candidate, kind), scratch, ROOT)
            if rc == 0:
                counts[name] = tally.count_passes(text)
                if counts[name] is None:
                    del counts[name]
                    sys.stderr.write("suite-inventory: %s prints no countable result records; its standalone count stays '-'\n" % name)
            elif rc is None:
                sys.stderr.write("suite-inventory: %s timed out after %ss standalone; its standalone count stays '-'\n" % (name, tally.TIMEOUT))
            else:
                sys.stderr.write("suite-inventory: %s exited %d standalone; its standalone count stays '-'\n" % (name, rc))
    finally:
        shutil.rmtree(scratch, ignore_errors=True)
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
    problems.extend(rule_problems())
    _, runners, commands, profiled = make_units()
    if runners != 1:
        problems.append("the test-suite recipe runs tests/run.sh %d times; it must run once" % runners)
    for profile, expected in ((False, commands), (True, profiled)):
        ran, error = dry_run(profile)
        label = "RIGFORGE_SUITE_PROFILE=1 make -n test-suite" if profile else "make -n test-suite"
        if ran is None:
            problems.append("%s failed: %s" % (label, error))
        elif ran != expected:
            extra = [c for c in ran if c not in expected]
            problems.append(
                "%s runs %d commands, the test-suite recipe lists %d%s"
                % (label, len(ran), len(expected), "; not in the recipe: %s" % extra[0] if extra else "")
            )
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
    units = scan()
    stream = tally.attribute(units, stream_text, read, HEADER)
    directory = os.path.dirname(INVENTORY)
    handle, candidate = tempfile.mkstemp(prefix=".suite-inventory-", suffix=".tsv", dir=directory)
    os.close(handle)
    try:
        standalone = measure_standalone(units, candidate)

        def write(extra):
            with open(candidate, "w", encoding="utf-8") as out:
                out.write("\n".join(HEAD + render(units, stream, dict(standalone, **extra))) + "\n")

        write({})
        scratch = tempfile.mkdtemp(prefix="suite-inventory-")
        try:
            rc, text = tally.run_isolated(["bash", SELFTEST], tally.child_environment(scratch, candidate, "make"), scratch, ROOT)
        finally:
            shutil.rmtree(scratch, ignore_errors=True)
        if rc != 0:
            raise SystemExit("suite-inventory: the selftest fails on the new inventory:\n%s" % text)
        write({SELFTEST: tally.count_passes(text)})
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
