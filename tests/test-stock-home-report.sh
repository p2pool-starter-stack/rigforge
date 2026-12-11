#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
pass=0
fail() {
    printf 'FAIL: %s\n' "$1" >&2
    exit 1
}
ok() {
    printf '  ✓ %s\n' "$1"
    pass=$((pass + 1))
}

RUNNER_TEMP="$WORK/runner temp"
export RUNNER_TEMP
cat >"$WORK/harness.sh" <<'HARNESS'
set -Eeuo pipefail
TEST_DIR=$1 stage=setup setup_rc=100 apply_rc=not-run http_code=not-probed
systemctl() { echo 'systemctl status'; }
if [ "$2" = fail-read ]; then
    tail() {
        case "$3" in
        */setup.log)
            echo 'tail: setup.log read attempted' >&2
            return 1
            ;;
        esac
        command tail "$@"
    }
fi
. "$ROOT/tests/stock-home-report.sh"
if [ "$2" = pass ]; then true; else [ "$setup_rc" = 0 ]; fi
HARNESS
run_harness() {
    rc=0
    ROOT=$ROOT bash "$WORK/harness.sh" "$1" "$2" 2>"$1/stderr" || rc=$?
}
setup_line() {
    case "$1" in
    5) echo 'CMake Error at CMakeLists.txt:1 (project)' ;;
    30) echo '::error::fake mirror annotation' ;;
    50) echo "See also $RUNNER_TEMP/rigforge-home.abc/home/rigforge/data/worker/xmrig/build/CMakeFiles/CMakeError.log." ;;
    60) echo 'E: Unable to locate package cmake' ;;
    *) echo "setup line $1" ;;
    esac
}
expected_setup_line() {
    setup_line "$1" | sed "s|$WORK/runner temp|<runner-temp>|"
}

for n in $(seq 1 60); do setup_line "$n"; done >"$WORK/setup.log"
seq 1 3 | sed 's/^/apply line /' >"$WORK/apply.log"

run_harness "$WORK" fail
[ "$rc" = 1 ] || fail "a forced setup failure exited $rc, not 1"
ok "a forced setup failure exits 1"
grep -q '^stock-home failure: stage=setup line=[0-9]* setup_rc=100 ' <(head -n 1 "$WORK/stderr") || fail "the sourced ERR trap did not report the failure"
ok "sourcing the report installs the ERR trap"
token=$(sed -n '2s/^::stop-commands::\([0-9a-f]\{32\}\)$/\1/p' "$WORK/stderr")
[ -n "$token" ] || fail "the report does not stop workflow commands with a 32-hex token before the diagnostics"
{
    echo "::stop-commands::$token"
    echo 'setup.log tail:'
    for n in $(seq 21 60); do expected_setup_line "$n"; done
    echo 'setup.log diagnostic: Unable to locate package'
    echo 'setup.log diagnostic: CMake Error'
    echo 'apply.log tail:'
    seq 1 3 | sed 's/^/apply line /'
    echo "::$token::"
    echo 'systemctl status'
} >"$WORK/expected"
tail -n +2 "$WORK/stderr" | diff "$WORK/expected" - || fail "the failure report is not exactly the last 40 setup lines, the markers and the apply tail between the stop and resume tokens"
ok "a failed setup prints exactly the last 40 lines of setup.log, cause included, then the other logs"
ok "workflow commands stay stopped for the diagnostics and resume before the status"
! grep -qF "$WORK/runner temp" "$WORK/stderr" || fail "the report published a runner-temp path"
ok "a runner-temp path inside an error line is replaced by a placeholder"
! grep -qx 'CMake Error at CMakeLists.txt:1 (project)' "$WORK/stderr" || fail "the tail printed a line before line 21"
ok "a marker before the tail is still summarised while its line stays outside the tail"
first_token=$token
run_harness "$WORK" fail
token=$(sed -n '2s/^::stop-commands::\([0-9a-f]\{32\}\)$/\1/p' "$WORK/stderr")
[ -n "$token" ] && [ "$token" != "$first_token" ] || fail "the stop-commands token is not fresh per report"
ok "each report uses a fresh stop-commands token"

run_harness "$WORK" pass
[ "$rc" = 0 ] || fail "a successful run exited $rc, not 0"
[ ! -s "$WORK/stderr" ] || fail "a successful run printed diagnostics"
ok "a successful run exits 0 and stays quiet with the same logs"

run_harness "$WORK" fail-read
[ "$rc" = 1 ] || fail "a failure with an unreadable log exited $rc, not 1"
grep -qx 'tail: setup.log read attempted' "$WORK/stderr" || fail "the report did not attempt to read setup.log"
grep -qx 'apply line 3' "$WORK/stderr" || fail "a failed setup.log read suppressed the remaining diagnostics"
grep -qx "::$(sed -n '2s/^::stop-commands:://p' "$WORK/stderr")::" "$WORK/stderr" || fail "a failed setup.log read skipped the resume token"
ok "a failed log read does not suppress the later diagnostics or the resume token"

printf 'stock-home report tests: %s passed, 0 failed\n' "$pass"
