#!/usr/bin/env bash
set -euo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
TOOL="$ROOT/tests/suite-manifest.py"
fail() {
    printf 'FAIL: %s\n' "$1" >&2
    exit 1
}
manifest() { python3 -I "$TOOL" "$@"; }
unset EXTRA

{
    printf 'PASS=0\nFAIL=0\n'
    sed -n '/^ok() {/,/^}/p;/^bad() {/,/^}/p' "$ROOT/tests/run.sh"
    cat <<'LIB'
section() { printf '== %s ==\n' "$1"; }
LIB
    printf 'finish() {\n'
    awk '/^printf .rigforge tests:/ {s=1} s' "$ROOT/tests/run.sh"
    printf '}\n'
} >"$WORK/lib.sh"
[ "$(grep -c '^ok()\|^bad()' "$WORK/lib.sh")" = 2 ] || fail "run.sh no longer defines ok and bad as the manifest reader expects"

group_a() {
    section "config-gen: macOS overrides"
    ok "macos: huge-pages off"
    ok "macos: asm on"
    section "config-gen: AMD EPYC (server)"
    ok "epyc: rx auto"
}
group_b() {
    section "unit: parse_config"
    ok "pool url used verbatim"
    ok "pool url used verbatim"
    echo "  SKIP: python3 not present (kcov container)"
}
group_c() {
    section "black-box: command surface"
    ok "status works on Linux"
}

fixture_for() {
    {
        printf 'source %q\n' "$WORK/lib.sh"
        for g in "$@"; do declare -f "$g"; done
        printf '%s\n' "$@"
        [ -z "${EXTRA:-}" ] || printf '%s\n' "$EXTRA"
        printf 'finish\n'
    } >"$WORK/fixture.sh"
}
run_manifest() {
    local out="$1"
    shift
    fixture_for "$@"
    manifest run "$out" -- bash "$WORK/fixture.sh" >"$WORK/stdout" 2>"$WORK/stderr"
}

run_manifest "$WORK/serial.m" group_a group_b group_c
grep -q '^pass	macos: huge-pages off$' "$WORK/serial.m" || fail "a pass row is missing"
grep -q '^section	config-gen: AMD EPYC (server)$' "$WORK/serial.m" || fail "a section row is missing"
grep -q '^skip	python3 not present (kcov container)	unit: parse_config$' "$WORK/serial.m" || fail "the explicit skip row is missing"
grep -q '^platform	macos	2$' "$WORK/serial.m" || fail "the macOS variant count is missing"
grep -q '^platform	epyc	1$' "$WORK/serial.m" || fail "the EPYC variant count is missing"
grep -q '^summary	6	0$' "$WORK/serial.m" || fail "the summary row is missing"
[ "$(grep -c '^pass	pool url used verbatim$' "$WORK/serial.m")" = 2 ] || fail "a repeated assertion name was collapsed"
printf 'PASS: one run emits sections, every assertion in order, skips, platform variants and the summary\n'

fixture_for group_a group_b group_c
bash "$WORK/fixture.sh" >"$WORK/direct.out"
manifest run "$WORK/again.m" -- bash "$WORK/fixture.sh" >"$WORK/wrapped.out"
cmp -s "$WORK/direct.out" "$WORK/wrapped.out" || fail "the emitter changed the suite's output"
cmp -s "$WORK/serial.m" "$WORK/again.m" || fail "two runs of the same suite gave different manifests"
printf 'PASS: the emitter passes the output through and is deterministic\n'

child() {
    local name="$1"
    shift
    run_manifest "$WORK/child-$name.m" "$@"
}
child a group_a
child b group_b
child c group_c
manifest merge "$WORK/child-a.m" "$WORK/child-b.m" "$WORK/child-c.m" >"$WORK/isolated.m"
manifest compare "$WORK/serial.m" "$WORK/isolated.m" >"$WORK/compare.out" 2>&1 || fail "equal manifests were refused: $(cat "$WORK/compare.out")"
grep -q 'identical' "$WORK/compare.out" || fail "no confirmation printed"
printf 'PASS: merged isolated children equal the serial manifest\n'

