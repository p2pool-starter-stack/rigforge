#!/usr/bin/env python3

import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
SCRIPT = Path(os.environ.get("RIGFORGE_TEST_SCRIPT", ROOT / "rigforge.sh"))
FAKE = """#!/usr/bin/env python3
import json, os, sys
from pathlib import Path
args = sys.argv[1:]
p = Path(args[args.index("--config") + 1])
c = json.loads(p.read_text())
assert c["http"]["enabled"] is False
assert c["randomx"]["wrmsr"] is False
assert c["randomx"]["rdmsr"] is False
assert c["cpu"]["huge-pages"] is False
assert c["pools"][0]["url"].startswith("127.0.0.1:")
assert c["pools"][0]["user"] == "rigforge-profile"
assert set(c["pools"][0]) == {"url", "user"}
assert c["randomx"]["1gb-pages"] is False
assert not c.get("log-file")
assert os.stat(p).st_mode & 0o777 == 0o600
c["cpu"]["rx"] = list(range(8))
p.write_text(json.dumps(c))
"""


AFFINITY_FAKE = FAKE.split("\n", 1)[0] + """
import json, os, sys
from pathlib import Path
p = Path(sys.argv[sys.argv.index("--config") + 1])
c = json.loads(p.read_text())
c["cpu"]["rx"] = sorted(os.sched_getaffinity(0))
p.write_text(json.dumps(c))
"""


def count(profile):
    if isinstance(profile, list):
        return len(profile)
    if isinstance(profile, dict):
        return profile["threads"]
    raise AssertionError("XMRig profile is not an array or object")


