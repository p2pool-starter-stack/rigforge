#!/usr/bin/env bash
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DRIVER="$ROOT/tests/suite-parallel.py"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
PASS=0
FAIL=0
ok() {
    PASS=$((PASS + 1))
    printf '  ok %s\n' "$1"
}
bad() {
    FAIL=$((FAIL + 1))
    printf '  FAIL %s: %s\n' "$1" "$2"
}
assert_contains() {
    case "$2" in
    *"$3"*) ok "$1" ;;
    *) bad "$1" "[$2] missing [$3]" ;;
    esac
}
assert_absent() {
    case "$2" in
    *"$3"*) bad "$1" "[$2] unexpectedly contains [$3]" ;;
    *) ok "$1" ;;
    esac
}
assert_rc() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "expected rc $3, got $2"; fi; }

mkdir -p "$T/fx/tests"
cat >"$T/fx/tests/run.sh" <<'FX'
#!/usr/bin/env bash
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); printf '  \033[1;32m✓\033[0m %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  \033[1;31m✗\033[0m %s\n' "$1"; }
SANDBOX="$(mktemp -d)"
SUITE_COMPLETE=0
trap 'rc=$?
    [ "${FAULT:-}" = leak ] || rm -rf "$SANDBOX"
    if [ "$SUITE_COMPLETE" != 1 ]; then
        echo "rigforge tests: aborted before final summary" >&2
        [ "$rc" -ne 0 ] || rc=1
    fi
    exit "$rc"' EXIT
export RIGFORGE_CONTROL_LOCK="$SANDBOX/control.lock" RIGFORGE_REVISION_KEY="$SANDBOX/revision-key"
SHARED=defined
ok "preamble assertion"
echo "== alpha =="
ok "alpha sees $SHARED"
ALPHA_VAR=set
[ "${FAULT:-}" != main-kill ] || kill -9 $$
[ "${FAULT:-}" != ports ] || printf 'ports %s %s\n' "$RIGFORGE_SUITE_PORT_BASE" "$RIGFORGE_SUITE_PORT_SPAN"
echo "== beta =="
ok "beta one"
ok "beta sees ${ALPHA_VAR:-unset}"
ok "beta two"
case "${FAULT:-}" in
kill) kill -9 $$ ;;
exit3) exit 3 ;;
hang) echo $$ >"${HANGPID:-/dev/null}"; sleep 60 ;;
silent) exit 0 ;;
stray) mkdir "$TMPDIR/stray" ;;
mask) grep "^SigBlk" /proc/self/status ;;
bad) bad "beta bad" "injected" ;;
ports) printf 'ports %s %s\n' "$RIGFORGE_SUITE_PORT_BASE" "$RIGFORGE_SUITE_PORT_SPAN" ;;
esac
echo "== gamma =="
ok "gamma"
SUITE_COMPLETE=1
printf 'rigforge tests: \033[1;32m%d passed\033[0m, ' "$PASS"
if [ "$FAIL" -gt 0 ]; then
    printf '\033[1;31m%d failed\033[0m\n' "$FAIL"
    exit 1
fi
printf '0 failed\n'
FX
printf 'main\tonly\tok "preamble assertion"\tok "preamble assertion"\nsecond\tsection\tbeta\t\nall\tshared\tALPHA_VAR=set\tALPHA_VAR=set\n' >"$T/fx/groups.tsv"

drive() { python3 -I "$DRIVER" --run-sh "$T/fx/tests/run.sh" --groups "$T/fx/groups.tsv" --root "$T/fx" "$@" >"$T/out" 2>"$T/err"; }
drive_with() {
    local rc
    export FAULT="$1"
    shift
    drive "$@"
    rc=$?
    unset FAULT
    return "$rc"
}
plain() { sed 's/\x1b\[[0-9;]*m//g' "$T/out"; }

drive
assert_rc "two workers pass on the fixture suite" "$?" 0
assert_contains "aggregate counts every assertion exactly once" "$(plain)" "rigforge tests: 6 passed, 0 failed"
assert_eq_count=$(plain | grep -c '^rigforge tests:')
assert_rc "exactly one summary line is printed" "$assert_eq_count" 1
assert_contains "the second worker ran its own section" "$(plain)" "beta two"
assert_contains "a shared line gives the second worker the first worker's setup" "$(plain)" "beta sees set"
assert_contains "per-worker timing is printed for main" "$(plain)" "suite-parallel: worker 1 (main): 3 passed, 0 failed in"
assert_contains "per-worker timing is printed for the second worker" "$(plain)" "suite-parallel: worker 2 (second): 3 passed, 0 failed in"
assert_contains "wall time is printed" "$(plain)" "suite-parallel: wall "
assert_absent "the main-only preamble assertion is not repeated" "$(plain | sed -n '/worker 2 (second) ==/,$p')" "preamble assertion"

drive_with ports
assert_contains "worker 1 gets the first port range" "$(plain)" "ports 20000 10000"
assert_contains "worker 2 gets a disjoint port range" "$(plain)" "ports 30000 10000"

