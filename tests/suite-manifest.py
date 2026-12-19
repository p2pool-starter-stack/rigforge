#!/usr/bin/env python3
import re
import subprocess
import sys

HEADER = re.compile(r"^== (.*) ==$")
PASS_LINE = re.compile(r"^\s*\x1b\[1;32m✓\x1b\[0m (.*)$")
FAIL_LINE = re.compile(r"^\s*\x1b\[1;31m✗\x1b\[0m (.*)$")
SKIP_LINE = re.compile(r"^\s*SKIP:\s*(.*)$")
SUMMARY = re.compile(r"rigforge tests: \x1b\[1;32m(\d+) passed\x1b\[0m, (?:0 failed|\x1b\[1;31m(\d+) failed)")
BANNER = re.compile(r"^suite-parallel: worker \d+ \(")
KINDS = ("section", "pass", "fail", "skip", "platform", "covered", "exit", "summary", "count", "end")
MAGIC = "# rigforge-suite-manifest 1"
PLATFORMS = ("macos", "darwin", "linux", "arm64", "aarch64", "x86_64", "epyc", "ryzen", "x3d", "intel", "threadripper", "apple")


class ManifestError(Exception):
    pass


def clean(text):
    return "".join(ch if ch.isprintable() else " " for ch in text).strip()


def scan(lines):
    rows = []
    summary = None
    section = "(preamble)"
    for raw in lines:
        line = raw.rstrip("\n")
        match = HEADER.match(line)
        if match:
            rows.append(("section", clean(match.group(1))))
            section = "(preamble)" if BANNER.match(clean(match.group(1))) else clean(match.group(1))
            continue
        match = PASS_LINE.match(line)
        if match:
            rows.append(("pass", clean(match.group(1))))
            continue
        match = FAIL_LINE.match(line)
        if match:
            rows.append(("fail", clean(match.group(1))))
            continue
        match = SKIP_LINE.match(line)
        if match:
            reason = clean(match.group(1))
            if not reason:
                raise ManifestError("a SKIP line without a reason: %r" % line)
            rows.append(("skip", "%s\t%s" % (reason, section)))
            continue
        match = SUMMARY.search(line)
        if match:
            summary = (int(match.group(1)), int(match.group(2) or 0))
    return rows, summary


def platform_rows(rows):
    counts = {name: 0 for name in PLATFORMS}
    section = ""
    for kind, text in rows:
        if kind == "section":
            section = text.lower()
        elif kind == "pass":
            haystack = section + " " + text.lower()
            for name in PLATFORMS:
                if name in haystack:
                    counts[name] += 1
    return [("platform", "%s\t%d" % (name, counts[name])) for name in PLATFORMS if counts[name]]


def covered_rows(path):
    try:
        with open(path, encoding="utf-8", errors="replace") as handle:
            text = handle.read()
    except OSError as exc:
        raise ManifestError("the coverage report %s cannot be read: %s" % (path, exc))
    files = sorted(set(re.findall(r'<class [^>]*filename="([^"]+)"', text)) | set(re.findall(r'"file":\s*"([^"]+)"', text)))
    if not files:
        raise ManifestError("the coverage report %s names no covered file" % path)
    return [("covered", name) for name in files]


def seal(rows):
    rows = list(rows)
    rows.append(("end", str(len(rows) + 1)))
    return [MAGIC] + ["%s\t%s" % row for row in rows]


def build(lines, rc, covered=None):
    rows, summary = scan(lines)
    passed = sum(1 for kind, _ in rows if kind == "pass")
    failed = sum(1 for kind, _ in rows if kind == "fail")
    rows += platform_rows(rows)
    if covered:
        rows += covered_rows(covered)
    rows.append(("exit", str(rc)))
    if summary is not None:
        rows.append(("summary", "%d\t%d" % summary))
    rows.append(("count", "%d\t%d" % (passed, failed)))
    return seal(rows)


def load(path, label):
    try:
        with open(path, encoding="utf-8") as handle:
            lines = handle.read().split("\n")
    except OSError:
        raise ManifestError("%s: manifest is absent" % label)
    if lines and lines[-1] == "":
        lines.pop()
    if not lines or lines[0] != MAGIC:
        raise ManifestError("%s: manifest is empty or has no header" % label)
    body = lines[1:]
    if not body or not body[-1].startswith("end\t"):
        raise ManifestError("%s: manifest is truncated (no end row)" % label)
    rows = [tuple(line.split("\t", 1)) for line in body]
    if any(len(row) != 2 or row[0] not in KINDS for row in rows):
        raise ManifestError("%s: manifest has a malformed row" % label)
    try:
        declared = int(rows[-1][1])
    except ValueError:
        raise ManifestError("%s: manifest end row is malformed" % label)
    if declared != len(rows):
        raise ManifestError("%s: manifest is truncated (end row says %d rows, found %d)" % (label, declared, len(rows)))
    return rows[:-1]


