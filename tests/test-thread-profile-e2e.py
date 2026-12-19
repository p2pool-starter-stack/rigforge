#!/usr/bin/env python3

import os
from pathlib import Path
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]


class ThreadProfileE2E(unittest.TestCase):
    def test_failed_hardware_snapshot_preserves_original(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            original = b'{"cpu":{"rx":12}}\n'
            overrides = root / "tune-overrides.json"
            overrides.write_bytes(original)
            stub = root / "rigforge.sh"
            stub.write_text('parse_config() { WORKER_ROOT="$PROFILE_ROOT"; }\n')
            env = dict(os.environ, PROFILE_ROOT=d, PROFILE_STUB=str(stub), PROFILE_HELPER=str(ROOT / "tests/e2e-thread-profile.sh"))
            command = """
set -e
source "$PROFILE_HELPER"
RIGFORGE="$PROFILE_STUB"
CFG="$PROFILE_ROOT/config.json"
phase() { :; }
die() { exit 2; }
cp() { return 1; }
trap 'thread_profile_restore' EXIT
phase_thread_profile
"""
            result = subprocess.run(["bash", "-c", command], env=env, capture_output=True, timeout=5)
            self.assertNotEqual(result.returncode, 0)
            self.assertTrue(overrides.exists())
            self.assertEqual(overrides.read_bytes(), original)

    def test_failed_tuning_restore_does_not_apply_test_override(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            saved = root / "saved.json"
            saved.write_text('{"threads":16}\n')
            config = root / "config.json"
            config.write_text('{"threads":1}\n')
            stub = root / "rigforge"
            marker = root / "apply"
            stub.write_text('#!/usr/bin/env bash\ntouch "$PROFILE_MARKER"\n')
            stub.chmod(0o700)
            harness = (ROOT / "tests/e2e-pithead.sh").read_text()
            cleanup = harness[harness.index("_cleanup() {"):harness.index("\nsnapshot_config()")]
            env = dict(os.environ, PROFILE_ROOT=d, PROFILE_MARKER=str(marker))
            command = cleanup + """
SAVED_CFG="$PROFILE_ROOT/saved.json"
CFG="$PROFILE_ROOT/config.json"
RIGFORGE="$PROFILE_ROOT/rigforge"
HAMMER_PIDS=""
THREAD_PROFILE_SAVED="$PROFILE_ROOT/tuning-snapshot"
refresh_profile_finish() { :; }
thread_profile_restore() { return 1; }
_restore_xmrig() { :; }
_cleanup
"""
            result = subprocess.run(["bash", "-c", command], env=env, capture_output=True, timeout=5)
            self.assertNotEqual(result.returncode, 0)
            self.assertFalse(marker.exists())
            self.assertTrue(saved.exists())
            self.assertEqual(config.read_bytes(), saved.read_bytes())

    def test_restriction_dropin_is_removed_on_restore(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            unit_dir = root / "system" / "xmrig.service.d"
            unit_dir.mkdir(parents=True)
            dropin = unit_dir / "e2e-thread-profile.conf"
            dropin.write_text("[Service]\nAllowedCPUs=0-1\n")
            (root / "rigforge-stub").write_text("#!/bin/sh\nexit 0\n")
            (root / "rigforge-stub").chmod(0o700)
            env = dict(os.environ, PROFILE_ROOT=d, PROFILE_HELPER=str(ROOT / "tests/e2e-thread-profile.sh"))
            command = """
source "$PROFILE_HELPER"
systemctl() { return 0; }
RIGFORGE="$PROFILE_ROOT/rigforge-stub"
THREAD_PROFILE_DROPIN="$PROFILE_ROOT/system/xmrig.service.d/e2e-thread-profile.conf"
thread_profile_restore
"""
            result = subprocess.run(["bash", "-c", command], env=env, capture_output=True, timeout=5)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertFalse(dropin.exists())
            self.assertFalse(unit_dir.exists())

    def test_restricted_rows_run_without_tuned_override(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            saved = root / "saved"
            saved.mkdir()
            (saved / "base.json").write_text("{}\n")
            overrides = root / "tune-overrides.json"
            overrides.write_text('{"cpu":{"rx":{"threads":1}}}\n')
            seen = root / "seen"
            (root / "rigforge-stub").write_text("#!/bin/sh\nexit 0\n")
            (root / "rigforge-stub").chmod(0o700)
            env = dict(os.environ, PROFILE_ROOT=d, PROFILE_HELPER=str(ROOT / "tests/e2e-thread-profile.sh"))
            command = """
source "$PROFILE_HELPER"
nproc() { echo 8; }
systemctl() { case "$1" in show) echo 0-3 ;; esac; return 0; }
set_cfg() { :; }
die() { echo "die: $*" >&2; exit 9; }
skip() { echo "skip: $*" >&2; }
thread_profile_check() { printf '%s=%s\\n' "$1" "$(tr -d '\\n ' <"$THREAD_PROFILE_OVERRIDES")" >>"$PROFILE_ROOT/seen"; }
thread_profile_affinity_check() { printf 'affinity %s %s-%s\\n' "$1" "$2" "$3" >>"$PROFILE_ROOT/seen"; }
RIGFORGE="$PROFILE_ROOT/rigforge-stub"
THREAD_PROFILE_SAVED="$PROFILE_ROOT/saved"
THREAD_PROFILE_OVERRIDES="$PROFILE_ROOT/tune-overrides.json"
thread_profile_restricted_service xmrig "$PROFILE_ROOT/system" 8
"""
            result = subprocess.run(["bash", "-c", command], env=env, capture_output=True, timeout=5)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            lines = seen.read_text().splitlines()
            self.assertEqual(
                lines,
                [
                    "restricted service auto-selection={}",
                    "affinity restricted service auto-selection 4-7",
                    "cap above auto-selection (restricted service)={}",
                    "affinity cap above auto-selection (restricted service) 4-7",
                ],
            )

    def test_restricted_rows_skip_when_auto_selection_is_not_above_the_restricted_set(self):
        with tempfile.TemporaryDirectory() as d:
            env = dict(os.environ, PROFILE_ROOT=d, PROFILE_HELPER=str(ROOT / "tests/e2e-thread-profile.sh"))
            command = """
source "$PROFILE_HELPER"
nproc() { echo 8; }
systemctl() { echo "systemctl $*" >>"$PROFILE_ROOT/calls"; }
skip() { echo "skip: $*"; }
die() { echo "die: $*" >&2; exit 9; }
thread_profile_restricted_service xmrig "$PROFILE_ROOT/system" 4
"""
            result = subprocess.run(["bash", "-c", command], env=env, capture_output=True, text=True, timeout=5)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn("skip: restricted service cap: auto-selection (4)", result.stdout)
            self.assertFalse((Path(d) / "calls").exists())
            self.assertFalse((Path(d) / "system").exists())

    def test_restriction_restore_retries_after_failed_reload(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            unit_dir = root / "system" / "xmrig.service.d"
            unit_dir.mkdir(parents=True)
            (unit_dir / "e2e-thread-profile.conf").write_text("[Service]\nAllowedCPUs=0-1\n")
            (root / "rigforge-stub").write_text("#!/bin/sh\nexit 0\n")
            (root / "rigforge-stub").chmod(0o700)
            env = dict(os.environ, PROFILE_ROOT=d, PROFILE_HELPER=str(ROOT / "tests/e2e-thread-profile.sh"))
            command = """
source "$PROFILE_HELPER"
systemctl() { return 1; }
RIGFORGE="$PROFILE_ROOT/rigforge-stub"
THREAD_PROFILE_DROPIN="$PROFILE_ROOT/system/xmrig.service.d/e2e-thread-profile.conf"
thread_profile_restore || true
systemctl() { echo "$*" >>"$PROFILE_ROOT/calls"; return 0; }
thread_profile_restore
echo "dropin=[$THREAD_PROFILE_DROPIN]"
"""
            result = subprocess.run(["bash", "-c", command], env=env, capture_output=True, text=True, timeout=5)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn("dropin=[]", result.stdout)
            self.assertEqual((root / "calls").read_text().strip(), "daemon-reload")

    def test_restriction_restore_fails_when_daemon_reload_fails(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            unit_dir = root / "system" / "xmrig.service.d"
            unit_dir.mkdir(parents=True)
            dropin = unit_dir / "e2e-thread-profile.conf"
            dropin.write_text("[Service]\nAllowedCPUs=0-1\n")
            (root / "rigforge-stub").write_text("#!/bin/sh\nexit 0\n")
            (root / "rigforge-stub").chmod(0o700)
            env = dict(os.environ, PROFILE_ROOT=d, PROFILE_HELPER=str(ROOT / "tests/e2e-thread-profile.sh"))
            command = """
source "$PROFILE_HELPER"
systemctl() { return 1; }
RIGFORGE="$PROFILE_ROOT/rigforge-stub"
THREAD_PROFILE_DROPIN="$PROFILE_ROOT/system/xmrig.service.d/e2e-thread-profile.conf"
thread_profile_restore
"""
            result = subprocess.run(["bash", "-c", command], env=env, capture_output=True, timeout=5)
            self.assertNotEqual(result.returncode, 0)
            self.assertFalse(dropin.exists())

    def test_snapshot_cleanup_failure_does_not_fail_restoration(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            snapshot = root / "snapshot"
            snapshot.mkdir()
            original = b'{"cpu":{"rx":12}}\n'
            (snapshot / "overrides.json").write_bytes(original)
            overrides = root / "tune-overrides.json"
            overrides.write_text('{"cpu":{"rx":1}}\n')
            env = dict(os.environ, PROFILE_ROOT=d, PROFILE_HELPER=str(ROOT / "tests/e2e-thread-profile.sh"))
            command = """
source "$PROFILE_HELPER"
THREAD_PROFILE_SAVED="$PROFILE_ROOT/snapshot"
THREAD_PROFILE_OVERRIDES="$PROFILE_ROOT/tune-overrides.json"
THREAD_PROFILE_EXISTED=1
rm() { return 1; }
thread_profile_restore
"""
            result = subprocess.run(["bash", "-c", command], env=env, capture_output=True, timeout=5)
            self.assertEqual(result.returncode, 0)
            self.assertEqual(overrides.read_bytes(), original)
            self.assertTrue(snapshot.exists())


if __name__ == "__main__":
    unittest.main()
