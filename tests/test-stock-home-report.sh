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
case "$2" in
fail-read)
    tail() {
        case "$3" in
        */setup.log)
            echo "tail: cannot open '$3' for reading: Permission denied" >&2
            return 1
            ;;
        esac
        command tail "$@"
    }
    ;;
fail-token | direct-fail-token)
    od() { return 1; }
    ;;
journal)
    sudo() { "$@"; }
    journalctl() {
        case " $* " in
        *" --no-hostname "*) echo 'Dec 11 10:00:00 python3[123]: PermissionError: [Errno 13] Permission denied: sister entrypoint' ;;
        *) echo 'Dec 11 10:00:00 fixture-runner-host python3[123]: PermissionError: [Errno 13] Permission denied: sister entrypoint' ;;
        esac
    }
    ;;
esac
. "$ROOT/tests/stock-home-report.sh"
case "$2" in
pass) true ;;
direct-fail-token) report_failure 99 ;;
redirected)
    broken_cli() { false; }
    broken_cli >"$TEST_DIR/control-enable.log" 2>&1
    ;;
journal)
    capture_journal
    grep -q 'Permission denied' "$TEST_DIR/journal.log"
    grep -q 'api-server.py' "$TEST_DIR/journal.log"
    ;;
*) [ "$setup_rc" = 0 ] ;;
esac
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
    case "$1" in
    50) echo 'See also <runner-temp>/rigforge-home.abc/home/rigforge/data/worker/xmrig/build/CMakeFiles/CMakeError.log.' ;;
    *) setup_line "$1" ;;
    esac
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
grep -qx 'setup.log tail unreadable' "$WORK/stderr" || fail "the report did not name the unreadable setup.log"
! grep -qF "$WORK" "$WORK/stderr" || fail "a read error published the log's absolute path"
grep -qx 'apply line 3' "$WORK/stderr" || fail "a failed setup.log read suppressed the remaining diagnostics"
grep -qx "::$(sed -n '2s/^::stop-commands:://p' "$WORK/stderr")::" "$WORK/stderr" || fail "a failed setup.log read skipped the resume token"
ok "a failed log read names only the log and does not suppress the later diagnostics or the resume token"

withheld_expected() {
    {
        echo 'diagnostic log tails withheld: no workflow-command token'
        echo 'setup.log diagnostic: Unable to locate package'
        echo 'setup.log diagnostic: CMake Error'
        echo 'systemctl status'
    } >"$WORK/expected"
}
withheld_expected
run_harness "$WORK" fail-token
[ "$rc" = 1 ] || fail "a setup failure with no token exited $rc, not 1"
grep -q '^stock-home failure: stage=setup line=[0-9]* setup_rc=100 ' <(head -n 1 "$WORK/stderr") || fail "a token failure dropped the failure header"
tail -n +2 "$WORK/stderr" | diff "$WORK/expected" - || fail "a token failure did not withhold the tails while keeping the markers and status"
ok "a token failure on the ERR trap keeps the exit status, markers and status and withholds the tails"
run_harness "$WORK" direct-fail-token
grep -q '^stock-home failure: stage=setup line=99 ' <(head -n 1 "$WORK/stderr") || fail "a direct call with no token dropped the failure header"
tail -n +2 "$WORK/stderr" | diff "$WORK/expected" - || fail "a direct call with no token replayed log text without a delimiter"
ok "a token failure on a direct call withholds the tails and keeps the markers and status"

mkdir "$WORK/journal"
run_harness "$WORK/journal" journal
[ "$rc" = 1 ] || fail "a failed journal assertion exited $rc, not 1"
grep -qx 'Dec 11 10:00:00 python3\[123\]: PermissionError: \[Errno 13\] Permission denied: sister entrypoint' "$WORK/journal/stderr" || fail "the journal diagnostic message is missing from the report"
! grep -qF 'fixture-runner-host' "$WORK/journal/stderr" || fail "the report published the journal hostname"
grep -qx 'journal.log diagnostic: Permission denied' "$WORK/journal/stderr" || fail "the journal marker summary is missing"
ok "a failed historical journal assertion reports the message without the hostname"

mkdir "$WORK/redirected"
run_harness "$WORK/redirected" redirected
[ "$rc" = 1 ] || fail "a command failing inside a log redirection exited $rc, not 1"
grep -q '^stock-home failure: stage=setup line=[0-9]* ' "$WORK/redirected/stderr" || fail "a command failing inside a log redirection sent the report to that log instead of the job"
ok "a command failing inside a log redirection still reports to the job"

printf 'stock-home report tests: %s passed, 0 failed\n' "$pass"
