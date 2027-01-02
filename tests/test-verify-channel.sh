#!/usr/bin/env bash
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT

APT=scripts/verify-apt-channel.sh
BREW=scripts/verify-brew-channel.sh
PROXY=scripts/socks5-proxy.py
REL=.github/workflows/release.yml
VER=.github/workflows/verify-channel.yml

fail() {
    printf 'FAIL: %s\n' "$1" >&2
    exit 1
}

for f in "$APT" "$BREW" "$PROXY" "$REL" "$VER"; do
    [ -f "$f" ] || fail "$f is missing"
done

for s in "$APT" "$BREW"; do
    rc=0
    bash "$s" >/dev/null 2>&1 || rc=$?
    [ "$rc" = 2 ] || fail "$s without arguments exited $rc, not 2"
    rc=0
    bash "$s" nonsense >/dev/null 2>&1 || rc=$?
    [ "$rc" = 2 ] || fail "$s with an unknown subcommand exited $rc, not 2"
done
printf 'PASS: both verifiers refuse no arguments and unknown subcommands with usage\n'

rc=0
bash "$APT" local "$T/missing.deb" >/dev/null 2>"$T/err" || rc=$?
[ "$rc" = 1 ] && grep -q 'no such .deb' "$T/err" || fail "a missing .deb was not refused for that reason"
printf 'x\n' >"$T/fp"
for bad in 1.2.3 v1.2 v1.2.3-rc1; do
    rc=0
    bash "$APT" real "$bad" "$T/fp" >/dev/null 2>"$T/err" || rc=$?
    [ "$rc" = 1 ] && grep -q 'stable vX.Y.Z' "$T/err" || fail "apt real accepted tag $bad"
done
printf 'PASS: the apt verifier refuses a missing .deb and non-stable tags\n'

rc=0
bash "$BREW" local v1.2.3 "$T/SHA256SUMS" "$T/missing.tar.gz" >/dev/null 2>"$T/err" || rc=$?
[ "$rc" = 1 ] && grep -q 'no such tarball' "$T/err" || fail "a missing tarball was not refused for that reason"
printf 'PASS: the brew verifier refuses a missing tarball\n'

mkdir -p "$T/bin"
for tool in sudo brew; do
    printf '#!/bin/sh\necho "%s $*" >>"%s/host-calls"\nexit 1\n' "$tool" "$T" >"$T/bin/$tool"
    chmod +x "$T/bin/$tool"
done
: >"$T/host-calls"
PATH="$T/bin:$PATH" bash "$APT" >/dev/null 2>&1 || true
PATH="$T/bin:$PATH" bash "$APT" local "$T/missing.deb" >/dev/null 2>&1 || true
PATH="$T/bin:$PATH" bash "$APT" real 1.2.3 "$T/fp" >/dev/null 2>&1 || true
PATH="$T/bin:$PATH" bash "$APT" real v1.2.3 "$T/no-such-fingerprint" --tor >/dev/null 2>&1 || true
PATH="$T/bin:$PATH" bash "$BREW" >/dev/null 2>&1 || true
PATH="$T/bin:$PATH" bash "$BREW" local v1.2 "$T/SHA256SUMS" "$T/fp" >/dev/null 2>&1 || true
PATH="$T/bin:$PATH" bash "$BREW" local v1.2.3 "$T/SHA256SUMS" "$T/missing.tar.gz" >/dev/null 2>&1 || true
[ ! -s "$T/host-calls" ] || fail "an argument error touched the host: $(cat "$T/host-calls")"
printf 'PASS: argument errors leave sudo and brew untouched\n'

python3 -I - "$PROXY" "$T" <<'PY' || fail "the SOCKS5 proxy did not carry or log a domain-name CONNECT"
import os
import socket
import struct
import subprocess
import sys
import threading
import time

proxy, scratch = sys.argv[1], sys.argv[2]
log = os.path.join(scratch, "proxy.log")

echo = socket.socket()
echo.bind(("127.0.0.1", 0))
echo.listen(1)
target_port = echo.getsockname()[1]


def serve():
    conn, _ = echo.accept()
    conn.sendall(conn.recv(64).upper())
    conn.close()


threading.Thread(target=serve, daemon=True).start()

