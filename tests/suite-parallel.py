#!/usr/bin/env python3
import argparse
import os
import re
import shlex
import shutil
import signal
import subprocess
import sys
import tempfile
import time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SANDBOX_LINE = 'SANDBOX="$(mktemp -d)"'
ROOT_LINE = 'ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"'
HEADER = re.compile(r'^echo "== (.*) =="\s*$')
SUMMARY = re.compile(r"^rigforge tests: (?:\x1b\[[0-9;]*m)?(\d+) passed(?:\x1b\[[0-9;]*m)?, (?:\x1b\[[0-9;]*m)?(\d+) failed", re.M)
MAX_WORKERS = 2
GUARDED = (signal.SIGINT, signal.SIGTERM, signal.SIGHUP)
PORT_STRIDE = 10000


class GroupError(Exception):
    pass


def read_groups(path):
    rows = []
    with open(path, encoding="utf-8") as handle:
        for number, raw in enumerate(handle, 1):
            line = raw.rstrip("\n")
            if not line:
                continue
            fields = line.split("\t")
            if len(fields) != 4 or fields[1] not in ("only", "section", "shared") or not fields[0] or not fields[2]:
                raise GroupError("%s:%d: expected worker, only|shared|section, start, end" % (path, number))
            if fields[1] != "section" and not fields[3]:
                raise GroupError("%s:%d: an only or shared row needs an end line" % (path, number))
            rows.append(tuple(fields))
    return rows


def find_unique(lines, text, begin=0, exact=False):
    hits = [i for i in range(begin, len(lines)) if (lines[i] == text if exact else lines[i].startswith(text))]
    if len(hits) != 1:
        raise GroupError("anchor %r matched %d lines, expected exactly 1" % (text, len(hits)))
    return hits[0]


def claim_ranges(lines, rows):
    headers = [i for i, line in enumerate(lines) if HEADER.match(line)]
    ends = {i: (headers[n + 1] if n + 1 < len(headers) else None) for n, i in enumerate(headers)}
    complete = [i for i, line in enumerate(lines) if line == "SUITE_COMPLETE=1"]
    if len(complete) != 1:
        raise GroupError("SUITE_COMPLETE=1 summary anchor matched %d lines, expected exactly 1" % len(complete))
    claims = []
    for worker, kind, start, end in rows:
        if kind == "section":
            matches = [i for i in headers if HEADER.match(lines[i]).group(1) == start]
            if len(matches) != 1:
                raise GroupError("section %r matched %d headers, expected exactly 1" % (start, len(matches)))
            first = matches[0]
            last = (ends[first] if ends[first] is not None else complete[0]) - 1
            owner = worker
        else:
            first = find_unique(lines, start)
            tail = [i for i in range(first, len(lines)) if lines[i].startswith(end)]
            if not tail:
                raise GroupError("end anchor %r not found after %r" % (end, start))
            last = tail[0]
            owner = "*" if kind == "shared" else worker
        claims.append((first, last, owner))
    claims.sort()
    exclusive = [c for c in claims if c[2] != "*"]
    for before, after in zip(exclusive, exclusive[1:]):
        if after[0] <= before[1]:
            raise GroupError("group ranges overlap at line %d" % (after[0] + 1))
    return claims


def worker_names(rows):
    names = ["main"]
    for worker, _, _, _ in rows:
        if worker not in names and worker != "all":
            names.append(worker)
    return names


def retained(lines, claims, name):
    headers = [i for i, line in enumerate(lines) if HEADER.match(line)]
    complete = lines.index("SUITE_COMPLETE=1")
    skip = set()
    if name != "main":
        skip.update(range(headers[0], complete))
        for first, last, owner in claims:
            if owner in (name, "*"):
                skip.difference_update(range(first, last + 1))
    for first, last, owner in claims:
        if owner not in (name, "*"):
            skip.update(range(first, last + 1))
    return [i for i in range(len(lines)) if i not in skip]


def build_worker(lines, claims, name, slot_root):
    root_hits = [i for i, line in enumerate(lines) if line == ROOT_LINE]
    if len(root_hits) != 1:
        raise GroupError("ROOT anchor matched %d lines, expected exactly 1" % len(root_hits))
    sandbox_hits = [i for i, line in enumerate(lines) if line == SANDBOX_LINE]
    if len(sandbox_hits) != 1:
        raise GroupError("SANDBOX anchor matched %d lines, expected exactly 1" % len(sandbox_hits))
    out = []
    for i in retained(lines, claims, name):
        line = lines[i]
        if i == root_hits[0]:
            line = "ROOT=%s" % shlex.quote(slot_root)
        elif i == sandbox_hits[0]:
            line = 'SANDBOX="$(mktemp -d "${TMPDIR:?}/sandbox.XXXXXX")"'
        out.append(line)
    return "\n".join(out) + "\n"


def strip_ansi(text):
    return re.sub(r"\x1b\[[0-9;]*m", "", text)