def settle(rows, label):
    table = dict((kind, text) for kind, text in rows if kind in ("exit", "summary", "count"))
    for need in ("exit", "summary", "count"):
        if need not in table:
            raise ManifestError("%s: the child died before its summary (no %s row, exit %s)" % (label, need, table.get("exit", "unknown")))
    passed = sum(1 for kind, _ in rows if kind == "pass")
    failed = sum(1 for kind, _ in rows if kind == "fail")
    try:
        declared = tuple(int(x) for x in table["count"].split("\t"))
        sum_pass, sum_fail = (int(x) for x in table["summary"].split("\t"))
    except ValueError:
        raise ManifestError("%s: manifest has a malformed count or summary row" % label)
    if declared != (passed, failed):
        raise ManifestError("%s: the count row says %s but the rows hold %d passed, %d failed" % (label, declared, passed, failed))
    if failed:
        names = [text for kind, text in rows if kind == "fail"]
        raise ManifestError("%s: %d failed assertion(s): %s" % (label, failed, "; ".join(names[:5])))
    if table["exit"] != "0":
        raise ManifestError("%s: the child exited %s" % (label, table["exit"]))
    if sum_fail or sum_pass > passed:
        raise ManifestError("%s: the summary says %d passed, %d failed but the rows hold %d passed" % (label, sum_pass, sum_fail, passed))
    return rows


def merge(paths):
    if not paths:
        raise ManifestError("merge: no child manifests were given")
    merged = []
    covered = set()
    passed = 0
    summed = 0
    for path in paths:
        rows = settle(load(path, path), path)
        passed += sum(1 for kind, _ in rows if kind == "pass")
        summed += int(dict(rows)["summary"].split("\t")[0])
        merged += [row for row in rows if row[0] in ("section", "pass", "skip")]
        covered.update(text for kind, text in rows if kind == "covered")
    merged += platform_rows(merged)
    merged += [("covered", name) for name in sorted(covered)]
    merged.append(("exit", "0"))
    merged.append(("summary", "%d\t0" % summed))
    merged.append(("count", "%d\t0" % passed))
    return seal(merged)


def sequence(rows, kinds):
    return [row for row in rows if row[0] in kinds]


def tally(rows):
    counts = {}
    for row in rows:
        counts[row] = counts.get(row, 0) + 1
    return counts


def diff_rows(seq_a, seq_b, where):
    problems = []
    if seq_a == seq_b:
        return problems
    left, right = tally(seq_a), tally(seq_b)
    for row in left:
        if row not in right:
            problems.append("missing in isolated%s: %s %s" % (where, row[0], row[1]))
    for row in right:
        if row not in left:
            problems.append("added in isolated%s: %s %s" % (where, row[0], row[1]))
    for row in left:
        if row in right and left[row] != right[row]:
            problems.append("count changed %d -> %d%s: %s %s" % (left[row], right[row], where, row[0], row[1]))
    if not problems:
        problems.append("reordered%s: the same rows appear in a different order" % where)
    return problems


def blocks(rows):
    table = {}
    order = []
    name = "(preamble)"
    for kind, text in rows:
        if kind == "section" and BANNER.match(text):
            name = "(preamble)"
            continue
        if kind == "section":
            name = text
            if name not in table:
                table[name] = []
                order.append(name)
            continue
        if kind in ("pass", "fail"):
            if name not in table:
                table[name] = []
                order.append(name)
            table[name].append((kind, text))
    return dict((key, table[key]) for key in order if table[key] or key != "(preamble)")


def diff_blocks(blocks_a, blocks_b):
    problems = []
    for name in blocks_a:
        if name not in blocks_b:
            problems.append("missing in isolated: section %s" % name)
        else:
            problems += diff_rows(blocks_a[name], blocks_b[name], " in section %s" % name)
    for name in blocks_b:
        if name not in blocks_a:
            problems.append("added in isolated: section %s" % name)
    return problems


