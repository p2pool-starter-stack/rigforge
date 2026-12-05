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

run_line() { awk '/tests\/run\.sh$/ && !found { print; found = 1 }'; }
run_recipe() { env -u MAKEFLAGS -u MFLAGS -u MAKELEVEL "$@" make --no-print-directory -n -C "$ROOT" test-suite | run_line; }
mkdir -p "$WORK/tree/tests"
ln -s "$ROOT/tests/suite-profile.py" "$WORK/tree/tests/suite-profile.py"
cp "$WORK/fake.sh" "$WORK/tree/tests/run.sh"
default_line=$(MAKEFLAGS=' -- RIGFORGE_SUITE_PROFILE=1' MAKELEVEL=1 run_recipe -u RIGFORGE_SUITE_PROFILE)
profiled_line=$(run_recipe RIGFORGE_SUITE_PROFILE=1)
[ "$default_line" = 'bash tests/run.sh' ] || fail "the default recipe is [$default_line], not the plain suite run"
(cd "$WORK/tree" && bash -c "$default_line") >"$WORK/make-default.out" 2>"$WORK/make-default.err"
cmp -s "$WORK/direct.out" "$WORK/make-default.out" || fail "the default recipe changed the output"
grep -q 'suite-profile:' "$WORK/make-default.err" && fail "the default recipe printed a profile"
printf 'PASS: make test-suite runs the plain suite without the toggle\n'

cmdline_line=$(env -u MAKEFLAGS -u MFLAGS -u MAKELEVEL -u RIGFORGE_SUITE_PROFILE make --no-print-directory -n -C "$ROOT" test-suite RIGFORGE_SUITE_PROFILE=1 | run_line)
[ "$cmdline_line" = "$profiled_line" ] || fail "make test-suite RIGFORGE_SUITE_PROFILE=1 gave [$cmdline_line], the environment form [$profiled_line]"
case "$profiled_line" in *'tests/suite-profile.py -- bash tests/run.sh') ;; *) fail "the toggled recipe is [$profiled_line]" ;; esac
(cd "$WORK/tree" && bash -c "$profiled_line") >"$WORK/make-profiled.out" 2>"$WORK/make-profiled.err"
cmp -s "$WORK/direct.out" "$WORK/make-profiled.out" || fail "the toggled recipe changed the output"
grep -q '^suite-profile: total .* 3 sections, 3 passed$' "$WORK/make-profiled.err" || fail "the toggled recipe printed no report"
rc=0
(cd "$WORK/tree" && FAKE_RC=7 bash -c "$profiled_line") >/dev/null 2>&1 || rc=$?
[ "$rc" = 7 ] || fail "the toggled recipe turned exit status 7 into $rc"
printf 'PASS: RIGFORGE_SUITE_PROFILE=1 profiles through the make recipe with the same output and exit status\n'

rc=0
python3 -I "$ROOT/tests/suite-profile.py" -- >/dev/null 2>&1 || rc=$?
[ "$rc" = 2 ] || fail "a bare separator exited $rc, expected 2"
printf 'PASS: a bare separator is a usage error\n'

for n in 1 2 3; do
    {
        printf '2026-01-01T00:00:0%d.0Z suite-profile: seconds\tpasses\tsection\n' "$n"
        printf '2026-01-01T00:00:0%d.1Z suite-profile: %d.000\t2\tfast section\n' "$n" "$n"
        printf '2026-01-01T00:00:0%d.2Z suite-profile: %d.500\t1\tslow section\n' "$n" "$((n * 10))"
        printf '2026-01-01T00:00:0%d.3Z suite-profile: total %d.500 s, 2 sections, 3 passed\n' "$n" "$((n * 10 + n))"
    } >"$WORK/run$n.log"
done
printf '2026-01-01T00:00:01.4Z suite-profile: 0.100\t0\tbell\aname\n' >>"$WORK/run1.log"
printf '2026-01-01T00:00:02.4Z suite-profile: 0.100\t0\tbell\aname\n' >>"$WORK/run2.log"
printf '2026-01-01T00:00:03.4Z suite-profile: 0.100\t0\tbell\aname\n' >>"$WORK/run3.log"
python3 -I "$ROOT/tests/suite-profile.py" --aggregate "$WORK/run1.log" "$WORK/run2.log" "$WORK/run3.log" >"$WORK/aggregate.tsv"
grep -qxF $'20.5\t30.5\tslow section' "$WORK/aggregate.tsv" || fail "slow section median/p90 wrong: $(cat "$WORK/aggregate.tsv")"
grep -qxF $'2.0\t3.0\tfast section' "$WORK/aggregate.tsv" || fail "fast section median/p90 wrong"
grep -q '^# whole-suite run.sh seconds per run: 11.5, 22.5, 33.5; median 22.5, p90 33.5$' "$WORK/aggregate.tsv" || fail "totals wrong: $(cat "$WORK/aggregate.tsv")"
grep -qxF $'0.1\t0.1\tbell\\x07name' "$WORK/aggregate.tsv" || fail "a control byte in a section label was not escaped"
printf 'PASS: --aggregate reads timestamped CI logs and reports per-section and whole-suite median and p90\n'

rc=0
python3 -I "$ROOT/tests/suite-profile.py" -- bash -c 'kill -TERM $$' >/dev/null 2>&1 || rc=$?
[ "$rc" = 143 ] || fail "a suite killed by SIGTERM exited $rc through the wrapper, expected 143 as without it"
printf 'PASS: a signal death keeps the shell exit status 128 + signal\n'

printf 'suite profile selftest: all checks passed\n'
