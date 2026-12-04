#!/usr/bin/env python3
import re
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


def main(argv):
    if len(argv) < 2 or argv[1] != "--":
        sys.stderr.write("usage: suite-profile.py -- command [args...]\n")
        return 2
    child = subprocess.Popen(argv[2:], stdout=subprocess.PIPE)
    for raw in profile(child.stdout):
        sys.stdout.buffer.write(raw)
        sys.stdout.buffer.flush()
    rc = child.wait()
    sys.stderr.write(report(*profile.result))
    return rc


if __name__ == "__main__":
    sys.exit(main(sys.argv))