expect_refusal() {
    local label="$1" pattern="$2"
    shift 2
    local rc=0
    "$@" >"$WORK/refused.out" 2>&1 || rc=$?
    [ "$rc" = 1 ] || fail "$label: exit $rc, expected 1: $(cat "$WORK/refused.out")"
    grep -q -- "$pattern" "$WORK/refused.out" || fail "$label: diagnostic lacks [$pattern]: $(cat "$WORK/refused.out")"
    printf 'PASS: %s\n' "$label"
}

group_b_failing() {
    section "unit: parse_config"
    ok "pool url used verbatim"
    bad "pool url used verbatim" "expected [x], got [y]"
}
rc=0
run_manifest "$WORK/child-bfail.m" group_b_failing || rc=$?
[ "$rc" = 1 ] || fail "the failing child exited $rc"
expect_refusal "a child with a failed assertion fails the aggregate" "child-bfail.m: .*1 failed assertion.*pool url used verbatim" \
    manifest merge "$WORK/child-a.m" "$WORK/child-bfail.m" "$WORK/child-c.m"

EXTRA='kill -9 $$' run_manifest "$WORK/child-killed.m" group_b || rc=$?
grep -q '^exit	137$' "$WORK/child-killed.m" || fail "a killed child did not record its exit status: $(cat "$WORK/child-killed.m")"
expect_refusal "a child killed before its summary fails the aggregate" "child-killed.m: .*died before its summary.*exit 137" \
    manifest merge "$WORK/child-a.m" "$WORK/child-killed.m" "$WORK/child-c.m"

awk -F'\t' '$1 != "exit" && $1 != "summary" && $1 != "count" && $1 != "end" && NR > 1 {print} NR == 1 {print}' "$WORK/child-b.m" >"$WORK/child-nosummary.m"
printf 'end\t%s\n' "$(wc -l <"$WORK/child-nosummary.m" | tr -d ' ')" >>"$WORK/child-nosummary.m"
expect_refusal "a manifest without its exit and summary rows fails the aggregate" "died before its summary" \
    manifest merge "$WORK/child-a.m" "$WORK/child-nosummary.m"

head -n 4 "$WORK/child-b.m" >"$WORK/child-trunc.m"
expect_refusal "a truncated manifest fails the aggregate" "child-trunc.m: manifest is truncated" \
    manifest merge "$WORK/child-a.m" "$WORK/child-trunc.m"
expect_refusal "a truncated manifest fails the comparison" "isolated: manifest is truncated" \
    manifest compare "$WORK/serial.m" "$WORK/child-trunc.m"
expect_refusal "an absent manifest fails the aggregate" "child-missing.m: manifest is absent" \
    manifest merge "$WORK/child-a.m" "$WORK/child-missing.m"
expect_refusal "an absent manifest fails the comparison" "isolated: manifest is absent" \
    manifest compare "$WORK/serial.m" "$WORK/child-missing.m"
: >"$WORK/empty.m"
expect_refusal "an empty manifest fails the comparison" "isolated: manifest is empty" \
    manifest compare "$WORK/serial.m" "$WORK/empty.m"
rc=0
manifest merge >/dev/null 2>&1 || rc=$?
[ "$rc" = 2 ] || fail "an aggregate of no children exited $rc, expected 2"
printf 'PASS: an aggregate of no children is refused\n'
expect_refusal "a failed serial run fails the comparison" "serial: .*1 failed assertion" \
    manifest compare "$WORK/child-bfail.m" "$WORK/serial.m"

manifest merge "$WORK/child-a.m" "$WORK/child-c.m" >"$WORK/lost-b.m"
expect_refusal "a lost child shows as missing rows" "missing in isolated: pass pool url used verbatim" \
    manifest compare "$WORK/serial.m" "$WORK/lost-b.m"

manifest merge "$WORK/child-a.m" "$WORK/child-c.m" "$WORK/child-b.m" >"$WORK/reordered.m"
expect_refusal "reordered rows fail" "reordered" manifest compare "$WORK/serial.m" "$WORK/reordered.m"

group_b_once() {
    section "unit: parse_config"
    ok "pool url used verbatim"
    echo "  SKIP: python3 not present (kcov container)"
}
group_b_extra() {
    section "unit: parse_config"
    ok "pool url used verbatim"
    echo "  SKIP: python3 not present (kcov container)"
    ok "an extra assertion"
}
printf '# rigforge-suite-manifest 1\npass\tx\nbroken\nend\t4\n' >"$WORK/malformed.m"
expect_refusal "a malformed manifest row is named, not a traceback" "isolated: manifest has a malformed row" \
    manifest compare "$WORK/serial.m" "$WORK/malformed.m"
