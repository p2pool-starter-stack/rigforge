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

cat >"$WORK/harness.sh" <<'HARNESS'
set -Eeuo pipefail
TEST_DIR=$1 stage=setup setup_rc=100 apply_rc=not-run http_code=not-probed
systemctl() { :; }
. "$ROOT/tests/stock-home-report.sh"
if [ "$2" = fail ]; then [ "$setup_rc" = 0 ]; else true; fi
HARNESS
run_harness() {
    rc=0
    ROOT=$ROOT bash "$WORK/harness.sh" "$1" "$2" 2>"$1/stderr" || rc=$?
}

seq 1 59 | sed 's/^/setup line /' >"$WORK/setup.log"
echo 'E: Unable to locate package cmake' >>"$WORK/setup.log"
seq 1 3 | sed 's/^/apply line /' >"$WORK/apply.log"
{
    echo 'setup.log tail:'
    seq 21 59 | sed 's/^/setup line /'
    echo 'E: Unable to locate package cmake'
    echo 'setup.log diagnostic: Unable to locate package'
    echo 'apply.log tail:'
    seq 1 3 | sed 's/^/apply line /'
} >"$WORK/expected"

run_harness "$WORK" fail
[ "$rc" = 1 ] || fail "a forced setup failure exited $rc, not 1"
ok "a forced setup failure exits 1"
grep -q '^stock-home failure: stage=setup line=[0-9]* setup_rc=100 ' <(head -n 1 "$WORK/stderr") || fail "the sourced ERR trap did not report the failure"
ok "sourcing the report installs the ERR trap"
tail -n +2 "$WORK/stderr" | diff "$WORK/expected" - || fail "the failure report is not exactly the last 40 setup lines, the cause marker and the apply tail"
ok "a failed setup prints exactly the last 40 lines of setup.log, cause included, then the other logs"

run_harness "$WORK" pass
[ "$rc" = 0 ] || fail "a successful run exited $rc, not 0"
[ ! -s "$WORK/stderr" ] || fail "a successful run printed diagnostics"
ok "a successful run exits 0 and stays quiet with the same logs"

mkdir "$WORK/unreadable"
mkdir "$WORK/unreadable/setup.log"
cp "$WORK/apply.log" "$WORK/unreadable/apply.log"
run_harness "$WORK/unreadable" fail
[ "$rc" = 1 ] || fail "a failure with an unreadable log exited $rc, not 1"
grep -qx 'apply line 3' "$WORK/unreadable/stderr" || fail "an unreadable log suppressed the remaining diagnostics"
ok "an unreadable log does not suppress the later diagnostics"

printf 'stock-home report tests: %s passed, 0 failed\n' "$pass"
