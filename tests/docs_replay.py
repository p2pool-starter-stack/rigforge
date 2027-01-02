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
from urllib.request import urlopen
from xml.etree import ElementTree


PROBE_TAG = "v99.99.99"
ALLOWED_SECOND_SOURCE = "169.254.241.3"
READER = "docs-reader"
CLONE = "/opt/rigforge"
CANONICAL = "https://github.com/p2pool-starter-stack/rigforge.git"
RELEASES = "https://api.github.com/repos/p2pool-starter-stack/rigforge/releases?per_page=100"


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


def candidate(root):
    result = subprocess.run(["git", "-C", str(root), "rev-parse", "HEAD"],
                            capture_output=True, text=True)
    sha = result.stdout.strip()
    if result.returncode != 0 or not re.fullmatch(r"[0-9a-f]{40}", sha):
        raise ReplayError("candidate commit of the driver checkout is unavailable")
    return sha


def source_commit(root):
    result = subprocess.run(["git", "-c", f"safe.directory={root}", "-C", str(root), "rev-parse", "HEAD"],
                            capture_output=True, text=True, timeout=20)
    if result.returncode or not re.fullmatch(r"[0-9a-f]{40}", result.stdout.strip()):
        raise ReplayError("cannot resolve the commit under test")
    return result.stdout.strip()


def previous_release(root):
    number = re.fullmatch(r"(\d+)\.(\d+)\.(\d+)", (root / "VERSION").read_text().strip())
    if not number:
        raise ReplayError("VERSION is not three numbers")
    version = tuple(map(int, number.groups()))
    try:
        with urlopen(RELEASES, timeout=60) as response:
            releases = json.load(response)
        tags = {}
        for release in releases:
            found = re.fullmatch(r"v(\d+)\.(\d+)\.(\d+)", release["tag_name"])
            if found and not release["draft"] and not release["prerelease"]:
                tags[tuple(map(int, found.groups()))] = release["tag_name"]
        tag = tags[max(published for published in tags if published < version)]
        ref = f"refs/tags/{tag}"
        listing = subprocess.run(["git", "ls-remote", CANONICAL, ref, ref + "^{}"],
                                 capture_output=True, text=True, timeout=60, check=True).stdout
        refs = dict(line.split("\t")[::-1] for line in listing.splitlines())
        commit = refs.get(ref + "^{}") or refs[ref]
        if not re.fullmatch(r"[0-9a-f]{40}", commit):
            raise ValueError("not a commit")
    except Exception as exc:
        raise PlatformError("the previous published release is unavailable") from exc
    return tag, commit


def from_previous_release(root, clone):
    documented = re.search(r"git clone --branch (v[0-9.]+) (https://\S+)", clone)
    if not documented:
        raise ReplayError("documented clone is not pinned to a release tag")
    if documented[2] != CANONICAL:
        raise ReplayError("documented clone origin is not the canonical repository")
    tag, commit = previous_release(root)
    return clone.replace(f"--branch {documented[1]} ", f"--branch {tag} "), tag, commit


def as_reader(script):
    return f"cd /\nrunuser -u {READER} -- bash -se <<'READER'\numask 002\n{script}\nREADER\n"