group_b_dup() {
    section "unit: parse_config"
    ok "pool url used verbatim"
    ok "pool url used verbatim"
    echo "  SKIP: python3 not present (kcov container)"
    echo "  SKIP: python3 not present (kcov container)"
}
run_manifest "$WORK/child-bdup.m" group_b_dup
manifest merge "$WORK/child-a.m" "$WORK/child-bdup.m" "$WORK/child-c.m" >"$WORK/dupskip.m"
expect_refusal "a duplicated skip fails" "skip differs without an allowed reason: python3 not present .kcov container. in section unit: parse_config (1 -> 2)" \
    manifest compare "$WORK/serial.m" "$WORK/dupskip.m"
run_manifest "$WORK/child-b1.m" group_b_once
run_manifest "$WORK/child-b3.m" group_b_extra
manifest merge "$WORK/child-a.m" "$WORK/child-b1.m" "$WORK/child-c.m" >"$WORK/count.m"
expect_refusal "a changed repeat count fails" "count changed 2 -> 1: pass pool url used verbatim" \
    manifest compare "$WORK/serial.m" "$WORK/count.m"
manifest merge "$WORK/child-a.m" "$WORK/child-b3.m" "$WORK/child-c.m" >"$WORK/added.m"
expect_refusal "an added assertion fails" "added in isolated: pass an extra assertion" \
    manifest compare "$WORK/serial.m" "$WORK/added.m"

group_b_noskip() {
    section "unit: parse_config"
    ok "pool url used verbatim"
    ok "pool url used verbatim"
}
run_manifest "$WORK/child-bns.m" group_b_noskip
manifest merge "$WORK/child-a.m" "$WORK/child-bns.m" "$WORK/child-c.m" >"$WORK/noskip.m"
expect_refusal "a dropped skip fails without an allowance" "skip differs without an allowed reason: python3 not present" \
    manifest compare "$WORK/serial.m" "$WORK/noskip.m"
manifest compare "$WORK/serial.m" "$WORK/noskip.m" --allow-skip '^python3 not present' >/dev/null 2>&1 || fail "an allowed skip difference was refused"
printf 'PASS: a skip difference passes only under an explicit allowance\n'

rc=0
EXTRA='echo "  SKIP:"' run_manifest "$WORK/x.m" group_c || rc=$?
[ "$rc" = 1 ] || fail "a SKIP without a reason exited $rc"
grep -q 'SKIP line without a reason' "$WORK/stderr" || fail "the reasonless SKIP was not named"
printf 'PASS: a SKIP line without a reason is refused\n'

printf '<classes><class name="a" filename="rigforge.sh"/><class name="b" filename="util/randomx.sh"/></classes>\n' >"$WORK/cobertura-a.xml"
printf '<classes><class name="a" filename="rigforge.sh"/></classes>\n' >"$WORK/cobertura-b.xml"
fixture_for group_c
manifest run "$WORK/cov-a.m" --covered "$WORK/cobertura-a.xml" -- bash "$WORK/fixture.sh" >/dev/null
manifest run "$WORK/cov-b.m" --covered "$WORK/cobertura-b.xml" -- bash "$WORK/fixture.sh" >/dev/null
grep -q '^covered	util/randomx.sh$' "$WORK/cov-a.m" || fail "the covered-file rows are missing"
expect_refusal "a changed covered-file list fails" "covered files differ: \['util/randomx.sh'\]" \
    manifest compare "$WORK/cov-a.m" "$WORK/cov-b.m"
rc=0
manifest run "$WORK/cov-c.m" --covered "$WORK/absent.xml" -- bash "$WORK/fixture.sh" >/dev/null 2>"$WORK/stderr" || rc=$?
[ "$rc" = 1 ] || fail "an unreadable coverage report exited $rc"
grep -q 'cannot be read' "$WORK/stderr" || fail "an unreadable coverage report was not named"
printf 'PASS: covered files are compared and an unreadable report is refused\n'

