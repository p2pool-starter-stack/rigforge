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
. "$ROOT/tests/stock-home-report.sh"
systemctl() { :; }
trap 'report_failure "$LINENO"' ERR
if [ "$2" = fail ]; then [ "$setup_rc" = 0 ]; else true; fi
HARNESS
run_harness() {
    ROOT=$ROOT bash "$WORK/harness.sh" "$1" "$2" 2>"$1/stderr" || true
}

seq 1 59 | sed 's/^/setup line /' >"$WORK/setup.log"
echo 'E: Unable to locate package cmake' >>"$WORK/setup.log"
seq 1 3 | sed 's/^/apply line /' >"$WORK/apply.log"

run_harness "$WORK" fail
tail_lines=$(grep -c '^setup line ' "$WORK/stderr" || true)
[ "$tail_lines" = 39 ] || fail "expected the last 39 numbered setup lines plus the cause line, got $tail_lines"
grep -qx 'setup line 21' "$WORK/stderr" || fail "tail does not start at line 21 of 60"
grep -qx 'E: Unable to locate package cmake' "$WORK/stderr" || fail "tail lost the cause line"
! grep -qx 'setup line 20' "$WORK/stderr" || fail "tail printed more than 40 lines"
ok "a failed setup prints exactly the last 40 lines of setup.log, cause included"
grep -qx 'apply line 3' "$WORK/stderr" || fail "other diagnostic logs lost their tail"
ok "every non-empty diagnostic log prints its tail"

run_harness "$WORK" pass
[ ! -s "$WORK/stderr" ] || fail "a successful run printed diagnostics"
ok "a successful run stays quiet with the same logs"

mkdir "$WORK/unreadable"
mkdir "$WORK/unreadable/setup.log"
cp "$WORK/apply.log" "$WORK/unreadable/apply.log"
run_harness "$WORK/unreadable" fail
grep -qx 'apply line 3' "$WORK/unreadable/stderr" || fail "an unreadable log suppressed the remaining diagnostics"
ok "an unreadable log does not suppress the later diagnostics"

printf 'stock-home report tests: %s passed, 0 failed\n' "$pass"