def replay(root, guest, config):
    commands = recipes(root)
    commit = candidate(root)
    commands["clone"], start, start_commit = from_previous_release(root, commands["clone"])
    allow_from = json.loads(config)["api_allow_from"]
    token = uuid.uuid4().hex
    info = guest.virsh("dominfo", guest.domain)
    if not re.search(r"^Persistent:\s+no\s*$", info, re.MULTILINE):
        raise ReplayError("docs replay requires a transient disposable domain")
    if guest.virsh("domstate", guest.domain).strip() != "running":
        raise PlatformError("disposable guest is not running")
    if ElementTree.fromstring(guest.virsh("dumpxml", guest.domain)).get("type") != "kvm":
        raise PlatformError("docs replay requires a KVM guest")
    work = guest.run(f"umask 022; useradd --create-home {READER}\n"
                     f"printf '{READER} ALL=(ALL) NOPASSWD: ALL\\n' >/etc/sudoers.d/{READER}\n"
                     "mktemp -d /opt/rigforge-docs.XXXXXX\n", label="create guest scratch directory").strip()
    if not re.fullmatch(r"/opt/rigforge-docs\.[A-Za-z0-9]+", work):
        raise ReplayError("invalid guest scratch directory")
    quoted = shlex.quote(work)
    helper = base64.b64encode((root / "tests/e2e-docs-guest.sh").read_bytes()).decode()
    prepared = base64.b64encode(config).decode()
    guest.run(f"chmod 755 {quoted}\ncd {quoted}\nprintf %s {helper} | base64 -d >check.sh\n"
              f"mkdir -m 700 state\n" + as_reader(commands["clone"]) +
              f'[ "$(git -C {CLONE} rev-parse HEAD)" = {start_commit} ] ||'
              f" {{ echo 'the documented clone is not {start} at {start_commit}'; exit 1; }}\n",
              timeout=300, label="documented clone")
    print(f"PASS: documented clone started from published release {start} at {start_commit}", flush=True)
    guest.run(f"cd {CLONE}\numask 077\nprintf %s {prepared} | base64 -d >config.json\nchown {READER} config.json\n", label="write prepared config")
    check = f"bash {quoted}/check.sh"
    args = f"{CLONE} {quoted}/state"
    guest.run(f"{check} baseline {args}\n", label="baseline check")
    guest.run(as_reader(f"cd {CLONE}\n" + commands["dry-run"]), label="documented dry run")
    guest.run(f"{check} dry-run-check {args}\n", label="dry-run check")
    print("PASS: documented clone and dry run preserved system state", flush=True)
    guest.run(as_reader(f"cd {CLONE}\n" + commands["setup"]), timeout=3600, label="documented setup")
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
    guest.run(f"E2E_ALLOWLIST_ALLOWED_SOURCE={ALLOWED_SECOND_SOURCE} {check} allowlist-refuse {args}\n", timeout=300, label="allowlist refuse check")
    guest.run("cd " + CLONE + "\njq --arg source " + shlex.quote(ALLOWED_SECOND_SOURCE) +
              " '.api_allow_from = $source' config.json >config.tmp && mv config.tmp config.json\n"
              "sudo ./rigforge.sh apply\n", timeout=300, label="apply the second-source allowlist")
    guest.run(f"E2E_ALLOWLIST_ALLOWED_SOURCE={ALLOWED_SECOND_SOURCE} {check} allowlist-accept {args}\n", timeout=180, label="allowlist accept check")
    guest.run("cd " + CLONE + "\njq --arg original " + shlex.quote(allow_from) +
              " '.api_allow_from = $original' config.json >config.tmp && mv config.tmp config.json\n"
              "sudo ./rigforge.sh apply\n", timeout=300, label="restore the allowlist")
    print("PASS: API allowlist refused a second source and accepted an allowed source", flush=True)
    guest.run("cd " + CLONE + "\njq --arg token " + shlex.quote(token) +
              " '.control = \"enabled\" | .control_upgrade = \"enabled\" | .ACCESS_TOKEN = $token'"
              " config.json >config.tmp && mv config.tmp config.json\n"
              "sudo ./rigforge.sh apply\n", timeout=600, label="enable control")
    guest.run(f"E2E_CONTROL_TOKEN={token} {check} control-apply {args}\n", timeout=480, label="control apply check")
    guest.run(f"E2E_CONTROL_TOKEN={token} {check} control-revert {args}\n", timeout=900, label="control rollback check")
    print("PASS: writable control path applied one change and rolled back one failing change", flush=True)
    guest.run("cd " + CLONE + "\nprobe=$(git -c user.name=docs-replay -c user.email=docs-replay@localhost"
              " commit-tree 'HEAD^{tree}' -p HEAD -m 'docs replay upgrade probe')\n"
              "git tag " + PROBE_TAG + " \"$probe\"\n", timeout=120, label="tag the upgrade probe")
    guest.run(f"E2E_CONTROL_TOKEN={token} E2E_UPGRADE_LEG=noop E2E_CONTROL_PROBE_TAG={PROBE_TAG} "
              f"{check} upgrade-leg {args}\n", timeout=480, label="upgrade noop leg")
    guest.run(f"E2E_CONTROL_TOKEN={token} E2E_UPGRADE_LEG=refused E2E_CONTROL_PROBE_TAG={PROBE_TAG} "
              f"{check} upgrade-leg {args}\n", timeout=900, label="upgrade refused leg")
    print("PASS: remote-upgrade chain reached noop and refused a forged tag with the checkout intact", flush=True)
    guest.run(f"[ \"$(git -C {CLONE} rev-parse HEAD)\" != {commit} ] ||"
              " { echo 'the starting release is already the candidate'; exit 1; }\n"
              f"E2E_EXPECTED_HEAD={commit} {check} mirror-setup {args}\n", timeout=600, label="local upgrade mirror")
    guest.run(f"E2E_CONTROL_TOKEN={token} E2E_UPGRADE_LEG=forward E2E_EXPECTED_HEAD={commit} E2E_CONTROL_TIMEOUT=900 "
              f"{check} upgrade-leg {args}\n", timeout=1200, label="remote upgrade to the candidate")
    guest.run(f"{check} mirror-restore {args}\n", timeout=600, label="restore origin")
    guest.run(f"E2E_CONTROL_TOKEN={token} E2E_EXPECTED_HEAD={commit} {check} upgraded {args}\n", timeout=900, label="upgraded check")
    print("PASS: remote upgrade from the previous release to the candidate kept shares landing", flush=True)
    guest.run(as_reader(f"cd {CLONE}\n" + commands["setup"]) + "test ! -e /etc/rigforge-root-guard\n", timeout=3600, label="candidate setup")
    guest.reboot(commands["reboot"])
    guest.run(f"E2E_CONTROL_TOKEN={token} E2E_EXPECTED_HEAD={commit} {check} reapplied {args}\n", timeout=900, label="reapplied check")
    print("PASS: the candidate's setup re-run reserved HugePages through GRUB and survived a reboot", flush=True)
    digest = guest.run(f"cd {CLONE}\nsha256sum config.json | awk '{{print $1}}'\n", label="config digest").strip()
    if not re.fullmatch(r"[0-9a-f]{64}", digest):
        raise ReplayError("config digest is unreadable")
    archive = guest.run(as_reader(f"cd {CLONE}\nsudo ./rigforge.sh backup --yes </dev/null\n"
                                  "archive=$(ls -1 backups/rigforge-backup-*.tar.gz | sort | tail -1)\n"
                                  "test \"$(stat -c %a:%U \"$archive\")\" = \"600:$(id -un)\" && "
                                  "tar -tzf \"$archive\" >/dev/null && printf '%s\\n' \"$archive\""),
                        timeout=300, label="backup").strip().splitlines()[-1]
    if not re.fullmatch(r"backups/rigforge-backup-[0-9]{8}-[0-9]{6}\.tar\.gz", archive):
        raise ReplayError("backup archive path is invalid")
    guest.run(f"cd {CLONE}\njq '.DONATION = 1' config.json >config.tmp && mv config.tmp config.json\n", label="edit config before restore")
    guest.run(as_reader(f"cd {CLONE}\nsudo ./rigforge.sh restore --yes {shlex.quote(archive)}"), timeout=300, label="restore")
    guest.run(f"E2E_RESTORED_CONFIG_SHA256={digest} {check} restored {args}\n", timeout=120, label="restored check")
    print("PASS: backup and restore round-tripped the config", flush=True)
    guest.run(as_reader(f"cd {CLONE}\nsudo ./rigforge.sh uninstall --yes"), timeout=120, label="documented uninstall")
    guest.reboot(commands["reboot"])
    guest.run(f"{check} removed {args}\n", label="removed check")
    print("PASS: uninstall remained complete after reboot", flush=True)
    direct = base64.b64encode(json.dumps({**json.loads(config), "tor_socks5": None}).encode()).decode()
    guest.run(f"cd {CLONE}\numask 077\nprintf %s {direct} | base64 -d >config.json\n", label="appliance config")
    guest.run(f"cd {CLONE}\nsudo env RIGFORGE_APPLIANCE=1 LC_ALL=C ./rigforge.sh\n", timeout=3600,
              label="appliance setup")
    guest.run(f"{check} appliance {args}\n", timeout=900, label="appliance check")
    print("PASS: appliance mode ran with runtime-only units on the stock systemd guest", flush=True)
    guest.run(f"cd {CLONE}\nsudo env RIGFORGE_APPLIANCE=1 ./rigforge.sh uninstall --yes\n", timeout=120,
              label="appliance uninstall")
    guest.run(f"{check} appliance-removed {args}\n", timeout=300, label="appliance removed check")
    print("PASS: appliance uninstall left no units, processes, listeners or firewall table", flush=True)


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
    try:
        ipaddress.ip_network(data["api_allow_from"], strict=False)
    except ValueError:
        raise ReplayError("prepared config api_allow_from must be one valid address or network") from None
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