if [ -r /proc/self/status ]; then
    drive_with mask
    assert_contains "workers start with no blocked signals" "$(plain)" "SigBlk:	0000000000000000"
fi

drive_with stray
assert_rc "stray suite temp files do not fail the suite" "$?" 0
assert_contains "stray temp files are reported" "$(plain)" "left 1 temporary entries of its suites behind"

drive_with kill
assert_rc "a worker killed before its summary fails the suite" "$?" 1
assert_contains "a killed worker is named with its signal" "$(cat "$T/err")" "worker 2 (second) was killed by signal 9 before its summary"
assert_contains "a killed worker aborts the summary" "$(cat "$T/err")" "rigforge tests: aborted before final summary"
assert_absent "no pass summary is printed after a kill" "$(plain)" "rigforge tests:"

HANGPID="$T/hang.pid" FAULT=hang python3 -I "$DRIVER" --run-sh "$T/fx/tests/run.sh" --groups "$T/fx/groups.tsv" --root "$T/fx" >"$T/out" 2>"$T/err" &
driver_pid=$!
sleep 2
kill -TERM "$driver_pid"
wait "$driver_pid"
assert_rc "a terminated driver exits with the signal status" "$?" 143
sleep 1
if kill -0 "$(cat "$T/hang.pid")" 2>/dev/null; then bad "a terminated driver leaves no worker running" "worker still alive"; else ok "a terminated driver leaves no worker running"; fi

drive_with main-kill
assert_rc "the main worker killed before its summary fails the suite" "$?" 1
assert_contains "the killed main worker is named" "$(cat "$T/err")" "worker 1 (main) was killed by signal 9 before its summary"

drive_with exit3
assert_rc "a worker exiting nonzero fails the suite" "$?" 1
assert_contains "a nonzero worker is named with its status" "$(cat "$T/err")" "worker 2 (second) exited 3 without a final summary line"

drive_with silent
assert_rc "a worker exiting zero without a summary fails the suite" "$?" 1
assert_contains "a silent exit is named" "$(cat "$T/err")" "worker 2 (second) exited 1 without a final summary line"

drive_with hang --timeout 3
assert_rc "a hung worker fails the suite" "$?" 1
assert_contains "a hung worker is named with the bound" "$(cat "$T/err")" "worker 2 (second) timed out after 3s without finishing"

drive_with leak
assert_rc "a leaked worker sandbox fails the suite" "$?" 1
assert_contains "the leaking worker is named" "$(cat "$T/err")" "leaked its sandbox"

drive_with bad
assert_rc "an assertion failure in a worker fails the suite" "$?" 1
assert_contains "the failure count is aggregated" "$(plain)" "rigforge tests: 6 passed, 1 failed"

printf 'main\tonly\tno such anchor line\tdone\n' >"$T/fx/bad-groups.tsv"
python3 -I "$DRIVER" --run-sh "$T/fx/tests/run.sh" --groups "$T/fx/bad-groups.tsv" --root "$T/fx" >"$T/out" 2>"$T/err"
assert_rc "a group anchor that matches nothing is refused" "$?" 2
assert_contains "the missing anchor is named" "$(cat "$T/err")" "matched 0 lines"
printf 'a\tsection\talpha\t\nb\tsection\tbeta\t\nc\tsection\tgamma\t\n' >"$T/fx/three.tsv"
python3 -I "$DRIVER" --run-sh "$T/fx/tests/run.sh" --groups "$T/fx/three.tsv" --root "$T/fx" >"$T/out" 2>"$T/err"
assert_rc "a third worker is refused" "$?" 2
printf 'second\tsection\tbeta\t\n' >"$T/fx/nomain.tsv"
python3 -I "$DRIVER" --run-sh "$T/fx/tests/run.sh" --groups "$T/fx/nomain.tsv" --root "$T/fx" >"$T/out" 2>"$T/err"
assert_rc "a preamble assertion that main does not own stops the run before any worker starts" "$?" 2
assert_absent "no worker ran for the refused groups" "$(cat "$T/out")" "suite-parallel: worker"
assert_contains "the double-counted line is named" "$(cat "$T/err")" "would also run assertion lines that main owns: ok \"preamble assertion\""
python3 -I "$DRIVER" --check --run-sh "$T/fx/tests/run.sh" --groups "$T/fx/groups.tsv" --root "$T/fx" >"$T/out" 2>"$T/err"
assert_rc "the fixture groups pass --check" "$?" 0
python3 -I "$DRIVER" --workers 3 >"$T/out" 2>"$T/err"
assert_rc "--workers above two is refused" "$?" 2

python3 -I "$DRIVER" --check >"$T/out" 2>"$T/err"
assert_rc "the committed groups resolve against tests/run.sh and every worker parses" "$?" 0
assert_contains "check reports each worker" "$(cat "$T/out")" "suite-parallel: check ok"

if [ "$FAIL" -gt 0 ]; then
    printf 'suite parallel: %d passed, %d failed\n' "$PASS" "$FAIL"
    exit 1
fi
printf 'suite parallel: %d passed, 0 failed\n' "$PASS"