def compare(path_a, path_b, allow_skips=(), grouped=False, require_covered=False):
    rows_a = settle(load(path_a, "serial"), "serial")
    rows_b = settle(load(path_b, "isolated"), "isolated")
    problems = []
    if grouped:
        problems += diff_blocks(blocks(rows_a), blocks(rows_b))
    else:
        problems += diff_rows(sequence(rows_a, ("section", "pass", "fail")), sequence(rows_b, ("section", "pass", "fail")), "")
    sum_a = dict(rows_a)["summary"]
    sum_b = dict(rows_b)["summary"]
    if sum_a != sum_b:
        problems.append("summary differs: %s vs %s" % (sum_a.replace("\t", "/"), sum_b.replace("\t", "/")))
    plat_a = sequence(rows_a, ("platform",))
    plat_b = sequence(rows_b, ("platform",))
    if plat_a != plat_b:
        problems.append("platform variants differ: %s vs %s" % (plat_a, plat_b))
    cov_a = sequence(rows_a, ("covered",))
    cov_b = sequence(rows_b, ("covered",))
    if require_covered and not (cov_a and cov_b):
        problems.append("covered files are required but %s no covered rows" % ("both manifests have" if not (cov_a or cov_b) else "one manifest has"))
    if cov_a != cov_b:
        problems.append("covered files differ: %s" % sorted(text for _, text in set(cov_a) ^ set(cov_b)))
    skips_a = sequence(rows_a, ("skip",))
    skips_b = sequence(rows_b, ("skip",))
    if skips_a != skips_b:
        left, right = tally(skips_a), tally(skips_b)
        for row in sorted(set(left) | set(right)):
            if left.get(row, 0) != right.get(row, 0) and not any(re.search(pattern, row[1].split("\t")[0]) for pattern in allow_skips):
                problems.append("skip differs without an allowed reason: %s in section %s (%d -> %d)" % (row[1].split("\t")[0], row[1].split("\t")[1], left.get(row, 0), right.get(row, 0)))
        if not grouped and not problems and sorted(skips_a) == sorted(skips_b):
            problems.append("skips reordered")
    return problems


def run(out, covered, command):
    try:
        child = subprocess.Popen(command, stdout=subprocess.PIPE)
    except OSError as exc:
        raise ManifestError("cannot start %s: %s" % (command[0], exc))
    captured = []
    for raw in child.stdout:
        sys.stdout.buffer.write(raw)
        sys.stdout.buffer.flush()
        captured.append(raw.decode("utf-8", "replace"))
    rc = child.wait()
    if rc < 0:
        rc = 128 - rc
    with open(out, "w", encoding="utf-8") as handle:
        handle.write("\n".join(build(captured, rc, covered)) + "\n")
    return rc


USAGE = (
    "usage: suite-manifest.py run OUT [--covered REPORT] -- command... | merge CHILD... | "
    "compare SERIAL ISOLATED [--grouped] [--require-covered] [--allow-skip REGEX]...\n"
)


def main(argv):
    try:
        if len(argv) >= 5 and argv[1] == "run":
            rest = argv[3:]
            covered = None
            if rest[0] == "--covered" and len(rest) >= 2:
                covered, rest = rest[1], rest[2:]
            if len(rest) < 2 or rest[0] != "--":
                sys.stderr.write(USAGE)
                return 2
            return run(argv[2], covered, rest[1:])
        if len(argv) >= 3 and argv[1] == "merge":
            sys.stdout.write("\n".join(merge(argv[2:])) + "\n")
            return 0
        if len(argv) >= 4 and argv[1] == "compare":
            allow = []
            grouped = False
            require_covered = False
            rest = argv[4:]
            while rest:
                if rest[0] == "--grouped":
                    grouped, rest = True, rest[1:]
                    continue
                if rest[0] == "--require-covered":
                    require_covered, rest = True, rest[1:]
                    continue
                if rest[0] != "--allow-skip" or len(rest) < 2:
                    sys.stderr.write(USAGE)
                    return 2
                allow.append(rest[1])
                rest = rest[2:]
            problems = compare(argv[2], argv[3], allow, grouped, require_covered)
            for problem in problems:
                sys.stderr.write("suite-manifest: %s\n" % problem)
            if problems:
                return 1
            sys.stdout.write("suite-manifest: serial and isolated manifests are identical\n")
            return 0
    except ManifestError as exc:
        sys.stderr.write("suite-manifest: %s\n" % exc)
        return 1
    sys.stderr.write(USAGE)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
