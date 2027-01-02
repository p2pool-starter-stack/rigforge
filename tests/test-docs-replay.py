import base64
import http.client
import io
import ipaddress
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import Mock, patch

import docs_replay
from docs_replay import (Guest, PlatformError, ReplayError, block, candidate,
                         check_config, main, recipes, redactions, replay, source_commit)


class Markers(unittest.TestCase):
    def test_repository_recipes(self):
        self.assertEqual(set(recipes(Path(__file__).resolve().parent.parent)),
                         {"clone", "dry-run", "setup", "reboot"})

    def test_extracts_verbatim(self):
        text = "<!-- docs-replay:setup:begin -->\n```bash\nsudo ./rigforge.sh\n```\n<!-- docs-replay:setup:end -->"
        self.assertEqual(block(text, "setup"), "sudo ./rigforge.sh\n")
        self.assertEqual(block(text.replace("rigforge.sh", "rigforge.sh setup"), "setup"),
                         "sudo ./rigforge.sh setup\n")

    def test_missing_duplicate_empty_reversed_and_malformed_blocks_fail(self):
        begin = "<!-- docs-replay:setup:begin -->"
        end = "<!-- docs-replay:setup:end -->"
        for text in ("", begin + begin + end, end + begin,
                     begin + "\n```bash\n\n```\n" + end,
                     begin + "\n```bash\nif\n```\n" + end,
                     begin + "echo unmarked" + end):
            with self.subTest(text=text), self.assertRaises(ReplayError):
                block(text, "setup")


class Configuration(unittest.TestCase):
    def config(self):
        return {"pools": [{"url": f"fixture-{os.getpid()}:{10000 + os.getpid() % 40000}",
                           "user": "docs-replay", "pass": "x"}],
                "api_allow_from": str(ipaddress.IPv4Address(os.getpid()))}

    def test_minimal_fixture_is_accepted(self):
        check_config(json.dumps(self.config()))

    def test_credentials_and_extra_settings_are_rejected(self):
        for field, value in (("ACCESS_TOKEN", "fixture"), ("api", "enabled"),
                             ("control", "enabled"), ("DONATION", 1)):
            data = self.config()
            data[field] = value
            with self.subTest(field=field), self.assertRaises(ReplayError):
                check_config(json.dumps(data))
        for field, value in (("user", "nonfixture"), ("pass", "nonfixture"), ("tls", True)):
            data = self.config()
            data["pools"][0][field] = value
            with self.subTest(field=field), self.assertRaises(ReplayError):
                check_config(json.dumps(data))

    def test_endpoint_cannot_embed_credentials_or_a_path(self):
        for transform in (lambda url: "credential@" + url, lambda url: url + "/path"):
            data = self.config()
            data["pools"][0]["url"] = transform(data["pools"][0]["url"])
            with self.assertRaises(ReplayError):
                check_config(json.dumps(data))

    def test_allowlist_matches_the_products_single_address_or_network_grammar(self):
        for value in ("::1/128", "192.168.7.0/24"):
            data = self.config()
            data["api_allow_from"] = value
            with self.subTest(value=value):
                check_config(json.dumps(data))
        for value in ("127.0.0.1/32, ::1/128", "127.0.0.1/33", "not-a-network", " "):
            data = self.config()
            data["api_allow_from"] = value
            with self.subTest(value=value), self.assertRaises(ReplayError):
                check_config(json.dumps(data))


class Candidate(unittest.TestCase):
    def test_driver_checkout_head_is_the_candidate(self):
        completed = Mock(return_value=Mock(returncode=0, stdout="ab" * 20 + "\n"))
        with patch.object(docs_replay.subprocess, "run", completed):
            self.assertEqual(candidate(Path("/fixture")), "ab" * 20)

    def test_missing_or_malformed_head_is_refused(self):
        for result in (Mock(returncode=128, stdout=""), Mock(returncode=0, stdout="main\n")):
            with self.subTest(returncode=result.returncode), \
                    patch.object(docs_replay.subprocess, "run", Mock(return_value=result)), \
                    self.assertRaises(ReplayError):
                candidate(Path("/fixture"))