class ThreadProfile(unittest.TestCase):
    def generate(self, cap, tuned=None, candidate=False, cthreads=12, shared=False, script=FAKE, service_cpus=None, prop="EffectiveCPUs"):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            build = root / "xmrig/build"
            build.mkdir(parents=True)
            (root / "logrotate").mkdir()
            binary = build / "xmrig"
            binary.write_text(script)
            binary.chmod(0o700)
            if tuned is not None:
                (root / "tune-overrides.json").write_text(json.dumps({"cpu": {"rx": tuned}}))
            props = service_cpus if isinstance(service_cpus, dict) else ({prop: service_cpus} if service_cpus is not None else {})
            stubs = root / "stubs"
            stubs.mkdir()
            stub = stubs / "systemctl"
            stub.write_text('#!/bin/sh\ncase "$*" in\n' + "".join('*%s*) echo "%s" ;;\n' % (k, v) for k, v in props.items()) + "esac\n")
            stub.chmod(0o700)
            env = dict(os.environ, SHARED_HOST="true" if shared else "false", PROFILE_ROOT=d, PROFILE_SCRIPT=str(SCRIPT), PROFILE_CAP=str(cap), PROFILE_CT=str(cthreads))
            env["PATH"] = str(root / "stubs") + os.pathsep + env["PATH"]
            command = """
source "$PROFILE_SCRIPT"
lscpu() { printf 'Model name: Test CPU\\n'; }
hostname() { printf 'test-worker\\n'; }
sudo() { "$@"; }
OS_TYPE=Linux
WORKER_ROOT="$PROFILE_ROOT"
LOGROTATE_DIR="$PROFILE_ROOT/logrotate"
POOLS_JSON='[{"url":"test.invalid:3333","user":"","pass":"x"}]'
ACCESS_TOKEN=""
DONATION=1
THREADS_CAP="$PROFILE_CAP"
cd "$WORKER_ROOT/xmrig/build"
generate_xmrig_config
"""
            if candidate:
                command += """
TUNE_BASE="$PWD/config.json"
TUNE_BIN="$PWD/xmrig"
_tune_config "$PWD/candidate.json" 1 false $PROFILE_CT false 2 false false false
"""
            result = subprocess.run(["bash", "-c", command], env=env, capture_output=True, text=True, timeout=20)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.output = result.stdout + result.stderr
            p = build / ("candidate.json" if candidate else "config.json")
            self.assertEqual(p.stat().st_mode & 0o777, 0o600)
            return json.loads(p.read_text())

    @unittest.skipUnless(shutil.which("taskset") and hasattr(os, "sched_getaffinity"), "needs Linux taskset")
    def test_cap_above_service_cpu_set(self):
        allowed = sorted(os.sched_getaffinity(0))
        if len(allowed) < 2:
            self.skipTest("needs at least two CPUs")
        n = len(allowed) // 2
        cpus = ",".join(map(str, allowed[:n]))
        c = self.generate(n + 2, script=AFFINITY_FAKE, service_cpus=cpus)
        self.assertEqual(count(c["cpu"]["rx"]), n)

    @unittest.skipUnless(shutil.which("taskset") and hasattr(os, "sched_getaffinity"), "needs Linux taskset")
    def test_allowed_cpus_fallback_pins_probe(self):
        allowed = sorted(os.sched_getaffinity(0))
        if len(allowed) < 2:
            self.skipTest("needs at least two CPUs")
        c = self.generate(len(allowed) + 2, script=AFFINITY_FAKE, service_cpus=str(allowed[0]), prop="AllowedCPUs")
        self.assertEqual(count(c["cpu"]["rx"]), 1)

    @unittest.skipUnless(shutil.which("taskset") and hasattr(os, "sched_getaffinity"), "needs Linux taskset")
    def test_space_separated_service_cpu_set_pins_probe(self):
        allowed = sorted(os.sched_getaffinity(0))
        if len(allowed) < 4:
            self.skipTest("needs at least four CPUs")
        n = len(allowed) // 2
        cpus = " ".join(map(str, allowed[:n]))
        c = self.generate(n + 2, script=AFFINITY_FAKE, service_cpus=cpus, prop="CPUAffinity")
        self.assertEqual(count(c["cpu"]["rx"]), n)

    @unittest.skipUnless(shutil.which("taskset") and hasattr(os, "sched_getaffinity"), "needs Linux taskset")
    def test_narrower_cpu_affinity_wins_over_allowed_cpus(self):
        allowed = sorted(os.sched_getaffinity(0))
        if len(allowed) < 4:
            self.skipTest("needs at least four CPUs")
        wide = ",".join(map(str, allowed))
        narrow = " ".join(map(str, allowed[:2]))
        c = self.generate(len(allowed) + 2, script=AFFINITY_FAKE, service_cpus={"EffectiveCPUs": wide, "CPUAffinity": narrow})
        self.assertEqual(count(c["cpu"]["rx"]), 2)

    @unittest.skipUnless(shutil.which("taskset") and hasattr(os, "sched_getaffinity"), "needs Linux taskset")
    def test_range_cpu_lists_are_intersected(self):
        allowed = sorted(os.sched_getaffinity(0))
        if len(allowed) < 4 or allowed != list(range(allowed[0], allowed[0] + len(allowed))):
            self.skipTest("needs four contiguous CPUs")
        lo, hi = allowed[0], allowed[3]
        c = self.generate(len(allowed) + 2, script=AFFINITY_FAKE, service_cpus={"EffectiveCPUs": "%d-%d" % (lo, hi), "CPUAffinity": "%d-%d" % (lo + 1, hi)})
        self.assertEqual(count(c["cpu"]["rx"]), 3)

    @unittest.skipUnless(shutil.which("taskset") and hasattr(os, "sched_getaffinity"), "needs Linux taskset")
    def test_disjoint_cpu_lists_leave_the_probe_unpinned(self):
        allowed = sorted(os.sched_getaffinity(0))
        if len(allowed) < 4:
            self.skipTest("needs at least four CPUs")
        a = ",".join(map(str, allowed[:2]))
        b = ",".join(map(str, allowed[2:4]))
        c = self.generate(len(allowed) + 2, script=AFFINITY_FAKE, service_cpus={"EffectiveCPUs": a, "CPUAffinity": b})
        self.assertEqual(count(c["cpu"]["rx"]), len(allowed))
        self.assertIn("No CPU is in every list", self.output)

    @unittest.skipUnless(shutil.which("taskset") and hasattr(os, "sched_getaffinity"), "needs Linux taskset")
    def test_unusable_cpu_list_is_ignored_with_a_warning(self):
        allowed = sorted(os.sched_getaffinity(0))
        if len(allowed) < 4:
            self.skipTest("needs at least four CPUs")
        c = self.generate(len(allowed) + 2, script=AFFINITY_FAKE, service_cpus={"EffectiveCPUs": "0-x", "CPUAffinity": str(allowed[0])})
        self.assertEqual(count(c["cpu"]["rx"]), 1)
        self.assertIn("not a usable CPU list", self.output)

    @unittest.skipUnless(shutil.which("taskset") and hasattr(os, "sched_getaffinity"), "needs Linux taskset")
    def test_probe_result_is_limited_to_the_service_cpu_count(self):
        allowed = sorted(os.sched_getaffinity(0))
        if len(allowed) < 2:
            self.skipTest("needs at least two CPUs")
        c = self.generate(10, service_cpus=",".join(map(str, allowed[:2])))
        self.assertEqual(count(c["cpu"]["rx"]), 2)

    @unittest.skipUnless(shutil.which("taskset") and hasattr(os, "sched_getaffinity"), "needs Linux taskset")
    def test_rendered_affinities_stay_inside_a_service_set_not_starting_at_zero(self):
        allowed = sorted(os.sched_getaffinity(0))
        if len(allowed) < 4:
            self.skipTest("needs at least four CPUs")
        upper = allowed[len(allowed) // 2:]
        script = FAKE.split("\n", 1)[0] + """
import json, sys
from pathlib import Path
p = Path(sys.argv[sys.argv.index("--config") + 1])
c = json.loads(p.read_text())
c["cpu"]["rx"] = %r
p.write_text(json.dumps(c))
""" % allowed
        for cap in (len(upper), len(allowed) + 2):
            c = self.generate(cap, script=script, service_cpus=",".join(map(str, upper)))
            rx = c["cpu"]["rx"]
            self.assertEqual(count(rx), len(upper))
            self.assertIsInstance(rx, list)
            self.assertTrue(all(a in upper for a in rx), rx)

    @unittest.skipUnless(shutil.which("taskset") and hasattr(os, "sched_getaffinity"), "needs Linux taskset")
    def test_partial_overlap_keeps_the_count_and_unpins_outside_entries(self):
        allowed = sorted(os.sched_getaffinity(0))
        if len(allowed) < 4:
            self.skipTest("needs at least four CPUs")
        upper = allowed[len(allowed) // 2:]
        outside = [a for a in allowed if a not in upper]
        probe = outside[:1] + upper[:1] + [[1, outside[-1]], [1, upper[-1]]]
        script = FAKE.split("\n", 1)[0] + """
import json, sys
from pathlib import Path
p = Path(sys.argv[sys.argv.index("--config") + 1])
c = json.loads(p.read_text())
c["cpu"]["rx"] = %r
p.write_text(json.dumps(c))
""" % probe
        c = self.generate(len(allowed) + 2, script=script, service_cpus=",".join(map(str, upper)))
        rx = c["cpu"]["rx"]
        self.assertEqual(len(rx), min(len(upper), 4))
        self.assertEqual(rx[:2], [upper[0], [1, upper[-1]]])
        for e in rx:
            a = e[1] if isinstance(e, list) else e
            self.assertTrue(a == -1 or a in upper, rx)

    @unittest.skipUnless(shutil.which("taskset") and hasattr(os, "sched_getaffinity"), "needs Linux taskset")
    def test_probe_entries_outside_the_service_set_are_unpinned(self):
        allowed = sorted(os.sched_getaffinity(0))
        if len(allowed) < 2:
            self.skipTest("needs at least two CPUs")
        script = FAKE.split("\n", 1)[0] + """
import json, sys
from pathlib import Path
p = Path(sys.argv[sys.argv.index("--config") + 1])
c = json.loads(p.read_text())
c["cpu"]["rx"] = %r
p.write_text(json.dumps(c))
""" % [max(allowed) + 100, max(allowed) + 101, max(allowed) + 102]
        c = self.generate(len(allowed) + 2, script=script, service_cpus=str(allowed[-1]))
        self.assertEqual(c["cpu"]["rx"], [-1])

    def test_cap_below_auto(self):
        self.assertEqual(count(self.generate(1)["cpu"]["rx"]), 1)

    def test_cap_above_auto(self):
        self.assertEqual(count(self.generate(16)["cpu"]["rx"]), 8)

    def test_tuned_cannot_raise_auto(self):
        self.assertEqual(count(self.generate(16, 12)["cpu"]["rx"]), 8)

    def test_tuned_below_auto(self):
        self.assertEqual(count(self.generate(16, 4)["cpu"]["rx"]), 4)

    def test_cap_clamps_tuned(self):
        self.assertEqual(count(self.generate(2, 4)["cpu"]["rx"]), 2)

    def test_uncapped_tuned_cannot_raise_auto(self):
        self.assertEqual(count(self.generate("", 12)["cpu"]["rx"]), 8)

    def test_array_override_cannot_raise_auto(self):
        self.assertEqual(count(self.generate(16, list(range(12)))["cpu"]["rx"]), 8)

    def test_object_override_cannot_raise_auto(self):
        self.assertEqual(count(self.generate(16, {"threads": 12, "intensity": 1, "affinity": -1})["cpu"]["rx"]), 8)

    def test_leading_zero_cap_is_decimal(self):
        self.assertEqual(count(self.generate("02")["cpu"]["rx"]), 2)

    def test_uncapped_bench_candidate_uses_auto_ceiling(self):
        self.assertEqual(count(self.generate("", candidate=True)["cpu"]["rx"]), 8)

    def test_auto_candidate_ignores_inherited_tuned_count(self):
        self.assertEqual(self.generate("", 4, candidate=True, cthreads=-1)["cpu"]["rx"], {})

    def test_auto_candidate_still_honours_cap(self):
        self.assertEqual(count(self.generate(3, 4, candidate=True, cthreads=-1)["cpu"]["rx"]), 3)

    def test_shared_host_keeps_object_override_below_cap(self):
        self.assertEqual(count(self.generate(6, {"threads": 2, "intensity": 1, "affinity": -1}, shared=True)["cpu"]["rx"]), 2)

    def test_probe_failure_warns_and_still_applies_cap(self):
        c = self.generate(3, script="#!/bin/sh\nexit 1\n")
        self.assertEqual(count(c["cpu"]["rx"]), 3)
        self.assertIn("Could not observe XMRig's auto thread profile", self.output)

    def test_bench_candidate_uses_same_ceiling(self):
        self.assertEqual(count(self.generate(16, candidate=True)["cpu"]["rx"]), 8)


if __name__ == "__main__":
    unittest.main()