def stop_all(procs):
    for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(sig, signal.SIG_IGN)
    for p in procs:
        kill_group(p["proc"])
    for p in procs:
        p["proc"].wait()
        p["log"].close()


def unblock_signals():
    signal.pthread_sigmask(signal.SIG_UNBLOCK, GUARDED)


def on_signal(signum, _frame):
    raise SystemExit(128 + signum)


def run_worker_set(scripts, workdir, timeout):
    procs = []
    try:
        return start_and_wait(scripts, workdir, timeout, procs)
    except BaseException:
        stop_all(procs)
        raise


def start_and_wait(scripts, workdir, timeout, procs):
    for slot, (name, script) in enumerate(scripts, 1):
        wdir = os.path.join(workdir, "w%d" % slot)
        tmp = os.path.join(wdir, "tmp")
        os.makedirs(tmp)
        path = os.path.join(wdir, "run.sh")
        with open(path, "w", encoding="utf-8") as handle:
            handle.write(script)
        env = dict(os.environ)
        env["TMPDIR"] = tmp
        env.setdefault("RIGFORGE_TEST_OVERRIDES", "1")
        env["RIGFORGE_SUITE_SLOT"] = str(slot)
        env["RIGFORGE_SUITE_PORT_BASE"] = str(20000 + (slot - 1) * PORT_STRIDE)
        env["RIGFORGE_SUITE_PORT_SPAN"] = str(PORT_STRIDE)
        env.pop("RIGFORGE_CONTROL_LOCK", None)
        env.pop("RIGFORGE_REVISION_KEY", None)
        log = open(os.path.join(wdir, "out"), "wb")
        signal.pthread_sigmask(signal.SIG_BLOCK, GUARDED)
        proc = subprocess.Popen(["bash", path], stdout=log, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL, env=env, start_new_session=True, preexec_fn=unblock_signals)
        procs.append({"name": name, "slot": slot, "proc": proc, "log": log, "wdir": wdir, "tmp": tmp, "start": time.monotonic(), "timed_out": False, "seconds": None})
        signal.pthread_sigmask(signal.SIG_UNBLOCK, GUARDED)
    deadline = time.monotonic() + timeout
    while any(p["seconds"] is None for p in procs):
        for p in procs:
            if p["seconds"] is None and p["proc"].poll() is not None:
                p["seconds"] = time.monotonic() - p["start"]
        if time.monotonic() > deadline:
            for p in procs:
                if p["seconds"] is None:
                    p["timed_out"] = True
                    kill_group(p["proc"])
                    p["proc"].wait()
                    p["seconds"] = time.monotonic() - p["start"]
            break
        time.sleep(0.2)
    for p in procs:
        kill_group(p["proc"])
        p["log"].close()
    return procs


def kill_group(proc):
    try:
        os.killpg(proc.pid, signal.SIGKILL)
    except (ProcessLookupError, PermissionError):
        pass


def judge(procs, timeout):
    problems = []
    passed = failed = 0
    for p in procs:
        label = "worker %d (%s)" % (p["slot"], p["name"])
        with open(os.path.join(p["wdir"], "out"), "rb") as handle:
            text = handle.read().decode("utf-8", "replace")
        p["text"] = text
        rc = p["proc"].returncode
        sums = SUMMARY.findall(text)
        if p["timed_out"]:
            problems.append("%s timed out after %ds without finishing" % (label, timeout))
        elif rc is not None and rc < 0:
            problems.append("%s was killed by signal %d before its summary" % (label, -rc))
        elif not sums:
            problems.append("%s exited %d without a final summary line" % (label, rc))
        elif len(sums) != 1:
            problems.append("%s printed %d summary lines, expected 1" % (label, len(sums)))
        else:
            p["passed"], p["failed"] = int(sums[0][0]), int(sums[0][1])
            if rc != 0 and p["failed"] == 0:
                problems.append("%s exited %d although its summary reports 0 failed" % (label, rc))
            if rc == 0 and p["failed"] != 0:
                problems.append("%s exited 0 although its summary reports %d failed" % (label, p["failed"]))
            passed += p["passed"]
            failed += p["failed"]
        entries = sorted(os.listdir(p["tmp"]))
        leaked = [e for e in entries if e.startswith("sandbox.")]
        p["other"] = len(entries) - len(leaked)
        if leaked:
            problems.append("%s leaked its sandbox: %s" % (label, " ".join(leaked)))
    return problems, passed, failed


def emit(procs):
    for p in procs:
        sys.stdout.write("== suite-parallel: worker %d (%s) ==\n" % (p["slot"], p["name"]))
        body = "".join(line for line in p["text"].splitlines(True) if not SUMMARY.match(strip_ansi(line)) and not SUMMARY.match(line))
        sys.stdout.write(body)
        if body and not body.endswith("\n"):
            sys.stdout.write("\n")
    sys.stdout.flush()


