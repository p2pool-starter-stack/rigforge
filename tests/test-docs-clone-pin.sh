#!/usr/bin/env bash
# Docs lint (#584): every documented clone of this repo is pinned to a release tag, never the
# default branch (develop), and no pin is newer than VERSION. A tag clone is a detached HEAD, so the
# docs must not tell users to `git pull` to upgrade either. Static; no hardware or network.
set -Eeuo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
VER=$(tr -d '[:space:]' <"$ROOT/VERSION")

# clone_pin_problem <line> <version>: prints why a clone line is unacceptable, nothing when it is fine.
clone_pin_problem() {
    local tag
    tag=$(printf '%s\n' "$1" | sed -n 's/.*git clone .*--branch \(v[0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\) .*/\1/p')
    if [ -z "$tag" ]; then
        echo "no --branch vX.Y.Z pin"
    elif [ "$(printf '%s\n%s\n' "${tag#v}" "$2" | sort -V | tail -1)" != "$2" ]; then
        echo "pin $tag is newer than VERSION $2"
    fi
}

clone_sudo_problem() {
    local line="${1%%#*}"
    [[ ${line//sudo git clone/} != *"git clone"* ]] || echo "not cloned with sudo, so setup refuses it on Linux"
}

fail=0
expect() {
    local got=no
    [ -z "$(clone_pin_problem "$2" "$3")" ] || got=yes
    if [ "$got" = "$4" ]; then printf 'PASS: %s\n' "$1"; else
        printf 'FAIL: %s\n' "$1" >&2
        fail=1
    fi
}
U=https://github.com/p2pool-starter-stack/rigforge.git
expect "checker rejects a bare clone" "git clone $U" 1.18.0 yes
expect "checker rejects a branch name pin" "git clone --branch develop $U" 1.18.0 yes
expect "checker accepts flags before the pin" "git clone --depth 1 --branch v1.18.0 $U" 1.18.0 no
expect "checker accepts a tag pin" "git clone --branch v1.18.0 $U" 1.18.0 no
expect "checker accepts an older tag" "git clone --branch v1.9.0 $U" 1.18.0 no
expect "checker rejects a tag newer than VERSION" "git clone --branch v1.19.0 $U" 1.18.0 yes
expect "checker compares versions numerically" "git clone --branch v1.9.0 $U" 1.10.0 no
expect_sudo() {
    if [ "$([ -z "$(clone_sudo_problem "$2")" ] || echo refused)" = "$3" ]; then printf 'PASS: %s\n' "$1"; else
        printf 'FAIL: %s\n' "$1" >&2
        fail=1
    fi
}
expect_sudo "sudo checker accepts a root clone" "sudo git clone --branch v1.18.0 $U &&" ""
expect_sudo "sudo checker rejects a plain clone" "git clone --branch v1.18.0 $U" refused
expect_sudo "sudo checker ignores a comment" "git clone --branch v1.18.0 $U # or sudo git clone" refused
expect_sudo "sudo checker rejects one plain clone of two" "sudo git clone $U a; git clone $U b" refused

n=0
while IFS= read -r line; do
    [ -n "$line" ] || continue
    n=$((n + 1))
    problem=$(clone_pin_problem "$line" "$VER")
    problem="$problem${problem:+; }$(clone_sudo_problem "${line#*:*:}")"
    problem="${problem%; }"
    if [ -z "$problem" ]; then printf 'PASS: pinned clone: %s\n' "${line#"$ROOT/"}"; else
        printf 'FAIL: %s: %s\n' "$problem" "${line#"$ROOT/"}" >&2
        fail=1
    fi
done < <(grep -rn 'git clone .*github.com/p2pool-starter-stack/rigforge' "$ROOT/README.md" "$ROOT/docs" --include='*.md' || true)
if grep -nE 'git pull *&&' "$ROOT/README.md" "$ROOT/docs/operations.md" >&2; then
    echo 'FAIL: documented upgrade recipe uses git pull on a detached tag checkout' >&2
    fail=1
else
    printf 'PASS: upgrade recipe does not rely on git pull\n'
fi
if grep -qx 'Version: @VERSION@' "$ROOT/packaging/debian/control"; then
    printf 'PASS: the deb control file takes its version from VERSION\n'
else
    echo 'FAIL: packaging/debian/control hardcodes a package version instead of @VERSION@' >&2
    fail=1
fi
for want in 'apt-mark hold rigforge' 'brew pin rigforge' 'copy the archive out of the folder' 'socks5h://127.0.0.1:9050' 'Signed-By: /etc/apt/keyrings/rigforge.gpg' 'gpg --homedir "$tmp" --batch --quiet --import' 'gpg --homedir "$tmp" --batch --export "$PINNED" >"$tmp/rigforge.gpg"' 'gpg --show-keys --with-colons "$tmp/rigforge.gpg"' 'sudo install -m 0644 "$tmp/rigforge.gpg" /etc/apt/keyrings/rigforge.gpg' \
    'A first install does nothing until you run `sudo rigforge setup`' 'a first install does nothing until you run `rigforge setup`' \
    'The feed is not live yet' 'sudo rm /etc/apt/keyrings/rigforge.gpg' \
    'git clone -c http.proxy=socks5h://127.0.0.1:9050 --branch' 'git config http.proxy socks5h://127.0.0.1:9050' 'export ALL_PROXY=socks5h://127.0.0.1:9050' \
    'From the first release after v1.19.0' 'brew --prefix)/opt/rigforge/libexec/backups/' 'rigforge restore ~/rigforge-backup-' 'create `config.json` yourself first' '"socks5": "127.0.0.1:9050"}], "tor_socks5"' \
    '`sudo rigforge uninstall` if you ran setup, then `sudo apt remove rigforge`'; do
    if grep -qF -- "$want" "$ROOT/docs/getting-started.md"; then printf 'PASS: getting-started documents %s\n' "$want"; else
        printf 'FAIL: getting-started does not document %s\n' "$want" >&2
        fail=1
    fi
done
key_check=$(sed -n "s/^ *awk -F: -v want=\"\$PINNED\" '\(.*\)' &&\$/\1/p" "$ROOT/docs/getting-started.md")
pin=0123456789ABCDEF0123456789ABCDEF01234567
other=FEDCBA9876543210FEDCBA9876543210FEDCBA98
key() { printf '%s:-:255:22:\nfpr:::::::::%s:\n' "$1" "$2"; }
expect_key() {
    local got status=0
    got=$(printf '%s\n' "$2" | awk -F: -v want="$pin" "$key_check") || status=$?
    if [ "$got:$status" = "$3:$4" ]; then printf 'PASS: %s\n' "$1"; else
        printf 'FAIL: %s (got %s, status %s)\n' "$1" "$got" "$status" >&2
        fail=1
    fi
}
expect_key "documented key check accepts the pinned key alone" "$(key pub $pin)" MATCH 0
expect_key "documented key check rejects an extra key after the pinned one" "$(key pub $pin && key pub $other)" MISMATCH 1
expect_key "documented key check rejects an extra key before the pinned one" "$(key pub $other && key pub $pin)" MISMATCH 1
expect_key "documented key check rejects an extra secret key" "$(key pub $pin && key sec $other)" MISMATCH 1
expect_key "documented key check rejects another key" "$(key pub $other)" MISMATCH 1
expect_key "documented key check rejects an empty key file" "" MISMATCH 1
remove_row=$(grep '^| Remove |' "$ROOT/docs/getting-started.md" || true)
for col in 4 5; do
    cell=$(printf '%s' "$remove_row" | cut -d'|' -f"$col")
    if [[ $cell == *'rigforge disable`'*'stop`'* || $cell == *'rigforge.sh disable`'*'stop`'* ]]; then
        printf 'PASS: Remove column %s stops the macOS miner\n' "$col"
    else
        printf 'FAIL: Remove column %s gives macOS no disable and stop step\n' "$col" >&2
        fail=1
    fi
done
stubs='run() { echo "ran $*" >&2; [[ "$*" != $BROKEN* ]]; }
for c in curl sha256sum tar cd cp mkdir sudo brew rigforge; do eval "$c() { run $c \"\$@\"; }"; done'
expect_stop() {
    local block got
    block=$(awk -v m="$2" '/^```bash$/{f=1; b=""; next} f && /^```$/{if (index(b, m)) printf "%s", b; f=0; next} f{b = b $0 "\n"}' "$ROOT/docs/getting-started.md")
    got=$(BROKEN=$3 bash -c "$stubs"$'\n'"$block" 2>&1 || true)
    if [[ $got == *"ran $3"* && ! $got =~ $4 ]]; then printf 'PASS: %s\n' "$1"; else
        printf 'FAIL: %s\n' "$1" >&2
        fail=1
    fi
}
sum_check=$(sed -n 's/^  `\(grep .* SHA256SUMS\)`\. Unpack it only.*/\1/p' "$ROOT/docs/getting-started.md")
expect_sum() {
    local got=0 tmp
    tmp=$(mktemp -d)
    (
        cd "$tmp" || exit 9
        command -v sha256sum >/dev/null 2>&1 || sha256sum() { shasum -a 256 "$@"; }
        echo zip >rigforge-vX.Y.Z.zip && echo tar >rigforge-vX.Y.Z.tar.gz
        sha256sum $2 >SHA256SUMS && echo "$3" >rigforge-vX.Y.Z.tar.gz
        eval "${sum_check:?}"
    ) >/dev/null 2>&1 || got=1
    rm -r "$tmp"
    if [ "$got" = "$4" ]; then printf 'PASS: %s\n' "$1"; else
        printf 'FAIL: %s\n' "$1" >&2
        fail=1
    fi
}
expect_sum "the documented checksum accepts the published tarball" "rigforge-vX.Y.Z.zip rigforge-vX.Y.Z.tar.gz" tar 0
expect_sum "the documented checksum rejects a changed tarball" "rigforge-vX.Y.Z.zip rigforge-vX.Y.Z.tar.gz" changed 1
expect_sum "the documented checksum rejects a tarball that is not listed" rigforge-vX.Y.Z.zip tar 1
expect_stop "a failed backup stops the brew upgrade" 'brew upgrade rigforge' 'rigforge backup' 'ran (brew upgrade|rigforge restore|sudo)'
[ "$n" -gt 0 ] || {
    echo 'FAIL: no documented clone found; the lint would pass vacuously' >&2
    fail=1
}
exit "$fail"