class PreviousRelease(unittest.TestCase):
    PEELED = "ab" * 20

    def start(self, version, releases, listing=None):
        if listing is None:
            listing = lambda ref: f"{'11' * 20}\t{ref}\n{self.PEELED}\t{ref}^{{}}\n"
        def git(command, **_):
            self.assertEqual(command[:3], ["git", "ls-remote", docs_replay.CANONICAL])
            return Mock(stdout=listing(command[3]))
        body = releases if isinstance(releases, bytes) else json.dumps(releases).encode()
        with tempfile.TemporaryDirectory() as root, patch.object(docs_replay.subprocess, "run", git), \
                patch.object(docs_replay, "urlopen", return_value=io.BytesIO(body)) as request:
            (Path(root) / "VERSION").write_text(version + "\n")
            try:
                return docs_replay.previous_release(Path(root))
            finally:
                for call in request.call_args_list:
                    self.assertEqual(call.args, (docs_replay.RELEASES,))

    @staticmethod
    def release(tag, draft=False, prerelease=False):
        return {"tag_name": tag, "draft": draft, "prerelease": prerelease}

    def test_highest_published_release_below_the_version(self):
        releases = [self.release("v1.20.0"), self.release("v1.19.2", draft=True),
                    self.release("v1.19.1", prerelease=True), self.release("v1.9.0"),
                    self.release("v1.19.0"), self.release("nightly")]
        self.assertEqual(self.start("1.20.0", releases), ("v1.19.0", self.PEELED))
        self.assertEqual(self.start("1.20.0", releases, lambda ref: f"{'22' * 20}\t{ref}\n"),
                         ("v1.19.0", "22" * 20))
        self.assertRaisesRegex(ReplayError, "three numbers", self.start, "1.20.0-rc1", releases)

    def test_every_bad_answer_is_a_platform_failure(self):
        good = [self.release("v1.19.0")]
        for releases, listing in ((b"<html>", None), ({"message": "API rate limit exceeded"}, None), ([], None),
                                  ([self.release("v1.20.0")], None), (good, lambda ref: ""),
                                  (good, lambda ref: "not a listing\n"), (good, lambda ref: f"short\t{ref}\n")):
            with self.subTest(releases=releases), \
                    self.assertRaisesRegex(PlatformError, "^the previous published release is unavailable$"):
                self.start("1.20.0", releases, listing)

    def test_every_failed_request_is_a_platform_failure(self):
        answer = json.dumps([self.release("v1.19.0")]).encode()
        for target, error in (("urlopen", OSError("unreachable")), ("urlopen", TimeoutError()),
                              ("urlopen", http.client.IncompleteRead(b"")),
                              ("run", subprocess.TimeoutExpired("git", 60)),
                              ("run", subprocess.CalledProcessError(128, "git"))):
            with self.subTest(error=error), tempfile.TemporaryDirectory() as root, \
                    patch.object(docs_replay, "urlopen", return_value=io.BytesIO(answer)) as request, \
                    patch.object(docs_replay.subprocess, "run") as run:
                (Path(root) / "VERSION").write_text("1.20.0\n")
                (request if target == "urlopen" else run).side_effect = error
                with self.assertRaisesRegex(PlatformError, "^the previous published release is unavailable$"):
                    docs_replay.previous_release(Path(root))


class Origin(unittest.TestCase):
    def test_another_documented_origin_is_refused_before_any_request(self):
        for origin in ("https://fixture.invalid/rigforge.git", docs_replay.CANONICAL + ".invalid"):
            with self.subTest(origin=origin), patch.object(docs_replay, "previous_release") as lookup:
                with self.assertRaisesRegex(ReplayError, "canonical"):
                    docs_replay.from_previous_release(Path("/fixture"), f"git clone --branch v1.0.0 {origin}\n")
                lookup.assert_not_called()


