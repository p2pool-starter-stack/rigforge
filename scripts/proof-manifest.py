#!/usr/bin/env python3
import json
import os
import re
import sys

ROOT = os.environ.get("PROOF_MANIFEST_ROOT") or os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
OUT = os.environ.get("PROOF_MANIFEST_FILE") or os.path.join(ROOT, "tests", "proof-manifest.json")
VERSION = 1
FILE_REF = re.compile(r"(?<![\w./-])((?:tests|scripts)/[A-Za-z0-9_./-]+\.(?:sh|py))\b")
MAKE_REF = re.compile(r"(?:^|[\s;&|(])make\s+((?:[a-z][\w-]*\s*)+)")


def read(path):
    with open(os.path.join(ROOT, path), encoding="utf-8") as handle:
        return handle.read().splitlines()


def refs(text):
    return sorted(set(FILE_REF.findall(text)))


def makefile():
    targets = {}
    current = None
    for line in read("Makefile"):
        match = re.match(r"^([a-zA-Z0-9_-]+):[^=]*?(?:## (.*))?$", line)
        if match and not line.startswith("\t"):
            current = match.group(1)
            targets[current] = {"description": match.group(2) or "", "commands": []}
        elif line.startswith("\t") and current:
            targets[current]["commands"].append(line.strip())
        elif line.strip() == "":
            current = None
    return targets


def make_files(targets, name, seen=None):
    seen = seen if seen is not None else set()
    if name in seen or name not in targets:
        return []
    seen.add(name)
    out = []
    for command in targets[name]["commands"]:
        out += refs(command)
        for group in MAKE_REF.findall(command):
            for sub in group.split():
                out += make_files(targets, sub, seen)
    return out


def inventory():
    sections, chained = [], []
    for line in read("docs/dev/suite-inventory.tsv"):
        if line.startswith("#") or not line.strip():
            continue
        kind, unit = line.split("\t")[:2]
        if kind == "section":
            sections.append(unit)
        else:
            chained.append(unit)
    return sorted(set(sections)), sorted(set(chained))


def workflow(path, targets):
    jobs = {}
    job = None
    in_matrix = False
    block_indent = None
    for line in read(path):
        if re.match(r"^\S", line):
            in_matrix = False
        match = re.match(r"^  ([\w-]+):\s*$", line)
        if re.match(r"^jobs:\s*$", line):
            jobs["__seen"] = ["jobs"]
            continue
        if "__seen" not in jobs:
            continue
        if match:
            job = jobs[match.group(1)] = {"name": match.group(1), "platforms": [], "variants": [], "commands": []}
            in_matrix = False
            block_indent = None
            continue
        if job is None:
            continue
        if block_indent is not None:
            if line.strip() and len(line) - len(line.lstrip()) >= block_indent:
                job["commands"].append(line.strip())
                continue
            block_indent = None
        match = re.match(r"^    name:\s*(.*)$", line)
        if match:
            job["name"] = match.group(1).strip().strip("\"'")
        match = re.match(r"^    runs-on:\s*(.*)$", line)
        if match:
            job["platforms"] = [match.group(1).strip()]
        if re.match(r"^      matrix:\s*$", line):
            in_matrix = True
        if in_matrix:
            match = re.match(r"^\s+(?:- )?(?:label|os):\s*(.*)$", line)
            if match:
                value = match.group(1).strip()
                if value.startswith("["):
                    job["variants"] += [v.strip() for v in value.strip("[]").split(",")]
                    job["platforms"] = list(job["variants"])
                else:
                    job["variants"].append(value)
        match = re.match(r"^(\s+)(?:- )?run:\s*(.*)$", line)
        if match:
            if match.group(2) in ("|", ">", "|-"):
                block_indent = len(match.group(1)) + 2
            else:
                job["commands"].append(match.group(2))
    jobs.pop("__seen", None)
    out = {}
    for key in sorted(jobs):
        item = jobs[key]
        files, make_targets = [], []
        for command in item["commands"]:
            files += refs(command)
            for group in MAKE_REF.findall(command):
                for sub in group.split():
                    make_targets.append(sub)
                    files += make_files(targets, sub)
        out[key] = {
            "name": item["name"],
            "platforms": item["platforms"],
            "variants": sorted(set(item["variants"])),
            "make_targets": sorted(set(make_targets)),
            "files": sorted(set(files)),
        }
    return out