FUNCTION_DEF = re.compile(r'^\s*[A-Za-z_][A-Za-z0-9_]*\(\)\s*\{')
ASSERTION = re.compile(r'(^|[;&|({]\s*)(assert_[a-z]+|ok|bad)\s+"|[|&;]\s*(PASS|FAIL)=\$\(\(|\b(bash|source)\s+"\$ROOT/tests/|^\s*\.\s+"\$ROOT/tests/')


def stray_assertions(lines, claims, name):
    owned = set()
    for first, last, owner in claims:
        if owner == name:
            owned.update(range(first, last + 1))
    found = []
    for i in retained(lines, claims, name):
        line = lines[i]
        if i in owned or FUNCTION_DEF.match(line) or line.lstrip().startswith("#"):
            continue
        if ASSERTION.search(line):
            found.append(line.strip())
    return found


def validate(lines, claims, scripts):
    for name, script in scripts:
        syntax = subprocess.run(["bash", "-n"], input=script, text=True, capture_output=True)
        if syntax.returncode != 0:
            raise GroupError("worker %s script does not parse: %s" % (name, syntax.stderr.strip()))
        if name != "main":
            stray = stray_assertions(lines, claims, name)
            if stray:
                raise GroupError("worker %s would also run assertion lines that main owns: %s" % (name, stray[0][:120]))


def check(lines, scripts):
    seen = {}
    for name, script in scripts:
        for line in script.split("\n"):
            if HEADER.match(line):
                seen.setdefault(line, []).append(name)
    expected = [line for line in lines if HEADER.match(line)]
    for line in expected:
        owners = seen.get(line, [])
        if len(owners) != 1:
            sys.stderr.write("suite-parallel: %s runs in %d workers, expected exactly 1\n" % (line, len(owners)))
            return 1
    sys.stdout.write("suite-parallel: check ok (%d workers, %d sections)\n" % (len(scripts), len(expected)))
    return 0


def main(argv):
    parser = argparse.ArgumentParser(prog="suite-parallel.py")
    parser.add_argument("--workers", type=int, default=MAX_WORKERS)
    parser.add_argument("--run-sh", default=os.path.join(ROOT, "tests", "run.sh"))
    parser.add_argument("--groups", default=os.path.join(ROOT, "tests", "suite-groups.tsv"))
    parser.add_argument("--root", default=ROOT)
    parser.add_argument("--check", action="store_true")
    parser.add_argument("--timeout", type=int, default=int(os.environ.get("RIGFORGE_SUITE_WORKER_TIMEOUT", "1800")))
    args = parser.parse_args(argv)
    if args.workers < 1 or args.workers > MAX_WORKERS:
        sys.stderr.write("suite-parallel: --workers must be 1 or %d\n" % MAX_WORKERS)
        return 2
    if args.workers == 1:
        return subprocess.call(["bash", args.run_sh])
    with open(args.run_sh, encoding="utf-8") as handle:
        lines = handle.read().split("\n")
    if lines and lines[-1] == "":
        lines.pop()
    try:
        rows = read_groups(args.groups)
        names = worker_names(rows)
        claims = claim_ranges(lines, rows)
        scripts = [(name, build_worker(lines, claims, name, args.root)) for name in names]
        validate(lines, claims, scripts)
    except (GroupError, OSError) as err:
        sys.stderr.write("suite-parallel: %s\n" % err)
        return 2
    if args.check:
        return check(lines, scripts)
    if len(scripts) > args.workers:
        sys.stderr.write("suite-parallel: the group file names %d workers, at most %d allowed\n" % (len(scripts), args.workers))
        return 2
    workdir = tempfile.mkdtemp(prefix="rigforge-suite-parallel.")
    signal.signal(signal.SIGTERM, on_signal)
    signal.signal(signal.SIGHUP, on_signal)
    try:
        started = time.monotonic()
        procs = run_worker_set(scripts, workdir, args.timeout)
        problems, passed, failed = judge(procs, args.timeout)
        emit(procs)
        for p in procs:
            detail = "%d passed, %d failed" % (p["passed"], p["failed"]) if "passed" in p else "no summary"
            sys.stdout.write("suite-parallel: worker %d (%s): %s in %.1fs\n" % (p["slot"], p["name"], detail, p["seconds"]))
            if p.get("other"):
                sys.stdout.write("suite-parallel: worker %d (%s) left %d temporary entries of its suites behind\n" % (p["slot"], p["name"], p["other"]))
        sys.stdout.write("suite-parallel: wall %.1fs\n" % (time.monotonic() - started))
        if problems:
            for problem in problems:
                sys.stderr.write("suite-parallel: FAIL: %s\n" % problem)
            sys.stderr.write("rigforge tests: aborted before final summary\n")
            return 1
        sys.stdout.write("rigforge tests: \033[1;32m%d passed\033[0m, " % passed)
        if failed:
            sys.stdout.write("\033[1;31m%d failed\033[0m\n" % failed)
            return 1
        sys.stdout.write("0 failed\n")
        return 0
    finally:
        shutil.rmtree(workdir, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