class Agent(unittest.TestCase):
    def setUp(self):
        self.guest = Guest("00000000-0000-4000-8000-000000000001")

    def test_non_uuid_domain_refused(self):
        with self.assertRaises(ValueError):
            Guest("existing-domain")

    def test_exec_requires_success(self):
        for status in ({"exited": True, "exitcode": 1},
                       {"exited": True, "signal": 9},
                       {"exited": True, "exitcode": 0, "out-truncated": True}):
            with self.subTest(status=status), patch.object(self.guest, "agent", side_effect=[{"pid": 42}, status]):
                with self.assertRaises(ReplayError):
                    self.guest.run("true\n")

    def test_exec_failure_names_step_exit_and_output(self):
        status = {"exited": True, "exitcode": 3,
                  "out-data": base64.b64encode(b"stdout line\n").decode(),
                  "err-data": base64.b64encode(b"stderr line\n").decode()}
        with patch.object(self.guest, "agent", side_effect=[{"pid": 42}, status]):
            with self.assertRaisesRegex(ReplayError,
                                        r"installed check failed \(exit 3\):\nstdout line\nstderr line"):
                self.guest.run("true\n", label="installed check")

    def test_exec_failure_redacts_pool_and_allowlist_before_truncation(self):
        url = "fixture-pool.invalid:8332"
        guest = Guest("00000000-0000-4000-8000-000000000001",
                      redactions(json.dumps({"pools": [{"url": url}],
                                             "api_allow_from": "10.11.12.13/32"}).encode()))
        output = ("pool: " + url + " host fixture-pool.invalid\n"
                  "pinned to 10.11.12.13/32\n" + "x" * 5000 + "\npool: " + url +
                  " host fixture-pool.invalid pinned to 10.11.12.13/32\n")
        status = {"exited": True, "exitcode": 1,
                  "out-data": base64.b64encode(output.encode()).decode()}
        with patch.object(guest, "agent", side_effect=[{"pid": 42}, status]):
            with self.assertRaises(ReplayError) as caught:
                guest.run("true\n", label="documented setup")
        message = str(caught.exception)
        self.assertNotIn(url, message)
        self.assertNotIn("fixture-pool.invalid", message)
        self.assertNotIn("10.11.12.13/32", message)
        self.assertIn("<pool-url>", message)
        self.assertIn("<pool-host>", message)
        self.assertIn("<api-allow-from>", message)

    def test_exec_failure_redacts_before_truncation_boundary(self):
        url = "Fixture-Pool.INVALID:8332"
        guest = Guest("00000000-0000-4000-8000-000000000001",
                      redactions(json.dumps({"pools": [{"url": url}],
                                             "api_allow_from": "10.11.12.13/32"}).encode()))
        output = "x" * 3990 + url + "y" * 3980
        status = {"exited": True, "exitcode": 1,
                  "out-data": base64.b64encode(output.encode()).decode()}
        with patch.object(guest, "agent", side_effect=[{"pid": 42}, status]):
            with self.assertRaises(ReplayError) as caught:
                guest.run("true\n", label="documented setup")
        self.assertNotIn("INVALID", str(caught.exception))
        self.assertNotIn("Fixture-Pool", str(caught.exception))

    def test_main_redacts_failed_step_output(self):
        url = "fixture-pool.invalid:8332"
        config = {"pools": [{"url": url, "user": "docs-replay", "pass": "x"}],
                  "api_allow_from": "10.11.12.13/32"}
        status = {"exited": True, "exitcode": 1,
                  "out-data": base64.b64encode(
                      f"pool: {url} host fixture-pool.invalid\npinned to 10.11.12.13/32\n".encode()).decode()}
        def drive(root, guest, prepared):
            guest.run("true\n", label="documented setup")
        with tempfile.TemporaryDirectory() as scratch:
            config_path = Path(scratch) / "config.json"
            config_path.write_text(json.dumps(config))
            env = {"E2E_DOCS_DISPOSABLE": "1",
                   "E2E_DOCS_VM_UUID": "00000000-0000-4000-8000-000000000001",
                   "E2E_DOCS_CONFIG": str(config_path)}
            with patch.dict(os.environ, env), patch.object(Guest, "agent",
                                                           side_effect=[{"pid": 42}, status]), \
                 patch("docs_replay.replay", side_effect=drive):
                with self.assertRaises(ReplayError) as caught:
                    main()
        message = str(caught.exception)
        self.assertNotIn(url, message)
        self.assertNotIn("fixture-pool.invalid", message)
        self.assertNotIn("10.11.12.13/32", message)
        self.assertIn("<pool-url>", message)
        self.assertIn("<pool-host>", message)
        self.assertIn("<api-allow-from>", message)

    def test_exec_success_returns_stdout_without_stderr(self):
        status = {"exited": True, "exitcode": 0,
                  "out-data": base64.b64encode(b"value\n").decode(),
                  "err-data": base64.b64encode(b"warning\n").decode()}
        with patch.object(self.guest, "agent", side_effect=[{"pid": 42}, status]):
            self.assertEqual(self.guest.run("true\n"), "value\n")

    def test_platform_error_names_the_step(self):
        with patch.object(self.guest, "agent", side_effect=PlatformError("libvirt command failed")):
            with self.assertRaisesRegex(PlatformError, "documented setup: libvirt command failed"):
                self.guest.run("true\n", label="documented setup")

    def test_exec_failure_output_is_bounded_to_tail(self):
        status = {"exited": True, "exitcode": 1,
                  "out-data": base64.b64encode(b"x" * 9000 + b"tail").decode()}
        with patch.object(self.guest, "agent", side_effect=[{"pid": 42}, status]):
            with self.assertRaises(ReplayError) as caught:
                self.guest.run("true\n", label="documented setup")
        self.assertLess(len(str(caught.exception)), 4300)
        self.assertTrue(str(caught.exception).endswith("tail"))

    def test_exec_preserves_script_and_decodes_output(self):
        status = {"exited": True, "exitcode": 0,
                  "out-data": base64.b64encode(b"done\n").decode()}
        with patch.object(self.guest, "agent", side_effect=[{"pid": 42}, status]) as agent:
            self.assertEqual(self.guest.run("printf 'done\\n'\n"), "done\n")
            arguments = agent.call_args_list[0].kwargs
            self.assertEqual(base64.b64decode(arguments["input-data"]), b"printf 'done\\n'\n")

    def test_reboot_requires_new_boot_id(self):
        with patch.object(self.guest, "boot_id", side_effect=["before", "before", "after"]), \
                patch.object(self.guest, "start"), patch("docs_replay.time.sleep"):
            self.guest.reboot("sudo reboot\n")

    def test_reboot_can_disconnect_before_exec_acknowledgement(self):
        with patch.object(self.guest, "boot_id", side_effect=["before", "after"]), \
                patch.object(self.guest, "start", side_effect=PlatformError("disconnected")), \
                patch("docs_replay.time.sleep"):
            self.guest.reboot("sudo reboot\n")

    def test_stopped_guest_is_platform_failure(self):
        with patch.object(self.guest, "boot_id", return_value="before"), \
                patch.object(self.guest, "start"), \
                patch.object(self.guest, "virsh", return_value="shut off\n"):
            with self.assertRaisesRegex(PlatformError, "remained stopped"):
                self.guest.reboot("sudo reboot\n", timeout=0)

    def test_running_guest_without_new_boot_is_not_autostart_failure(self):
        with patch.object(self.guest, "boot_id", return_value="before"), \
                patch.object(self.guest, "start"), \
                patch.object(self.guest, "virsh", return_value="running\n"):
            with self.assertRaisesRegex(PlatformError, "new boot ID"):
                self.guest.reboot("sudo reboot\n", timeout=0)