def phases(path):
    lines = read(path)
    names, all_phases = [], []
    for index, line in enumerate(lines):
        if re.match(r'^case "\$\{1:-all\}" in', line):
            for body in lines[index + 1 :]:
                if body.startswith("esac"):
                    break
                match = re.match(r"^([a-z0-9|\- ]+)\)", body)
                if match and match.group(1).strip() != "all":
                    names += [n.strip() for n in match.group(1).split("|")]
                match = re.search(r"for run_phase in (.*); do", body)
                if match:
                    all_phases = [p.replace("phase_", "").replace("_", "-") for p in match.group(1).split()]
    return sorted(set(names)), all_phases


def real_phases(path):
    for line in read(path):
        match = re.match(r'^provision \| verify \|(.*)\) ;;$', line)
        if match:
            return sorted(n.strip() for n in ("provision | verify |" + match.group(1)).split("|") if n.strip() != "all")
    return []


def build():
    targets = makefile()
    sections, chained = inventory()
    workflows = {}
    for name in sorted(os.listdir(os.path.join(ROOT, ".github", "workflows"))):
        if name.endswith(".yml"):
            workflows[name] = workflow(".github/workflows/" + name, targets)
    pithead_phases, pithead_all = phases("tests/e2e-pithead.sh")
    return {
        "version": VERSION,
        "generator": "scripts/proof-manifest.py",
        "ci_jobs": workflows,
        "make_targets": {
            name: {"description": targets[name]["description"], "files": sorted(set(make_files(targets, name)))}
            for name in ("test", "test-suite", "test-e2e", "coverage", "lint", "smoke", "e2e-real", "e2e-pithead")
            if name in targets
        },
        "suite_blocks": {"run_sh_sections": sections, "chained_or_sourced_suites": chained},
        "bench_tiers": {
            "tier4-e2e": {
                "runner": "tests/e2e-pithead.sh",
                "phases": pithead_phases,
                "all_phases": pithead_all,
                "platforms": ["real-rig"],
            }
        },
        "release_gates": {
            "e2e-real": {"runner": "tests/e2e-real.sh", "phases": real_phases("tests/e2e-real.sh"), "platforms": ["real-rig"]},
            "smoke": {"runner": "tests/smoke.sh", "phases": ["bench"], "platforms": ["real-rig"]},
        },
        "coverage": {"floor_file": "tests/coverage-floor.txt", "patch_minimum_percent": patch_minimum()},
    }


def patch_minimum():
    for line in read(".github/workflows/ci.yml"):
        match = re.match(r'^\s+PATCH_COVERAGE_MIN:\s*"?(\d+)"?', line)
        if match:
            return int(match.group(1))
    return None


def render():
    return json.dumps(build(), indent=2, sort_keys=True) + "\n"


def main(argv):
    mode = argv[1] if len(argv) > 1 else "--write"
    text = render()
    if mode == "--print":
        sys.stdout.write(text)
        return 0
    if mode == "--check":
        try:
            with open(OUT, encoding="utf-8") as handle:
                current = handle.read()
        except OSError:
            sys.stderr.write("proof-manifest: %s is missing; run scripts/proof-manifest.py\n" % OUT)
            return 1
        if current != text:
            sys.stderr.write("proof-manifest: %s differs from a fresh generation; run scripts/proof-manifest.py and commit it\n" % OUT)
            return 1
        return 0
    if mode == "--write":
        with open(OUT, "w", encoding="utf-8") as handle:
            handle.write(text)
        return 0
    sys.stderr.write("usage: proof-manifest.py [--write|--check|--print]\n")
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
