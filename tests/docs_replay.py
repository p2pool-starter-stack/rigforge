import base64
import json
import ipaddress
import os
from pathlib import Path
import re
import shlex
import subprocess
import time
import uuid
from urllib.parse import urlsplit
from xml.etree import ElementTree


class ReplayError(Exception):
    pass


class PlatformError(ReplayError):
    pass


def block(text, name):
    parser = Path(__file__).with_name("docs-replay-commands.sh")
    result = subprocess.run(["bash", str(parser), "--block", name],
                            input=text, text=True, capture_output=True)
    if result.returncode:
        raise ReplayError(f"invalid {name} documentation block")
    return result.stdout


def recipes(root):
    guide = (root / "docs/getting-started.md").read_text()
    commands = {name: block(guide, name)
                for name in ("clone", "dry-run", "setup", "reboot")}
    quick = block((root / "README.md").read_text(), "quick-start")
    if quick != commands["clone"] + commands["setup"]:
        raise ReplayError("README quick start and walkthrough commands differ")
    return commands


class Guest:
    def __init__(self, domain, redactions=()):
        self.domain = str(uuid.UUID(domain))
        self.redactions = sorted(((value, placeholder) for value, placeholder in redactions if value),
                                 key=lambda pair: len(pair[0]), reverse=True)

    def virsh(self, *args):
        try:
            result = subprocess.run(["virsh", "--connect", "qemu:///system", *args], capture_output=True,
                                    text=True, timeout=20, env={**os.environ, "LC_ALL": "C"})
        except (OSError, subprocess.TimeoutExpired) as exc:
            raise PlatformError("libvirt command unavailable or timed out") from exc
        if result.returncode:
            raise PlatformError("libvirt command failed")
        return result.stdout

    def agent(self, command, **arguments):
        reply = json.loads(self.virsh("qemu-agent-command", self.domain,
                                     json.dumps({"execute": command, "arguments": arguments})))
        if "error" in reply or "return" not in reply:
            raise PlatformError("guest agent command failed")
        return reply["return"]

    def start(self, script):
        return self.agent("guest-exec", path="/bin/bash", arg=["-se"],
                          **{"input-data": base64.b64encode(script.encode()).decode(),
                             "capture-output": True})["pid"]

    def run(self, script, timeout=60, label="guest command"):
        deadline = time.monotonic() + timeout
        try:
            pid = self.start(script)
            status = self.wait(pid, deadline)
        except PlatformError as error:
            raise PlatformError(f"{label}: {error}") from error
        if status is not None:
            if status.get("exitcode") != 0 or "signal" in status:
                outcome = f"exit {status['exitcode']}" if "exitcode" in status else f"signal {status['signal']}"
                raise ReplayError(f"{label} failed ({outcome}):\n{self._diagnostic(self._output(status))}")
            if status.get("out-truncated"):
                raise ReplayError(f"{label} output was truncated:\n{self._diagnostic(self._output(status))}")
            return base64.b64decode(status.get("out-data", "")).decode()
        raise ReplayError(f"{label} timed out; discard the disposable VM")

    def wait(self, pid, deadline):
        while time.monotonic() < deadline:
            status = self.agent("guest-exec-status", pid=pid)
            if status["exited"]:
                return status
            time.sleep(1)
        return None

    def _output(self, status):
        parts = []
        for key in ("out-data", "err-data"):
            if status.get(key):
                try:
                    parts.append(base64.b64decode(status[key]).decode(errors="replace"))
                except ValueError:
                    parts.append("<undecodable guest output>")
        return "".join(parts)

    def _diagnostic(self, text):
        for value, placeholder in self.redactions:
            text = text.replace(value, placeholder)
        text = text.rstrip()
        if len(text) > 4000:
            text = "...<truncated>...\n" + text[-4000:]
        return text or "<no guest output>"

    def boot_id(self):
        value = self.run("cat /proc/sys/kernel/random/boot_id\n", label="read boot ID").strip()
        return str(uuid.UUID(value))

    def reboot(self, script, timeout=300):
        previous = self.boot_id()
        try:
            self.start(script)
        except PlatformError:
            pass
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            time.sleep(2)
            try:
                if self.boot_id() != previous:
                    return
            except (PlatformError, ReplayError, ValueError):
                pass
        state = self.virsh("domstate", self.domain).strip()
        if state != "running":
            raise PlatformError("guest remained stopped after reboot")
        raise PlatformError("guest failed to return with a new boot ID")


def source_commit(root):
    result = subprocess.run(["git", "-c", f"safe.directory={root}", "-C", str(root), "rev-parse", "HEAD"],
                            capture_output=True, text=True, timeout=20)
    if result.returncode or not re.fullmatch(r"[0-9a-f]{40}", result.stdout.strip()):
        raise ReplayError("cannot resolve the commit under test")
    return result.stdout.strip()