class Sequence(unittest.TestCase):
    CANDIDATE = "cd" * 20
    START = "ef" * 20

    def setUp(self):
        self.root = Path(__file__).resolve().parent.parent
        self.guest = Mock()
        self.guest.virsh.side_effect = ["Persistent: no\n", "running\n", "<domain type='kvm' />"]
        self.guest.run.side_effect = (["/opt/rigforge-docs.TEST\n"] + [""] * 6 +
                                      ["measure-rc=0\n"] + [""] * 17 +
                                      ["a" * 64 + "\n", "backups/rigforge-backup-20261117-010203.tar.gz\n"] +
                                      [""] * 10)
        self.config = json.dumps({
            "pools": [{"url": f"fixture-{os.getpid()}:12345", "user": "docs-replay", "pass": "x"}],
            "DONATION": 0, "api_allow_from": "127.0.0.1/32"}).encode()
        for name, value in (("candidate", self.CANDIDATE), ("previous_release", ("v0.0.1", self.START))):
            patcher = patch.object(docs_replay, name, return_value=value)
            patcher.start()
            self.addCleanup(patcher.stop)

    def test_failed_guest_measurement_stops_before_reboot(self):
        self.guest.run.side_effect = ["/opt/rigforge-docs.TEST\n"] + [""] * 6 + ["measure-rc=1\n"] + [""] * 3
        with patch("builtins.print"), self.assertRaises(ReplayError):
            replay(self.root, self.guest, self.config)
        self.guest.reboot.assert_not_called()

    def test_full_battery_drives_both_reboots_in_order(self):
        with patch("builtins.print") as printed:
            replay(self.root, self.guest, self.config)
        printed.assert_any_call(f"PASS: documented clone started from published release v0.0.1 at {self.START}", flush=True)
        commands = recipes(self.root)
        scripts = [call.args[0] for call in self.guest.run.call_args_list]
        self.assertEqual(len(scripts), 37)
        self.assertIn("mktemp -d /opt/rigforge-docs.XXXXXX", scripts[0])
        self.assertNotIn("/tmp", scripts[0])
        def as_operator(script):
            return f"cd /\nrunuser -u docs-reader -- bash -se <<'READER'\numask 002\n{script}\nREADER\n"
        start = docs_replay.from_previous_release(self.root, commands["clone"])[0]
        self.assertIn("sudo git clone --branch v0.0.1 https://github.com/", start)
        head_check = scripts[1].split(as_operator(start))[1]
        for head, code in ((self.START, 0), (self.CANDIDATE, 1)):
            with self.subTest(head=head):
                self.assertEqual(subprocess.run(["bash", "-ec", f"git() {{ echo {head}; }}\n{head_check}"],
                                                capture_output=True).returncode, code)
        self.assertTrue(scripts[19].startswith(f'[ "$(git -C /opt/rigforge rev-parse HEAD)" != {self.CANDIDATE} ] ||'))
        self.assertEqual(scripts[4], as_operator("cd /opt/rigforge\n" + commands["dry-run"]))
        self.assertEqual(scripts[26], as_operator("cd /opt/rigforge\nsudo ./rigforge.sh backup --yes </dev/null\narchive=$(ls -1 backups/rigforge-backup-*.tar.gz | sort | tail -1)\ntest \"$(stat -c %a:%U \"$archive\")\" = \"600:$(id -un)\" && tar -tzf \"$archive\" >/dev/null && printf '%s\\n' \"$archive\""))
        self.assertIn(as_operator("cd /opt/rigforge\nsudo ./rigforge.sh restore --yes backups/rigforge-backup-20261117-010203.tar.gz"), scripts[28])
        self.assertIn("test ! -e /etc/rigforge-root-guard", scripts[23])
        for index in (6, 23):
            self.assertIn(as_operator("cd /opt/rigforge\n" + commands["setup"]), scripts[index])
        self.assertEqual(scripts[30], as_operator("cd /opt/rigforge\nsudo ./rigforge.sh uninstall --yes"))
        self.assertIn("config.json", scripts[2])
        for index, marker in ((3, " baseline "), (4, commands["dry-run"]), (5, " dry-run-check "),
                              (6, commands["setup"]), (7, "measure-refresh-baseline.sh"),
                              (7, f"checkout -q {source_commit(self.root)}"), (8, " installed "),
                              (9, " allowlist-refuse "), (10, "169.254.241.3"),
                              (10, "'.api_allow_from = $source'"),
                              (11, " allowlist-accept "), (13, '.control = "enabled"'),
                              (14, " control-apply "), (15, " control-revert "),
                              (16, "git tag v99.99.99"), (17, "E2E_UPGRADE_LEG=noop"),
                              (18, "E2E_UPGRADE_LEG=refused"),
                              (19, f"E2E_EXPECTED_HEAD={self.CANDIDATE} "), (19, "check.sh mirror-setup"),
                              (20, "E2E_UPGRADE_LEG=forward"), (20, f"E2E_EXPECTED_HEAD={self.CANDIDATE} "),
                              (20, "check.sh upgrade-leg"), (21, "check.sh mirror-restore"),
                              (22, f"E2E_EXPECTED_HEAD={self.CANDIDATE}"), (22, "check.sh upgraded"),
                              (22, "E2E_CONTROL_TOKEN="),
                              (23, commands["setup"]), (24, "check.sh reapplied"),
                              (24, f"E2E_EXPECTED_HEAD={self.CANDIDATE}"), (24, "E2E_CONTROL_TOKEN="),
                              (25, "sha256sum config.json"), (26, "backup --yes"),
                              (28, "restore --yes backups/rigforge-backup-20261117-010203.tar.gz"),
                              (29, "E2E_RESTORED_CONFIG_SHA256=" + "a" * 64),
                              (30, "uninstall --yes"), (31, " removed "),
                              (33, "RIGFORGE_APPLIANCE=1 LC_ALL=C ./rigforge.sh"), (34, " appliance "),
                              (35, "uninstall --yes"), (36, " appliance-removed ")):
            with self.subTest(marker=marker):
                self.assertIn(marker, scripts[index])
        self.assertNotIn("rigforge.sh upgrade\n", "".join(scripts))
        labels = [call.kwargs.get("label") for call in self.guest.run.call_args_list]
        self.assertNotIn(None, labels)
        self.assertEqual(len(labels), len(set(labels)))
        for label in ("candidate setup", "documented uninstall", "appliance config", "appliance setup", "appliance uninstall"):
            self.assertIn(label, labels)
        def written(script):
            return json.loads(base64.b64decode(script.split("printf %s ")[1].split()[0]))
        self.assertNotIn("tor_socks5", written(scripts[2]))
        self.assertEqual(written(scripts[32]), {**written(scripts[2]), "tor_socks5": None})
        self.assertEqual([call.args[0] for call in self.guest.reboot.call_args_list],
                         [commands["reboot"]] * 3)

    def test_bad_digest_or_archive_path_stops_before_restore(self):
        for digest, archive, stop in (
                ("not-a-digest", "backups/rigforge-backup-20261117-010203.tar.gz", 26),
                ("a" * 64, "backups/untrusted.tar.gz", 27)):
            with self.subTest(archive=archive):
                self.guest.reset_mock()
                self.guest.virsh.side_effect = ["Persistent: no\n", "running\n", "<domain type='kvm' />"]
                self.guest.run.side_effect = (["/opt/rigforge-docs.TEST\n"] + [""] * 6 +
                                              ["measure-rc=0\n"] + [""] * 17 +
                                              [digest + "\n", archive + "\n"])
                with patch("builtins.print"), self.assertRaisesRegex(ReplayError, "digest|archive"):
                    replay(self.root, self.guest, self.config)
                self.assertEqual(self.guest.run.call_count, stop)

    def test_checkout_is_visible_to_a_miner_unit_with_private_tmp(self):
        self.assertIn("PrivateTmp=true", (self.root / "systemd/xmrig.service.template").read_text())
        with patch("builtins.print"):
            replay(self.root, self.guest, self.config)
        self.assertNotRegex(self.guest.run.call_args_list[0].args[0], r"(/var)?/tmp/")

    def test_persistent_domain_is_refused_before_mutation(self):
        self.guest.virsh.side_effect = None
        self.guest.virsh.return_value = "Persistent: yes\n"
        with self.assertRaisesRegex(ReplayError, "transient"):
            replay(self.root, self.guest, self.config)
        self.guest.run.assert_not_called()

    def test_stopped_domain_is_refused_before_mutation(self):
        self.guest.virsh.side_effect = ["Persistent: no\n", "shut off\n"]
        with self.assertRaisesRegex(PlatformError, "not running"):
            replay(self.root, self.guest, self.config)
        self.guest.run.assert_not_called()

    def test_emulated_domain_is_refused_before_mutation(self):
        self.guest.virsh.side_effect = ["Persistent: no\n", "running\n", "<domain type='qemu' />"]
        with self.assertRaisesRegex(PlatformError, "KVM"):
            replay(self.root, self.guest, self.config)
        self.guest.run.assert_not_called()

    def test_failed_remote_upgrade_stops_the_battery(self):
        self.guest.run.side_effect = (["/opt/rigforge-docs.TEST\n"] + [""] * 6 +
                                      ["measure-rc=0\n"] + [""] * 12 +
                                      [ReplayError("control apply ended 'rolled_back'")])
        with patch("builtins.print") as printed, self.assertRaisesRegex(ReplayError, "rolled_back"):
            replay(self.root, self.guest, self.config)
        self.assertEqual(self.guest.run.call_count, 21)
        self.assertEqual(self.guest.run.call_args.kwargs["label"], "remote upgrade to the candidate")
        self.assertNotIn("remote upgrade from the previous release", str(printed.call_args_list))

    def test_failed_dry_run_check_prevents_setup(self):
        self.guest.run.side_effect = ["/opt/rigforge-docs.TEST\n"] + [""] * 4 + [ReplayError("changed")]
        with patch("builtins.print"), self.assertRaisesRegex(ReplayError, "changed"):
            replay(self.root, self.guest, self.config)
        self.guest.reboot.assert_not_called()
        self.assertEqual(self.guest.run.call_count, 6)


if __name__ == "__main__":
    unittest.main()