probe = socket.socket()
probe.bind(("127.0.0.1", 0))
port = probe.getsockname()[1]
probe.close()
p = subprocess.Popen([sys.executable, "-I", proxy, str(port), log])
try:
    for _ in range(50):
        try:
            socket.create_connection(("127.0.0.1", port), timeout=1).close()
            break
        except OSError:
            time.sleep(0.1)
    else:
        raise SystemExit("proxy did not start")

    def connect(host, tport):
        c = socket.create_connection(("127.0.0.1", port), timeout=10)
        c.sendall(b"\x05\x01\x00")
        assert c.recv(2) == b"\x05\x00"
        name = host.encode()
        c.sendall(b"\x05\x01\x00\x03" + bytes([len(name)]) + name + struct.pack("!H", tport))
        return c, c.recv(10)

    c, reply = connect("localhost", target_port)
    assert reply[1] == 0, reply
    c.sendall(b"ping")
    assert c.recv(16) == b"PING"
    c.close()
    assert open(log).read().strip() == "CONNECT localhost:%d atyp=3" % target_port, open(log).read()

    dead = socket.socket()
    dead.bind(("127.0.0.1", 0))
    dead_port = dead.getsockname()[1]
    dead.close()
    c, reply = connect("localhost", dead_port)
    assert reply[1] != 0, reply
    c.close()
    assert "%d" % dead_port not in open(log).read()
finally:
    p.terminate()
    p.wait()
PY
printf 'PASS: the SOCKS5 proxy carries a domain-name CONNECT, logs it, and refuses an unreachable target\n'

good='{"checks":[{"id":"config-mode","status":"ok","message":"m"},{"id":"config-apply","status":"info","message":"m"},{"id":"service","status":"warn","message":"m"}]}'
printf '%s' "$good" >"$T/doctor-good.json"
bash "$APT" doctor-assert "$T/doctor-good.json" >/dev/null 2>&1 || fail "a doctor report with config-mode ok and config-apply info was refused"
for broken in \
    's/"config-mode","status":"ok"/"config-mode","status":"warn"/' \
    's/"config-apply","status":"info"/"config-apply","status":"warn"/' \
    's/"id":"config-mode"/"id":"other"/' \
    's/"checks":\[.*\]/"checks":[]/'; do
    printf '%s' "$good" | sed "$broken" >"$T/doctor-bad.json"
    rc=0
    bash "$APT" doctor-assert "$T/doctor-bad.json" >/dev/null 2>"$T/err" || rc=$?
    [ "$rc" = 1 ] || fail "a broken doctor report ($broken) was accepted"
done
printf 'PASS: the doctor assertion accepts a healthy fresh-install report and goes red when config-mode, config-apply or the checks are broken\n'

bash "$APT" doctor-assert "$T/doctor-good.json" warn >/dev/null 2>&1 && fail "a report with config-mode ok was accepted when warn was expected"
printf '%s' "$good" | sed 's/"config-mode","status":"ok"/"config-mode","status":"warn"/' >"$T/doctor-warn.json"
bash "$APT" doctor-assert "$T/doctor-warn.json" warn >/dev/null 2>&1 || fail "a report with config-mode warn was refused when warn was expected"
printf 'PASS: the doctor assertion distinguishes config-mode ok from warn, so it tracks the packaged config file\n'

if command -v gpg >/dev/null 2>&1; then
    export GNUPGHOME="$T/gnupg"
    mkdir -p "$GNUPGHOME"
    chmod 700 "$GNUPGHOME"
    for who in one two; do
        gpg --batch --quiet --passphrase '' --quick-generate-key "key $who <$who@example.invalid>" ed25519 sign never >/dev/null 2>&1
    done
    fprs=$(gpg --batch --with-colons --list-keys 2>/dev/null | awk -F: '$1 == "fpr" { print $10 }')
    first=$(printf '%s\n' "$fprs" | sed -n 1p)
    second=$(printf '%s\n' "$fprs" | sed -n 2p)
    printf '%s\n' "$first" >"$T/fpr-first"
    gpg --batch --armor --export "$first" >"$T/one.asc"
    gpg --batch --armor --export "$first" "$second" >"$T/two.asc"
    bash "$APT" key-check "$T/one.asc" "$T/fpr-first" >"$T/out.asc" 2>"$T/err" || fail "the committed single key was refused"
    cmp -s "$T/out.asc" "$T/one.asc" || fail "the key check did not print the export of the committed key"
    rc=0
    bash "$APT" key-check "$T/two.asc" "$T/fpr-first" >/dev/null 2>"$T/err" || rc=$?
    [ "$rc" = 1 ] && grep -q 'differs from the export of the committed fingerprint' "$T/err" || fail "a key file with an extra key behind the committed key was accepted"
    printf '%s\n' "$second" >"$T/fpr-second"
    bash "$APT" key-check "$T/one.asc" "$T/fpr-second" >/dev/null 2>&1 && fail "a key with a different fingerprint was accepted"
    gpg --batch --quiet --passphrase '' --quick-generate-key "key sub <sub@example.invalid>" ed25519 cert never >/dev/null 2>&1
    sub_primary=$(gpg --batch --with-colons --list-keys sub@example.invalid 2>/dev/null | awk -F: '$1 == "fpr" { print $10; exit }')
    gpg --batch --quiet --passphrase '' --quick-add-key "$sub_primary" ed25519 sign never >/dev/null 2>&1
    subkey_fpr=$(gpg --batch --with-colons --list-keys sub@example.invalid 2>/dev/null | awk -F: '$1 == "fpr" { print $10 }' | sed -n 2p)
    printf '%s\n' "$subkey_fpr" >"$T/fpr-subkey"
    gpg --batch --armor --export "$sub_primary" >"$T/subkey.asc"
    rc=0
    bash "$APT" key-check "$T/subkey.asc" "$T/fpr-subkey" >/dev/null 2>"$T/err" || rc=$?
    [ "$rc" = 1 ] && grep -q "the exported key's primary fingerprint .* differs from the committed fingerprint" "$T/err" || fail "a key file whose primary is not the committed fingerprint was accepted when the committed fingerprint named its subkey"
    python3 -I - "$T/two.asc" "$T/crafted.asc" <<'PYEOF2' || fail "could not build the crafted key file"