group_nested() {
    section "black-box: nested suite"
    ok "own assertion"
    bash -c 'printf "  \033[1;32m✓\033[0m nested suite assertion\n"'
}
run_manifest "$WORK/nested.m" group_nested
grep -q '^pass	nested suite assertion$' "$WORK/nested.m" || fail "a nested suite tick is missing"
grep -q '^summary	1	0$' "$WORK/nested.m" || fail "the nested run's own summary changed"
manifest compare "$WORK/nested.m" "$WORK/nested.m" >/dev/null 2>&1 || fail "a run with a nested suite cannot settle"
printf 'PASS: nested suite ticks beyond the suite counter do not fail a real-shaped run\n'

fixture_for group_a
manifest run "$WORK/cov-one.m" --covered "$WORK/cobertura-a.xml" -- bash "$WORK/fixture.sh" >/dev/null
fixture_for group_c
manifest run "$WORK/cov-two.m" --covered "$WORK/cobertura-a.xml" -- bash "$WORK/fixture.sh" >/dev/null
fixture_for group_a group_c
manifest run "$WORK/cov-serial.m" --covered "$WORK/cobertura-a.xml" -- bash "$WORK/fixture.sh" >/dev/null
manifest merge "$WORK/cov-one.m" "$WORK/cov-two.m" >"$WORK/cov-merged.m"
manifest compare "$WORK/cov-serial.m" "$WORK/cov-merged.m" >/dev/null 2>&1 || fail "children sharing covered files fail the comparison"
printf 'PASS: children that cover the same files merge to the serial covered set\n'

group_skip_early() {
    section "unit: one"
    ok "first"
    echo "  SKIP: needs python3"
    section "unit: two"
    ok "second"
}
group_skip_late() {
    section "unit: one"
    ok "first"
    section "unit: two"
    ok "second"
    echo "  SKIP: needs python3"
}
run_manifest "$WORK/skip-early.m" group_skip_early
run_manifest "$WORK/skip-late.m" group_skip_late
expect_refusal "a skip that moves to another section fails" "skip differs without an allowed reason: needs python3 in section unit: one (1 -> 0)" \
    manifest compare "$WORK/skip-early.m" "$WORK/skip-late.m"

awk -F'\t' 'NR == 1 {print; next} $1 == "exit" {print "fail\tsmuggled"} $1 != "end" {print}' "$WORK/child-a.m" >"$WORK/smuggled.m"
printf 'end\t%s\n' "$(($(wc -l <"$WORK/smuggled.m")))" >>"$WORK/smuggled.m"
expect_refusal "a fail row under a zero count is caught" "smuggled.m: the count row says" \
    manifest merge "$WORK/smuggled.m"

mkdir -p "$WORK/fx/tests"
cat >"$WORK/fx/tests/run.sh" <<'FX'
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
    rm -rf "$SANDBOX"
    if [ "$SUITE_COMPLETE" != 1 ]; then
        echo "rigforge tests: aborted before final summary" >&2
        [ "$rc" -ne 0 ] || rc=1
    fi
    exit "$rc"' EXIT
SHARED=defined
ok "preamble assertion"
echo "== alpha =="
ok "alpha sees $SHARED"
ALPHA_VAR=set
echo "== beta =="
ok "beta one"
case "${FAULT:-}" in
kill) kill -9 $$ ;;
bad) bad "beta bad" ;;
esac
echo "  SKIP: beta extra needs python3"
bash -c 'printf "  \033[1;32m✓\033[0m nested beta tick\n"'
ok "beta sees ${ALPHA_VAR:-unset}"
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
printf 'main\tonly\tok "preamble assertion"\tok "preamble assertion"\nsecond\tsection\tbeta\t\nall\tshared\tALPHA_VAR=set\tALPHA_VAR=set\n' >"$WORK/fx/groups.tsv"
manifest run "$WORK/fx-serial.m" -- bash "$WORK/fx/tests/run.sh" >/dev/null
manifest run "$WORK/fx-isolated.m" -- python3 -I "$ROOT/tests/suite-parallel.py" --run-sh "$WORK/fx/tests/run.sh" --groups "$WORK/fx/groups.tsv" --root "$WORK/fx" >/dev/null 2>&1
grep -q '^section	suite-parallel: worker 2 (second)$' "$WORK/fx-isolated.m" || fail "the isolated driver's worker banner is not in its manifest"
manifest compare "$WORK/fx-serial.m" "$WORK/fx-isolated.m" --grouped >"$WORK/grouped.out" 2>&1 || fail "the real driver's isolated run differs from serial: $(cat "$WORK/grouped.out")"
printf 'PASS: the real isolated driver and the serial run have identical grouped manifests\n'
expect_refusal "an ungrouped comparison sees the worker order and banners" "suite-parallel: worker" \
    manifest compare "$WORK/fx-serial.m" "$WORK/fx-isolated.m"
