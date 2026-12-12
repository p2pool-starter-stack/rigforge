#!/usr/bin/env bash
set -euo pipefail

PROG=${0##*/}
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO=p2pool-starter-stack/rigforge
REPO_URL=https://github.com/$REPO
TAP=$REPO
LOCAL_TAP=local/rigforgeverify
PROXY_PORT=${PROXY_PORT:-1080}
SCRATCH=$(mktemp -d)
PROXY_PID=""
GIT_PROXY_SET=0
ARMED=0

die() {
    printf '%s: %s\n' "$PROG" "$1" >&2
    exit 1
}

ok() { printf 'ok: %s\n' "$1"; }

usage() {
    printf 'usage:\n  %s local <tag> <SHA256SUMS> <tarball>\n  %s asset <tag> [--tor]\n  %s tap <tag> [--tor]\n' "$PROG" "$PROG" "$PROG" >&2
    printf 'local renders the formula against the local tarball and installs it from a local tap.\nasset installs the rigforge.rb release asset from a local tap; tap installs from the repository tap by url.\n--tor routes every fetch through a local SOCKS5 proxy (ALL_PROXY plus a git proxy setting for the\ntap clone) and fails unless the proxy saw the install traffic and a dead proxy stops the same fetch.\n' >&2
    exit 2
}

cleanup() {
    local rc=$?
    set +e
    if [[ $ARMED -eq 1 ]] && command -v brew >/dev/null 2>&1; then
        brew uninstall --force rigforge >/dev/null 2>&1
        brew untap "$LOCAL_TAP" >/dev/null 2>&1
        brew untap "$TAP" >/dev/null 2>&1
    fi
    [[ $GIT_PROXY_SET -eq 0 ]] || git config --global --unset http.proxy
    [[ -z $PROXY_PID ]] || kill "$PROXY_PID" 2>/dev/null
    rm -rf "$SCRATCH"
    return $rc
}
trap cleanup EXIT

load_brew() {
    if ! command -v brew >/dev/null 2>&1; then
        local linuxbrew
        for linuxbrew in /home/*/.linuxbrew/bin/brew /opt/homebrew/bin/brew /usr/local/bin/brew; do
            [[ -x $linuxbrew ]] || continue
            eval "$("$linuxbrew" shellenv)"
            break
        done
    fi
    command -v brew >/dev/null 2>&1 || die 'brew is not installed'
    export HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_ANALYTICS=1 HOMEBREW_NO_INSTALL_CLEANUP=1
}

sha256_of() {
    if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1"; else shasum -a 256 "$1"; fi | awk '{ print $1 }'
}

start_proxy() {
    command -v python3 >/dev/null || die 'python3 is required for the SOCKS5 proxy'
    : >"$SCRATCH/proxy.log"
    python3 -I "$HERE/socks5-proxy.py" "$PROXY_PORT" "$SCRATCH/proxy.log" &
    PROXY_PID=$!
    local _
    for _ in 1 2 3 4 5 6 7 8 9 10; do
        (exec 3<>"/dev/tcp/127.0.0.1/$PROXY_PORT") 2>/dev/null && return 0
        sleep 0.5
    done
    die 'the SOCKS5 proxy did not start'
}

route_through_proxy() {
    start_proxy
    export ALL_PROXY="socks5h://127.0.0.1:$PROXY_PORT" all_proxy="socks5h://127.0.0.1:$PROXY_PORT"
    unset HTTP_PROXY HTTPS_PROXY http_proxy https_proxy
    git config --global http.proxy "$ALL_PROXY"
    GIT_PROXY_SET=1
    if ALL_PROXY=socks5h://127.0.0.1:1 all_proxy=socks5h://127.0.0.1:1 git -c http.proxy=socks5h://127.0.0.1:1 \
        ls-remote "$REPO_URL" HEAD >/dev/null 2>&1; then
        die 'a dead proxy did not stop a git fetch: there is a clearnet fallback'
    fi
    if ALL_PROXY=socks5h://127.0.0.1:1 all_proxy=socks5h://127.0.0.1:1 curl -fsS --max-time 15 -o /dev/null "$REPO_URL" 2>/dev/null; then
        die 'a dead proxy did not stop a curl fetch: there is a clearnet fallback'
    fi
    ok 'a dead proxy stops git and curl fetches, so there is no clearnet fallback'
}

assert_proxy_traffic() {
    grep -q 'CONNECT github.com:443' "$SCRATCH/proxy.log" || die 'the SOCKS5 proxy saw no github.com traffic'
    ok "the SOCKS5 proxy carried $(wc -l <"$SCRATCH/proxy.log" | tr -d ' ') connections"
}

install_and_check() {
    local formula_ref=$1 tag=$2 want=${2#v} prefix
    brew install "$formula_ref"
    brew test "$formula_ref"
    [[ $(rigforge --version) == "RigForge $want" ]] || die "rigforge --version is '$(rigforge --version)', wanted 'RigForge $want'"
    prefix=$(brew --prefix rigforge)
    [[ $(cat "$prefix/libexec/.rigforge-package") == brew ]] || die 'the package marker is not brew'
    ok "brew install and test passed; rigforge --version is $want"
}

uninstall_and_check() {
    brew uninstall rigforge
    if command -v rigforge >/dev/null 2>&1; then die 'rigforge is still on PATH after brew uninstall'; fi
    ok 'brew uninstall removed rigforge'
}

new_local_tap() {
    brew tap-new --no-git "$LOCAL_TAP" >/dev/null
    local dir
    dir=$(brew --repository "$LOCAL_TAP")
    mkdir -p "$dir/Formula"
    cp "$1" "$dir/Formula/rigforge.rb"
}

cmd_local() {
    [[ $# -eq 3 ]] || usage
    local tag=$1 sums=$2 tarball=$3
    [[ -f $tarball ]] || die "no such tarball: $tarball"
    bash "$HERE/build-homebrew-formula.sh" "$tag" "$sums" "$SCRATCH/formula.rb" "$tarball"
    load_brew
    ARMED=1
    local abs
    abs=$(cd "$(dirname "$tarball")" && pwd)/$(basename "$tarball")
    sed -i.bak "s|^  url \".*\"\$|  url \"file://$abs\"|" "$SCRATCH/formula.rb"
    grep -q "^  url \"file://$abs\"\$" "$SCRATCH/formula.rb" || die 'could not point the formula at the local tarball'
    [[ $(sha256_of "$tarball") == "$(sed -n 's/^  sha256 "\(.*\)"$/\1/p' "$SCRATCH/formula.rb")" ]] || die 'the formula sha256 is not the tarball sha256'
    new_local_tap "$SCRATCH/formula.rb"
    install_and_check "$LOCAL_TAP/rigforge" "$tag"
    uninstall_and_check
    printf '%s: local tap lifecycle passed for %s\n' "$PROG" "$tag"
}

fetch_asset() {
    local tag=$1
    curl -fsSL --retry 3 --max-time 120 -o "$SCRATCH/formula.rb" "$REPO_URL/releases/download/$tag/rigforge.rb"
    curl -fsSL --retry 3 --max-time 120 -o "$SCRATCH/SHA256SUMS" "$REPO_URL/releases/download/$tag/SHA256SUMS"
    bash "$HERE/build-homebrew-formula.sh" "$tag" "$SCRATCH/SHA256SUMS" "$SCRATCH/rederived.rb"
    cmp "$SCRATCH/formula.rb" "$SCRATCH/rederived.rb" || die 'the rigforge.rb release asset differs from the formula re-derived from SHA256SUMS'
}

cmd_remote() {
    local mode=$1 tag=$2 tor=${3:-}
    [[ $tag =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "tag must be a stable vX.Y.Z version: $tag"
    [[ -z $tor || $tor == --tor ]] || usage
    load_brew
    ARMED=1
    [[ -z $tor ]] || route_through_proxy
    local ref
    if [[ $mode == asset ]]; then
        fetch_asset "$tag"
        new_local_tap "$SCRATCH/formula.rb"
        ref=$LOCAL_TAP/rigforge
    else
        brew tap "$TAP" "$REPO_URL.git"
        git -C "$(brew --repository "$TAP")" fetch --quiet origin main
        git -C "$(brew --repository "$TAP")" checkout --quiet -B main origin/main
        local live
        live=$(sed -n 's/^  url ".*\/download\/\(v[0-9.]*\)\/.*"$/\1/p' "$(brew --repository "$TAP")/Formula/rigforge.rb")
        [[ $live == "$tag" ]] || die "the tap formula pins $live, not $tag"
        ref=$TAP/rigforge
    fi
    [[ -z $tor ]] || : >"$SCRATCH/proxy.log"
    install_and_check "$ref" "$tag"
    [[ -z $tor ]] || assert_proxy_traffic
    brew audit --strict --online "$ref"
    ok 'brew audit --strict --online is clean'
    uninstall_and_check
    printf '%s: %s formula lifecycle%s passed for %s\n' "$PROG" "$mode" "${tor:+ behind SOCKS5}" "$tag"
}

[[ $# -ge 1 ]] || usage
sub=$1
shift
case $sub in
local) cmd_local "$@" ;;
asset | tap)
    [[ $# -ge 1 && $# -le 2 ]] || usage
    cmd_remote "$sub" "$@"
    ;;
*) usage ;;
esac
