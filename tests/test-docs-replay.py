import base64
import ipaddress
import json
import os
import socket
from pathlib import Path
import subprocess
import unittest
from unittest.mock import Mock, patch

import docs_replay
from docs_replay import (Guest, PlatformError, ReplayError, block, candidate,
                         check_config, recipes, replay, source_vocabulary)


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

    def test_exec_failure_reports_only_bounded_check_messages(self):
        noise = b"token=secret-value\nunrelated output\n"
        marked = b"".join(f"e2e-docs-guest: step {i}\n".encode() for i in range(9))
        status = {"exited": True, "exitcode": 1,
                  "out-data": base64.b64encode(noise + marked).decode()}
        with patch.object(self.guest, "agent", side_effect=[{"pid": 42}, status]):
            with self.assertRaises(ReplayError) as caught:
                self.guest.run("true\n")
        self.assertEqual(str(caught.exception),
                         "guest check or documented command failed: e2e-docs-guest: step 2"
                         " | e2e-docs-guest: step 3 | e2e-docs-guest: step 4 | e2e-docs-guest: step 5"
                         " | e2e-docs-guest: step 6 | e2e-docs-guest: step 7 | e2e-docs-guest: step 8")

    def test_exec_failure_detail_is_capped_and_sanitised(self):
        hostile = (b"e2e-docs-guest: a\x1b[31m[x](http://h) @user <b>\n"
                   b"e2e-docs-guest: " + b"x" * 400 + b"\n"
                   b"e2e-docs-guest: first\rforged: line\n")
        status = {"exited": True, "exitcode": 1, "out-data": base64.b64encode(hostile).decode()}
        with patch.object(self.guest, "agent", side_effect=[{"pid": 42}, status]):
            with self.assertRaises(ReplayError) as caught:
                self.guest.run("true\n")
        parts = str(caught.exception).split(": ", 1)[1].split(" | ")
        self.assertEqual(parts[0], "e2e-docs-guest: a??31m?x?(http://h) ?user ?b?")
        self.assertEqual(parts[1], "e2e-docs-guest: " + "x" * 184)
        self.assertEqual(parts[2], "e2e-docs-guest: first")

    def test_exec_failure_reports_masked_product_errors_and_the_step(self):
        text = (b"\x1b[0;32m[INFO]\x1b[0m starting 10.77.0.1:3333\n"
                b"\x1b[1;33m[WARN]\x1b[0m cannot read /boot/grub/grub.cfg for user alice.\n"
                b"\x1b[0;31m[ERROR]\x1b[0m Appliance mode refuses pool bench.example:3333, token=hunter2.\n")
        status = {"exited": True, "exitcode": 1, "out-data": base64.b64encode(text).decode()}
        self.guest.vocabulary = frozenset({"cannot", "read", "for", "user", "appliance", "mode", "refuses", "pool"})
        with patch.object(self.guest, "agent", side_effect=[{"pid": 42}, status]):
            with self.assertRaises(ReplayError) as caught:
                self.guest.run("true\n", step="appliance setup")
        message = str(caught.exception)
        self.assertEqual(message, "guest check or documented command failed (step appliance setup): "
                         "rigforge warn: cannot read _ for user _ | "
                         "rigforge error: Appliance mode refuses pool _")
        for leaked in ("10.77.0.1", "grub.cfg", "alice", "bench.example", "hunter2", "INFO"):
            self.assertNotIn(leaked, message)

    def test_identifying_and_marker_words_are_masked_even_when_the_product_uses_them(self):
        self.guest.vocabulary = frozenset({"error", "pass", "fail", "bench", "root", "token", "pool", "mode"})
        text = b"[ERROR] PASS: bench root token pool mode fail.\n"
        status = {"exited": True, "exitcode": 1, "out-data": base64.b64encode(text).decode()}
        with patch.object(self.guest, "agent", side_effect=[{"pid": 42}, status]):
            with self.assertRaises(ReplayError) as caught:
                self.guest.run("true\n")
        self.assertEqual(str(caught.exception),
                         "guest check or documented command failed: rigforge error: _ pool mode _")

    def test_source_vocabulary_is_the_products_own_words(self):
        vocabulary = source_vocabulary(Path(__file__).resolve().parent.parent)
        for word in ("appliance", "uninstall", "error"):
            self.assertIn(word, vocabulary)
        self.assertNotIn("alice", vocabulary)

    def test_a_failed_step_also_reports_masked_output_lines_and_the_exit_code(self):
        self.guest.vocabulary = frozenset({"fatal", "could", "not", "resolve", "host", "aborted", "while", "compiling", "xmrig", "build", "output", "last", "lines", "error", "rigforge"})
        text = (b"fatal: unable to access 'https://github.com/xmrig/xmrig.git/': Could not resolve host: github.com\n"
                b"[ERROR] rigforge aborted while compiling XMRig (exit 128).\n"
                b"  Build output is in: /root/work/build.log last lines:\n")
        status = {"exited": True, "exitcode": 1, "out-data": base64.b64encode(text).decode()}
        with patch.object(self.guest, "agent", side_effect=[{"pid": 42}, status]):
            with self.assertRaises(ReplayError) as caught:
                self.guest.run("true\n", step="appliance setup")
        message = str(caught.exception)
        self.assertIn("rigforge output: fatal: _ Could not resolve host: _", message)
        self.assertIn("rigforge error: rigforge aborted while compiling XMRig exit=128", message)
        for leaked in ("github", "xmrig.git", "/root", "build.log"):
            self.assertNotIn(leaked, message)
        with patch.object(self.guest, "agent", side_effect=[{"pid": 42}, status]):
            with self.assertRaises(ReplayError) as quiet:
                self.guest.run("true\n")
        self.assertNotIn("rigforge output", str(quiet.exception))
        self.assertIn("rigforge error: rigforge aborted while compiling XMRig exit=128", str(quiet.exception))

    def test_merge_prefixes_the_script_with_a_stderr_redirect(self):
        status = {"exited": True, "exitcode": 0, "out-data": ""}
        with patch.object(self.guest, "agent", side_effect=[{"pid": 42}, status]) as agent:
            self.guest.run("echo x\n", merge=True)
            sent = base64.b64decode(agent.call_args_list[0].kwargs["input-data"])
        self.assertEqual(sent, b"exec 2>&1\necho x\n")

    def test_exec_failure_with_non_text_output_stays_generic(self):
        for data in (1, ["x"], "***not-base64***"):
            with self.subTest(data=data):
                status = {"exited": True, "exitcode": 1, "out-data": data}
                with patch.object(self.guest, "agent", side_effect=[{"pid": 42}, status]):
                    with self.assertRaises(ReplayError) as caught:
                        self.guest.run("true\n")
                self.assertEqual(str(caught.exception), "guest check or documented command failed")

    def test_exec_failure_without_check_messages_stays_generic(self):
        status = {"exited": True, "exitcode": 1,
                  "out-data": base64.b64encode(b"token=secret-value\n").decode()}
        with patch.object(self.guest, "agent", side_effect=[{"pid": 42}, status]):
            with self.assertRaises(ReplayError) as caught:
                self.guest.run("true\n")
        self.assertEqual(str(caught.exception), "guest check or documented command failed")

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

    def setUp(self):
        self.root = Path(__file__).resolve().parent.parent
        self.guest = Mock()
        self.guest.virsh.side_effect = ["Persistent: no\n", "running\n", "<domain type='kvm' />"]
        self.guest.run.side_effect = (["/opt/rigforge-docs.TEST\n"] + [""] * 21 +
                                      ["a" * 64 + "\n", "backups/rigforge-backup-20261117-010203.tar.gz\n"] +
                                      [""] * 10)
        self.config = json.dumps({
            "pools": [{"url": f"fixture-{os.getpid()}:12345", "user": "docs-replay", "pass": "x"}],
            "DONATION": 0, "api_allow_from": "127.0.0.1/32"}).encode()
        patcher = patch.object(docs_replay, "candidate", return_value=self.CANDIDATE)
        patcher.start()
        self.addCleanup(patcher.stop)

    def test_full_battery_drives_both_reboots_in_order(self):
        with patch("builtins.print"):
            replay(self.root, self.guest, self.config)
        commands = recipes(self.root)
        scripts = [call.args[0] for call in self.guest.run.call_args_list]
        self.assertEqual(len(scripts), 34)
        self.assertIn("mktemp -d /opt/rigforge-docs.XXXXXX", scripts[0])
        self.assertNotIn("/tmp", scripts[0])
        self.assertTrue(scripts[1].endswith(commands["clone"]))
        self.assertIn("config.json", scripts[2])
        for index, marker in ((3, " baseline "), (4, commands["dry-run"]), (5, " dry-run-check "),
                              (6, commands["setup"]), (7, " installed "),
                              (8, " allowlist-refuse "), (9, "169.254.241.3"),
                              (9, "'.api_allow_from = $source'"),
                              (10, " allowlist-accept "), (12, '.control = "enabled"'),
                              (13, " control-apply "), (14, " control-revert "),
                              (15, "git tag v99.99.99"), (16, "E2E_UPGRADE_LEG=noop"),
                              (17, "E2E_UPGRADE_LEG=refused"),
                              (18, f"git fetch --quiet origin {self.CANDIDATE}"),
                              (19, f"E2E_EXPECTED_HEAD={self.CANDIDATE}"), (19, "check.sh upgraded"),
                              (19, "E2E_CONTROL_TOKEN="),
                              (20, commands["setup"]), (21, "check.sh reapplied"),
                              (21, f"E2E_EXPECTED_HEAD={self.CANDIDATE}"), (21, "E2E_CONTROL_TOKEN="),
                              (22, "sha256sum config.json"), (23, "backup --yes"),
                              (25, "restore --yes backups/rigforge-backup-20261117-010203.tar.gz"),
                              (26, "E2E_RESTORED_CONFIG_SHA256=" + "a" * 64),
                              (27, "uninstall --yes"), (28, " removed "),
                              (30, "/dev/tcp/github.com/443"), (31, "RIGFORGE_APPLIANCE=1 LC_ALL=C ./rigforge.sh"),
                              (32, " appliance ")):
            with self.subTest(marker=marker):
                self.assertIn(marker, scripts[index])
        steps = [call.kwargs.get("step") for call in self.guest.run.call_args_list if call.kwargs.get("step")]
        self.assertEqual(steps, ["candidate setup", "uninstall", "appliance config", "network wait", "appliance setup",
                                 "appliance uninstall"])
        self.assertTrue(all(call.kwargs.get("merge") for call in self.guest.run.call_args_list if call.kwargs.get("step")))
        self.assertEqual([call.args[0] for call in self.guest.reboot.call_args_list],
                         [commands["reboot"]] * 3)

    def test_network_wait_is_bounded_and_succeeds_only_once_the_clone_host_accepts(self):
        self.assertTrue(docs_replay.NETWORK_WAIT.startswith("timeout 180 bash -c "))
        with socket.socket() as listener:
            listener.bind(("127.0.0.1", 0))
            listener.listen(1)
            port = listener.getsockname()[1]
            reachable = docs_replay.NETWORK_WAIT.replace("github.com/443", f"127.0.0.1/{port}")
            self.assertEqual(subprocess.run(["bash", "-se"], input=reachable, text=True, timeout=30).returncode, 0)
        unreachable = docs_replay.NETWORK_WAIT.replace("github.com/443", f"127.0.0.1/{port}").replace("180", "3")
        self.assertEqual(subprocess.run(["bash", "-se"], input=unreachable, text=True, timeout=30).returncode, 124)

    def test_bad_digest_or_archive_path_stops_before_restore(self):
        for digest, archive, stop in (
                ("not-a-digest", "backups/rigforge-backup-20261117-010203.tar.gz", 23),
                ("a" * 64, "backups/untrusted.tar.gz", 24)):
            with self.subTest(archive=archive):
                self.guest.reset_mock()
                self.guest.virsh.side_effect = ["Persistent: no\n", "running\n", "<domain type='kvm' />"]
                self.guest.run.side_effect = (["/opt/rigforge-docs.TEST\n"] + [""] * 21 +
                                              [digest + "\n", archive + "\n"])
                with patch("builtins.print"), self.assertRaisesRegex(ReplayError, "digest|archive"):
                    replay(self.root, self.guest, self.config)
                self.assertEqual(self.guest.run.call_count, stop)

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

    def test_failed_dry_run_check_prevents_setup(self):
        self.guest.run.side_effect = ["/opt/rigforge-docs.TEST\n"] + [""] * 4 + [ReplayError("changed")]
        with self.assertRaisesRegex(ReplayError, "changed"):
            replay(self.root, self.guest, self.config)
        self.guest.reboot.assert_not_called()
        self.assertEqual(self.guest.run.call_count, 6)


if __name__ == "__main__":
    unittest.main()
