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

printf '{"tor_socks5":"127.0.0.1:9050"}\n' >"$D/config.json"
cat >"$D/standin" <<'X'
#!/usr/bin/env bash
echo "standin $*" >>"$STANDIN_LOG"
echo "appliance=${RIGFORGE_APPLIANCE:-unset}" >>"$STANDIN_LOG"
if [ "$2" = proxy ]; then
    [ -n "${STANDIN_PROXY_EMPTY:-}" ] || echo "10.0.0.1:1080"
    exit "${STANDIN_PROXY_RC:-0}"
fi
exit "${STANDIN_RC:-0}"
X
chmod +x "$D/standin"
export STANDIN_LOG="$D/log"

call() {
    : >"$STANDIN_LOG"
    (
        source "$SCRIPT"
        CONFIG_JSON="${CFG:-$D/config.json}"
        set +e
        "$@"
    ) 2>&1
    echo "rc=$?"
}
native() { RIGFORGE_TEST_OVERRIDES=1 RIGFORGE_IMPL=rust RIGFORGE_BIN="$D/standin" call "$@"; }

out=$(native _tor_socks5)
has "rust mode asks the binary for the proxy" "$(cat "$D/log")" "standin fetch proxy $D/config.json"
has "rust mode returns the binary's answer" "$out" "10.0.0.1:1080"
has "the appliance flag defaults to 0 when the shell has none" "$(cat "$D/log")" "appliance=0"
out=$(RIGFORGE_APPLIANCE=1 native _tor_socks5)
has "the appliance flag is handed to the binary" "$(cat "$D/log")" "appliance=1"

out=$(native _fetch_curl -fsS https://example.test/)
has "rust mode runs curl through the binary with the caller's arguments" "$(cat "$D/log")" "standin fetch curl $D/config.json -fsS https://example.test/"
out=$(native _fetch_git -C /x fetch origin)
has "rust mode runs git through the binary with the caller's arguments" "$(cat "$D/log")" "standin fetch git $D/config.json -C /x fetch origin"
out=$(STANDIN_RC=7 native _fetch_curl https://example.test/)
has "the binary's exit status comes back from the fetch" "$out" "rc=7"
out=$(STANDIN_PROXY_RC=1 native _tor_socks5)
has "a proxy refusal from the binary is a refusal, not a direct fetch" "$out" "rc=1"

out=$(STANDIN_PROXY_EMPTY=1 native _fetch_curl https://example.test/)
has "with no proxy configured the shell runs curl itself" "$(STANDIN_PROXY_EMPTY=1 RIGFORGE_TEST_OVERRIDES=1 RIGFORGE_IMPL=rust RIGFORGE_BIN="$D/standin" bash -c 'source "$1"; CONFIG_JSON="$2"; curl() { echo shell-curl "$@"; }; _fetch_curl a b' _ "$SCRIPT" "$D/config.json")" "shell-curl a b"
case "$(cat "$D/log")" in
*"fetch curl"*)
    echo "  FAIL with no proxy configured the binary is not asked to fetch"
    fail=1
    ;;
*) echo "  ok   with no proxy configured the binary is not asked to fetch" ;;
esac

out=$(native _tor_apt_proxy_opts)
has "apt options are built from the binary's proxy" "$out" "Acquire::http::Proxy=socks5h://10.0.0.1:1080"
out=$(native _tor_dnf_proxy_opt)
has "dnf option is built from the binary's proxy" "$out" "--setopt=proxy=socks5h://10.0.0.1:1080"

: >"$D/log"
out=$(RIGFORGE_TEST_OVERRIDES=1 RIGFORGE_IMPL=bash RIGFORGE_BIN="$D/standin" call _tor_socks5)
check "bash mode never starts the binary" "" "$(cat "$D/log")"
has "bash mode resolves the proxy itself" "$out" "127.0.0.1:9050"
out=$(RIGFORGE_TEST_OVERRIDES=1 RIGFORGE_BIN="$D/standin" call _tor_socks5)
check "an unset selection never starts the binary" "" "$(cat "$D/log")"

out=$(RIGFORGE_TEST_OVERRIDES=1 RIGFORGE_IMPL=rust RIGFORGE_BIN="$D/missing" call _tor_socks5)
has "rust mode with no binary is an error" "$out" "is missing or not executable"
has "rust mode with no binary does not fall back to the shell proxy" "$out" "rc=1"
out=$(RIGFORGE_TEST_OVERRIDES=1 RIGFORGE_IMPL=rust RIGFORGE_BIN="$D/missing" call _fetch_curl https://example.test/)
has "rust mode with no binary never fetches" "$out" "rc=1"
out=$(RIGFORGE_TEST_OVERRIDES=1 RIGFORGE_IMPL=bogus RIGFORGE_BIN="$D/standin" call _tor_socks5)
has "an unknown selection is an error for the fetch layer too" "$out" "Unknown RIGFORGE_IMPL value 'bogus'"

: >"$D/log"
out=$(RIGFORGE_TEST_OVERRIDES=1 RIGFORGE_IMPL=rust RIGFORGE_BIN="$D/standin" CFG="$D/absent.json" call _tor_socks5)
has "an absent config means no proxy without starting the binary" "$out" "rc=0"
check "an absent config does not start the binary" "" "$(cat "$D/log")"

broken() { RIGFORGE_TEST_OVERRIDES=1 RIGFORGE_IMPL=rust RIGFORGE_BIN="$D/missing" call "$@"; }
out=$(broken _fetch_preflight -C "$D")
has "preflight names the unusable selection, not an invalid config" "$(
    export RIGFORGE_TEST_OVERRIDES=1 RIGFORGE_IMPL=rust RIGFORGE_BIN="$D/missing"
    source "$SCRIPT"
    CONFIG_JSON="$D/config.json"
    set +e
    _fetch_preflight -C "$D"
    echo "$FETCH_PREFLIGHT_REASON"
)" "is missing or not executable"
has "preflight refuses without a usable selection" "$out" "rc=1"
out=$(RIGFORGE_TEST_OVERRIDES=1 RIGFORGE_IMPL=rust RIGFORGE_BIN="$D/missing" call _doctor_tor_socks5)
has "doctor warns that fetches refuse to run, naming the binary" "$out" "is missing or not executable"
out=$(broken _tor_staged_donation_conflict '{"DONATION":5}')
has "a staged change is rejected while the selection is unusable" "$out" "rejected rigforge-impl-selection-unusable"
has "the rejection is a conflict (status 0)" "$out" "rc=0"
out=$(broken _detect_pkg_manager)
has "installing packages stops while the selection is unusable" "$out" "is missing or not executable"
has "installing packages stops with a failure status" "$out" "rc=1"
out=$(RIGFORGE_TEST_OVERRIDES=1 RIGFORGE_IMPL=rust RIGFORGE_BIN="$D/standin" call _detect_pkg_manager)
has "a usable selection lets package detection run" "$out" "rc=0"
printf '{"tor_socks5":"bad host:1"}\n' >"$D/bad.json"
out=$(STANDIN_PROXY_RC=1 CFG="$D/bad.json" native _tor_socks5)
has "a refusal from the binary ends the shell as the shell's own error does" "$out" "rc=1"

[ "$fail" = 0 ] || exit 1
echo "fetch native: all checks passed"
