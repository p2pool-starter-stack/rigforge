#!/usr/bin/env bash
# shellcheck disable=SC1090,SC2016,SC2034
set -uo pipefail
SCRIPT="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/rigforge.sh}"
D=$(cd -P "$(mktemp -d)" && pwd)
trap 'rm -rf "$D"' EXIT
unset RIGFORGE_IMPL RIGFORGE_BIN RIGFORGE_HOME RIGFORGE_APPLIANCE
export NO_COLOR=1
fail=0
check() {
    if [ "$2" = "$3" ]; then echo "  ok   $1"; else
        echo "  FAIL $1: expected [$2] got [$3]"
        fail=1
    fi
}
has() {
    case "$2" in
    *"$3"*) echo "  ok   $1" ;;
    *)
        echo "  FAIL $1: missing [$3] in [$2]"
        fail=1
        ;;
    esac
}
lacks() {
    case "$2" in
    *"$3"*)
        echo "  FAIL $1: unexpected [$3] in [$2]"
        fail=1
        ;;
    *) echo "  ok   $1" ;;
    esac
}

printf '{"tor_socks5":"127.0.0.1:9050"}\n' >"$D/proxied.json"
printf '{"pools":[]}\n' >"$D/direct.json"
cat >"$D/standin" <<'X'
#!/usr/bin/env bash
echo "standin $*" >>"$STANDIN_LOG"
echo "appliance=${RIGFORGE_APPLIANCE:-unset}" >>"$STANDIN_LOG"
exit "${STANDIN_RC:-0}"
X
chmod +x "$D/standin"
export STANDIN_LOG="$D/log"

call() {
    : >"$STANDIN_LOG"
    (
        source "$SCRIPT"
        CONFIG_JSON="${CFG:-$D/proxied.json}"
        set +e
        curl() { echo "shell-curl $*"; }
        git() { echo "shell-git $*"; }
        "$@"
    ) 2>&1
    echo "rc=$?"
}
native() { RIGFORGE_TEST_OVERRIDES=1 RIGFORGE_IMPL=rust RIGFORGE_BIN="$D/standin" call "$@"; }
logged() { cat "$D/log"; }

out=$(native _fetch_curl -fsS https://example.test/)
has "rust mode with a proxy runs curl through the binary" "$(logged)" "standin fetch curl $D/proxied.json --require-proxy -fsS https://example.test/"
has "the binary's status is the fetch's status" "$out" "rc=0"
lacks "the shell's own curl is not used" "$out" "shell-curl"
has "the appliance flag defaults to 0 when the shell has none" "$(logged)" "appliance=0"
out=$(RIGFORGE_APPLIANCE=1 native _fetch_curl https://example.test/)
has "the appliance flag is handed to the binary" "$(logged)" "appliance=1"
out=$(native _fetch_git -C /x fetch origin)
has "rust mode with a proxy runs git through the binary" "$(logged)" "standin fetch git $D/proxied.json --require-proxy -C /x fetch origin"
out=$(STANDIN_RC=7 native _fetch_curl https://example.test/)
has "the binary's exit status comes back from the fetch" "$out" "rc=7"

out=$(CFG="$D/direct.json" native _fetch_curl a b)
has "with no proxy configured the shell runs curl itself" "$out" "shell-curl a b"
check "with no proxy configured the binary is not started" "" "$(logged)"
out=$(CFG="$D/direct.json" native _fetch_git fetch origin)
has "with no proxy configured the shell runs git itself" "$out" "shell-git fetch origin"
check "with no proxy configured git does not start the binary" "" "$(logged)"

out=$(RIGFORGE_TEST_OVERRIDES=1 RIGFORGE_IMPL=bash RIGFORGE_BIN="$D/standin" call _fetch_curl a)
check "bash mode never starts the binary" "" "$(logged)"
out=$(RIGFORGE_TEST_OVERRIDES=1 RIGFORGE_BIN="$D/standin" call _fetch_git fetch)
check "an unset selection never starts the binary" "" "$(logged)"

broken() { RIGFORGE_TEST_OVERRIDES=1 RIGFORGE_IMPL=rust RIGFORGE_BIN="$D/missing" call "$@"; }
out=$(broken _fetch_curl https://example.test/)
has "rust mode with no binary refuses a proxied curl" "$out" "is missing or not executable"
has "the refusal is a failure, not a fetch" "$out" "rc=1"
lacks "rust mode with no binary never falls back to the shell's curl" "$out" "shell-curl"
lacks "rust mode with no binary never falls back to curl with a proxy" "$out" "--proxy"
out=$(broken _fetch_git fetch origin)
has "rust mode with no binary refuses a proxied git" "$out" "is missing or not executable"
lacks "rust mode with no binary never falls back to the shell's git" "$out" "shell-git"
out=$(RIGFORGE_TEST_OVERRIDES=1 RIGFORGE_IMPL=bogus RIGFORGE_BIN="$D/standin" call _fetch_curl a)
has "an unknown selection refuses a proxied fetch" "$out" "Unknown RIGFORGE_IMPL value 'bogus'"
lacks "an unknown selection does not fetch" "$out" "shell-curl"

out=$(broken _tor_socks5)
has "resolving the proxy needs no binary, so Bash-only verbs keep running" "$out" "127.0.0.1:9050"
has "resolving the proxy with a broken selection succeeds" "$out" "rc=0"
out=$(RIGFORGE_TEST_OVERRIDES=1 RIGFORGE_IMPL=bogus call _tor_socks5)
has "an unknown selection does not stop proxy resolution" "$out" "rc=0"
out=$(CFG="$D/direct.json" broken _fetch_curl a)
has "an unconfigured proxy fetches without the binary even when it is missing" "$out" "shell-curl a"

[ "$fail" = 0 ] || exit 1
echo "fetch native: all checks passed"