def replay(root, guest, config):
    commands = recipes(root)
    info = guest.virsh("dominfo", guest.domain)
    if not re.search(r"^Persistent:\s+no\s*$", info, re.MULTILINE):
        raise ReplayError("docs replay requires a transient disposable domain")
    if guest.virsh("domstate", guest.domain).strip() != "running":
        raise PlatformError("disposable guest is not running")
    if ElementTree.fromstring(guest.virsh("dumpxml", guest.domain)).get("type") != "kvm":
        raise PlatformError("docs replay requires a KVM guest")
    work = guest.run("umask 022; mktemp -d /opt/rigforge-docs.XXXXXX\n", label="create guest scratch directory").strip()
    if not re.fullmatch(r"/opt/rigforge-docs\.[A-Za-z0-9]+", work):
        raise ReplayError("invalid guest scratch directory")
    quoted = shlex.quote(work)
    helper = base64.b64encode((root / "tests/e2e-docs-guest.sh").read_bytes()).decode()
    prepared = base64.b64encode(config).decode()
    guest.run(f"chmod 755 {quoted}\ncd {quoted}\nprintf %s {helper} | base64 -d >check.sh\n"
              f"mkdir -m 700 state\n" + commands["clone"], timeout=300, label="documented clone")
    guest.run(f"cd {quoted}/rigforge\numask 077\nprintf %s {prepared} | base64 -d >config.json\n", label="write prepared config")
    check = f"bash {quoted}/check.sh"
    args = f"{quoted}/rigforge {quoted}/state"
    guest.run(f"{check} baseline {args}\n", label="baseline check")
    guest.run(f"cd {quoted}/rigforge\n" + commands["dry-run"], label="documented dry run")
    guest.run(f"{check} dry-run-check {args}\n", label="dry-run check")
    print("PASS: documented clone and dry run preserved system state", flush=True)
    guest.run(f"cd {quoted}/rigforge\n" + commands["setup"], timeout=3600, label="documented setup")
    measured = guest.run(
        f"cd {quoted}\ngit clone -q https://github.com/p2pool-starter-stack/rigforge.git measure 2>&1\n"
        f"git -C measure checkout -q {source_commit(root)} 2>&1\n"
        "rc=0\nbash measure/tests/measure-refresh-baseline.sh --reps 5 --warmup 1 --label kvm-guest 2>&1 || rc=$?\n"
        "echo measure-rc=$rc\n", timeout=600, label="refresh baseline")
    print(measured, flush=True)
    if not measured.rstrip().endswith("measure-rc=0"):
        raise ReplayError("refresh baseline measurement failed in the guest")
    print("PASS: refresh baseline measured in the KVM guest", flush=True)
    guest.reboot(commands["reboot"])
    guest.run(f"{check} installed {args}\n", timeout=600, label="installed check")
    print("PASS: reboot autostart, donation, pool, shares and read-only API", flush=True)
    guest.run(f"cd {quoted}/rigforge\nsudo ./rigforge.sh uninstall --yes\n", timeout=120, label="documented uninstall")
    guest.reboot(commands["reboot"])
    guest.run(f"{check} removed {args}\n", label="removed check")
    print("PASS: uninstall remained complete after reboot", flush=True)


def check_config(config):
    data = json.loads(config)
    allowed = {"pools", "DONATION", "api_allow_from", "HOME_DIR", "threads"}
    if not isinstance(data, dict) or set(data) - allowed:
        raise ReplayError("prepared config contains unsupported settings")
    pools = data.get("pools", [])
    if not isinstance(pools, list) or len(pools) != 1 or not isinstance(pools[0], dict):
        raise ReplayError("prepared config needs exactly one throwaway pool")
    if (set(pools[0]) - {"url", "user", "pass"}
            or not isinstance(pools[0].get("url"), str)
            or not pools[0]["url"] or "://" in pools[0]["url"]
            or data.get("DONATION", 0) != 0
            or not isinstance(data.get("api_allow_from"), str) or not data["api_allow_from"]
            or data.get("HOME_DIR") not in (None, "", "DYNAMIC_HOME")
            or pools[0].get("user", "docs-replay") != "docs-replay"
            or pools[0].get("pass", "x") not in ("", "x")):
        raise ReplayError("prepared config needs one throwaway pool, donation zero and an API allowlist")
    ipaddress.ip_network(data["api_allow_from"], strict=False)
    endpoint = urlsplit("//" + pools[0]["url"])
    if (not endpoint.hostname or not endpoint.port or endpoint.username is not None
            or endpoint.password is not None or endpoint.path or endpoint.query or endpoint.fragment
            or any(c.isspace() for c in pools[0]["url"])):
        raise ReplayError("prepared pool must be a plain endpoint without credentials")


def _host(url):
    return url[1:url.index("]")] if url.startswith("[") else url.split(":", 1)[0]


def redactions(config):
    data = json.loads(config)
    url = data["pools"][0]["url"]
    return ((url, "<pool-url>"), (_host(url), "<pool-host>"),
            (data.get("api_allow_from", ""), "<api-allow-from>"))


def main():
    root = Path(__file__).resolve().parent.parent
    if os.environ.get("E2E_DOCS_DISPOSABLE") != "1":
        raise ReplayError("set E2E_DOCS_DISPOSABLE=1 only for a throwaway VM")
    domain = os.environ.get("E2E_DOCS_VM_UUID", "")
    config = Path(os.environ["E2E_DOCS_CONFIG"]).read_bytes()
    check_config(config)
    replay(root, Guest(domain, redactions(config)), config)


if __name__ == "__main__":
    try:
        main()
    except PlatformError as error:
        print(f"PLATFORM FAIL: {error}")
        raise SystemExit(2)
    except (ReplayError, KeyError, ValueError, OSError, ElementTree.ParseError) as error:
        print(f"FAIL: {error}" if isinstance(error, ReplayError) else "FAIL: invalid replay inputs")
        raise SystemExit(1)