driver_run() { manifest run "$1" -- python3 -I "$ROOT/tests/suite-parallel.py" --run-sh "$WORK/fx/tests/run.sh" --groups "$WORK/fx/groups.tsv" --root "$WORK/fx" >/dev/null 2>&1; }
rc=0
export FAULT=kill
driver_run "$WORK/fx-killed.m" || rc=$?
unset FAULT
[ "$rc" != 0 ] || fail "the isolated driver passed with a killed worker"
expect_refusal "a killed isolated worker fails the comparison" "isolated: the child died before its summary" \
    manifest compare "$WORK/fx-serial.m" "$WORK/fx-killed.m" --grouped
rc=0
export FAULT=bad
driver_run "$WORK/fx-bad.m" || rc=$?
unset FAULT
[ "$rc" != 0 ] || fail "the isolated driver passed with a failed assertion"
expect_refusal "a failed assertion in an isolated worker fails the comparison" "isolated: 1 failed assertion.*beta bad" \
    manifest compare "$WORK/fx-serial.m" "$WORK/fx-bad.m" --grouped

awk -F'\t' '$1 == "pass" && $2 == "gamma" {next} {print}' "$WORK/fx-isolated.m" | grep -v '^end	' >"$WORK/fx-lost.m"
printf 'end\t%s\n' "$(($(wc -l <"$WORK/fx-lost.m")))" >>"$WORK/fx-lost.m"
sed -i.bak 's/^count	6	0$/count	5	0/' "$WORK/fx-lost.m"
expect_refusal "a lost assertion in the isolated run names its section" "missing in isolated in section gamma: pass gamma" \
    manifest compare "$WORK/fx-serial.m" "$WORK/fx-lost.m" --grouped
awk -F'\t' '$1 == "pass" && $2 == "beta one" {print "pass\tbeta two"; next} {print}' "$WORK/fx-isolated.m" >"$WORK/fx-swapped.m"
expect_refusal "a changed assertion in the isolated run fails" "added in isolated in section beta: pass beta two" \
    manifest compare "$WORK/fx-serial.m" "$WORK/fx-swapped.m" --grouped

group_two_forward() {
    section "unit: one"
    ok "first"
    echo "  SKIP: needs one"
    section "unit: two"
    ok "second"
    echo "  SKIP: needs two"
}
group_two_swapped() {
    section "unit: two"
    ok "second"
    echo "  SKIP: needs two"
    section "unit: one"
    ok "first"
    echo "  SKIP: needs one"
}
run_manifest "$WORK/two-forward.m" group_two_forward
run_manifest "$WORK/two-swapped.m" group_two_swapped
manifest compare "$WORK/two-forward.m" "$WORK/two-swapped.m" --grouped >/dev/null 2>&1 || fail "section order with its skips is not free in the grouped comparison"
expect_refusal "section order is not free in the flat comparison" "reordered" manifest compare "$WORK/two-forward.m" "$WORK/two-swapped.m"
printf 'PASS: the grouped comparison ignores section order but keeps every skip\n'

awk -F'\t' -v OFS='\t' '$1 == "pass" {$1 = "fial"} {print}' "$WORK/child-a.m" >"$WORK/unknown-kind.m"
expect_refusal "a row of an unknown kind is refused" "unknown-kind.m: manifest has a malformed row" \
    manifest merge "$WORK/unknown-kind.m"
expect_refusal "covered files can be required of both manifests" "covered files are required but both manifests have no covered rows" \
    manifest compare "$WORK/serial.m" "$WORK/serial.m" --require-covered
manifest compare "$WORK/cov-a.m" "$WORK/cov-a.m" --require-covered >/dev/null 2>&1 || fail "--require-covered refused manifests that have covered rows"

expect_refusal "a command that cannot start is named" "cannot start /nonexistent/cmd" \
    manifest run "$WORK/nostart.m" -- /nonexistent/cmd
rc=0
manifest compare "$WORK/serial.m" >/dev/null 2>&1 || rc=$?
[ "$rc" = 2 ] || fail "a bad call exited $rc, expected 2"
printf 'PASS: a malformed call is a usage error\n'
printf 'suite manifest regressions: PASS\n'