import base64, pathlib, re, subprocess, sys
src, dst = sys.argv[1], sys.argv[2]
raw = base64.b64decode("".join(l for l in pathlib.Path(src).read_text().splitlines() if l and not l.startswith("-----") and not l.startswith("=")))
packets = []
for line in subprocess.run(["gpg", "--list-packets", src], capture_output=True, text=True).stdout.splitlines():
    m = re.match(r"# off=(\d+) ctb=\w+ tag=(\d+) hlen=(\d+) plen=(\d+)", line)
    if m:
        off, tag, hlen, plen = map(int, m.groups())
        packets.append(raw[off:off + hlen + plen])
packets[-2], packets[-1] = packets[-1], packets[-2]
reordered = b"".join(packets)
crc = 0xb704ce
for byte in reordered:
    crc ^= byte << 16
    for _ in range(8):
        crc <<= 1
        if crc & 0x1000000:
            crc ^= 0x1864cfb
    crc &= 0xffffff
block = "-----BEGIN PGP PUBLIC KEY BLOCK-----\n\n" + base64.encodebytes(reordered).decode() + "=" + base64.b64encode(crc.to_bytes(3, "big")).decode() + "\n-----END PGP PUBLIC KEY BLOCK-----\n"
pathlib.Path(dst).write_text(block)
PYEOF2
    gpg --batch --with-colons --show-keys "$T/crafted.asc" >"$T/shown" 2>/dev/null || true
    [ "$(awk -F: '$1 == "pub" { n++ } END { print n + 0 }' "$T/shown")" = 1 ] || fail "gpg --show-keys does not list exactly one key for the crafted key file"
    [ "$(awk -F: '$1 == "fpr" { print $10; exit }' "$T/shown")" = "$first" ] || fail "gpg --show-keys does not list the committed key first in the crafted key file"
    mkdir -p "$T/imported" && chmod 700 "$T/imported"
    GNUPGHOME="$T/imported" gpg --batch --quiet --import "$T/crafted.asc" >/dev/null 2>&1 || true
    [ "$(GNUPGHOME="$T/imported" gpg --batch --with-colons --list-keys 2>/dev/null | awk -F: '$1 == "pub" { n++ } END { print n + 0 }')" = 2 ] || fail "gpg --import does not bring in the second key of the crafted key file"
    rc=0
    bash "$APT" key-check "$T/crafted.asc" "$T/fpr-first" >/dev/null 2>"$T/err" || rc=$?
    [ "$rc" = 1 ] && grep -q 'differs from the export of the committed fingerprint' "$T/err" || fail "a crafted key file with a signature before a second key's user ID was not refused by the export comparison (exit $rc)"
    {
        cat "$T/one.asc"
        printf 'trailing text\n'
    } >"$T/trailing.asc"
    rc=0
    bash "$APT" key-check "$T/trailing.asc" "$T/fpr-first" >/dev/null 2>"$T/err" || rc=$?
    [ "$rc" = 1 ] && grep -q 'differs from the export of the committed fingerprint' "$T/err" || fail "a key file with bytes after the pinned key was accepted or refused for another reason (exit $rc)"
    mkdir -p "$T/stub"
    printf '%s\n' '#!/usr/bin/env bash' 'case " $* " in' '  *" --export "*) cat "$STUB_EXPORT"; exit 0 ;;' 'esac' 'exec "$REAL_GPG" "$@"' >"$T/stub/gpg"
    chmod 755 "$T/stub/gpg"
    rc=0
    real_gpg=$(command -v gpg)
    PATH="$T/stub:$PATH" REAL_GPG="$real_gpg" STUB_EXPORT="$T/two.asc" bash "$APT" key-check "$T/two.asc" "$T/fpr-first" >/dev/null 2>"$T/err" || rc=$?
    [ "$rc" = 1 ] && grep -q "the export of $first holds 2 public keys" "$T/err" || fail "an export of the committed fingerprint that holds two public keys was not refused by the export check (exit $rc)"
    unset GNUPGHOME
    printf 'PASS: the key check prints only the export of the committed key and refuses an extra key, a different fingerprint and a crafted file\n'
