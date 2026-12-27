#!/usr/bin/env python3
import re
import statistics
import subprocess
import sys
import time

HEADER = re.compile(r"^== (.*) ==$")
PASS_LINE = re.compile(r"\x1b\[1;32m✓\x1b\[0m ")
SUMMARY = re.compile(r"rigforge tests: \x1b\[1;32m(\d+) passed")


def profile(stream, clock=time.monotonic):
    sections = []
    start = clock()
    current = ["(preamble)", start, 0]
    total_pass = None
    for raw in stream:
        now = clock()
        line = raw.decode("utf-8", "replace").rstrip("\n")
        match = HEADER.match(line)
        if match:
            sections.append((current[0], now - current[1], current[2]))
            current = [match.group(1), now, 0]
        elif PASS_LINE.search(line):
            current[2] += 1
        summary = SUMMARY.search(line)
        if summary:
            total_pass = int(summary.group(1))
        yield raw
    end = clock()
    sections.append((current[0], end - current[1], current[2]))
    profile.result = (sections, end - start, total_pass)


def report(sections, total, total_pass):
    lines = ["suite-profile: seconds\tpasses\tsection"]
    for name, seconds, passes in sections:
        lines.append("suite-profile: %.3f\t%d\t%s" % (seconds, passes, name))
    lines.append("suite-profile: total %.3f s, %d sections, %s passed" % (total, len(sections), total_pass))
    return "\n".join(lines) + "\n"


ROW = re.compile(r"suite-profile: ([0-9.]+)\t(\d+)\t(.*?)\s*$")
TOTAL = re.compile(r"suite-profile: total ([0-9.]+) s, (\d+) sections, (\S+) passed")


def percentile(values, fraction):
    ordered = sorted(values)
    rank = -(-len(ordered) * fraction // 1)
    return ordered[min(len(ordered) - 1, max(0, int(rank) - 1))]


def printable(text):
    return "".join(ch if ch.isprintable() else "\\x%02x" % ord(ch) for ch in text)


def aggregate(paths):
    runs = []
    totals = []
    for path in paths:
        rows = {}
        order = []
        total = None
        with open(path, encoding="utf-8", errors="replace") as handle:
            for line in handle:
                match = ROW.search(line)
                if match:
                    name = match.group(3)
                    if name not in rows:
                        order.append(name)
                    rows[name] = float(match.group(1))
                    continue
                match = TOTAL.search(line)
                if match:
                    total = float(match.group(1))
        if total is None or not rows:
            raise SystemExit("suite-profile: %s has no profile report" % path)
        runs.append((rows, order))
        totals.append(total)
    names = runs[0][1]
    for rows, order in runs[1:]:
        if order != names:
            raise SystemExit("suite-profile: the runs do not have the same sections")
    out = [(name, statistics.median([rows[name] for rows, _ in runs]), percentile([rows[name] for rows, _ in runs], 0.9)) for name in names]
    return totals, sorted(out, key=lambda row: -row[1])


def main(argv):
    if len(argv) >= 3 and argv[1] == "--aggregate":
        totals, rows = aggregate(argv[2:])
        print("# Per-section median and p90 seconds over %d runs of tests/run.sh (see suite-profile.md). Columns: median, p90, section." % len(totals))
        print("# whole-suite run.sh seconds per run: %s; median %.1f, p90 %.1f" % (", ".join("%.1f" % t for t in totals), statistics.median(totals), percentile(totals, 0.9)))
        for name, mid, high in rows:
            print("%.1f\t%.1f\t%s" % (mid, high, printable(name)))
        return 0
    if len(argv) < 3 or argv[1] != "--":
        sys.stderr.write("usage: suite-profile.py -- command [args...] | --aggregate report...\n")
        return 2
    child = subprocess.Popen(argv[2:], stdout=subprocess.PIPE)
    for raw in profile(child.stdout):
        sys.stdout.buffer.write(raw)
        sys.stdout.buffer.flush()
    rc = child.wait()
    if rc < 0:
        rc = 128 - rc
    sys.stderr.write(report(*profile.result))
    return rc


if __name__ == "__main__":
    sys.exit(main(sys.argv))
