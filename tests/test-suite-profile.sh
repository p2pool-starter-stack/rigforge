#!/usr/bin/env bash
set -euo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
fail() {
    printf 'FAIL: %s\n' "$1" >&2
    exit 1
}

cat >"$WORK/fake.sh" <<'FAKE'
printf 'preamble line\n'
printf '== first section ==\n'
printf '  \033[1;32m✓\033[0m one\n'
sleep 1
printf '  \033[1;32m✓\033[0m two\n'
printf '== second section ==\n'
printf '  \033[1;32m✓\033[0m three\n'
printf 'rigforge tests: \033[1;32m3 passed\033[0m, 0 failed\n'
exit "${FAKE_RC:-0}"
FAKE

bash "$WORK/fake.sh" >"$WORK/direct.out"
python3 -I "$ROOT/tests/suite-profile.py" -- bash "$WORK/fake.sh" >"$WORK/profiled.out" 2>"$WORK/profile.err"
cmp -s "$WORK/direct.out" "$WORK/profiled.out" || fail "profiling changed the suite's output"
printf 'PASS: the profiled run prints exactly the unprofiled output\n'

grep -q '^suite-profile: .*	2	first section$' "$WORK/profile.err" || fail "first section pass count missing: $(cat "$WORK/profile.err")"
grep -q '^suite-profile: .*	1	second section$' "$WORK/profile.err" || fail "second section pass count missing"
grep -q '^suite-profile: total .* 3 sections, 3 passed$' "$WORK/profile.err" || fail "total line missing"
printf 'PASS: every section and the total are reported on stderr\n'

first=$(awk -F'\t' '/first section$/ {split($1, a, " "); print a[2]}' "$WORK/profile.err")
awk -v s="$first" 'BEGIN { exit !(s >= 0.9 && s < 5) }' || fail "first section took $first s, expected about 1"
printf 'PASS: the sleeping section carries the elapsed seconds\n'

rc=0
FAKE_RC=7 python3 -I "$ROOT/tests/suite-profile.py" -- bash "$WORK/fake.sh" >/dev/null 2>&1 || rc=$?
[ "$rc" = 7 ] || fail "exit status 7 became $rc"
printf 'PASS: the suite exit status is preserved\n'

rc=0
python3 -I "$ROOT/tests/suite-profile.py" bash "$WORK/fake.sh" >/dev/null 2>&1 || rc=$?
[ "$rc" = 2 ] || fail "a call without -- exited $rc, expected 2"
printf 'PASS: a call without the separator is a usage error\n'

printf 'suite profile selftest: all checks passed\n'