else
    printf 'SKIP: the key check test needs gpg\n'
fi

python3 -I - "$VER" <<'PY' || fail "the failure-issue step can be skipped when the revert step fails"
import sys
import yaml

wf = yaml.safe_load(open(sys.argv[1]))
steps = wf["jobs"]["report"]["steps"]
names = [s["name"] for s in steps]
revert = steps[names.index("Revert the apt feed pointer to the previous good version")]
issue = steps[names.index("Open the failure issue")]
assert revert.get("id") == "revert"
assert "always()" in str(issue.get("if")), issue.get("if")
assert "steps.revert.outcome" in str(issue["env"]), issue["env"]
PY
printf 'PASS: the failure issue is opened even when the revert step fails\n'

mkdir -p "$T/prev-none" "$T/prev-ok" "$T/prev-bad"
printf 'x  rigforge-v1.0.0.tar.gz\n' >"$T/prev-none/SHA256SUMS"
out=$(bash "$APT" previous-deb "$T/prev-none") || fail "a previous release with SHA256SUMS but no .deb aborted instead of skipping"
[ -z "$out" ] || fail "a previous release without a .deb yielded a path: $out"
printf 'deb-bytes\n' >"$T/prev-ok/rigforge_1.0.0_all.deb"
(cd "$T/prev-ok" && sha256sum rigforge_1.0.0_all.deb >SHA256SUMS)
[ "$(bash "$APT" previous-deb "$T/prev-ok")" = "$T/prev-ok/rigforge_1.0.0_all.deb" ] || fail "a verified previous .deb was not selected"
printf 'deb-bytes\n' >"$T/prev-bad/rigforge_1.0.0_all.deb"
printf '%s  rigforge_1.0.0_all.deb\n' "$(printf 'z%.0s' {1..64})" >"$T/prev-bad/SHA256SUMS"
bash "$APT" previous-deb "$T/prev-bad" >/dev/null 2>&1 && fail "a previous .deb that disagrees with its SHA256SUMS was accepted"
printf 'PASS: the previous release is skipped without a .deb, selected when verified and refused when its checksum disagrees\n'

pub=$(grep -n 'Publish the GitHub Release' "$REL" | head -1 | cut -d: -f1)
for need in 'verify-apt-channel.sh local' 'verify-brew-channel.sh local'; do
    at=$(grep -n "$need" "$REL" | head -1 | cut -d: -f1)
    [ -n "$at" ] && [ "$at" -lt "$pub" ] || fail "release.yml does not run '$need' before it publishes"
done
printf 'PASS: release.yml verifies the .deb and the formula locally before publishing\n'

grep -qF 'uses: ./.github/workflows/verify-channel.yml' .github/workflows/apt-feed.yml || fail "apt-feed.yml does not call the verification after publishing"
grep -q 'workflow_run' "$VER" && fail "verify-channel.yml must not use the workflow_run trigger"
grep -q 'paths: \[Formula/rigforge.rb\]' "$VER" || fail "verify-channel.yml does not run when the formula bump merges"
grep -q 'route: \[direct, tor\]' "$VER" || fail "verify-channel.yml lacks the tor route"
[ "$(grep -c 'route: \[direct, tor\]' "$VER")" = 3 ] || fail "each of the apt, brew-asset and brew-tap jobs must run both routes"
grep -q 'verify-apt-channel.sh real "\$TAG" packaging/apt/fingerprint' "$VER" || fail "the real apt leg does not compare against the committed fingerprint"
grep -q 'ref: main' "$VER" || fail "the fingerprint is not read from main"
grep -q 'gh workflow run apt-feed.yml' "$VER" && grep -q 'gh issue create' "$VER" || fail "a failure does not revert the feed and open an issue"
grep -q 'inputs.revert' "$VER" && grep -q "revert: \${{ github.event_name == 'release' }}" .github/workflows/apt-feed.yml || fail "the revert is not limited to a release-triggered publish"
printf 'PASS: verify-channel.yml covers both routes, the pinned fingerprint, the tap merge and failure handling\n'
