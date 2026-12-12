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

{
    printf 'PASS=0\nFAIL=0\n'
    sed -n '/^ok() {/,/^}/p;/^bad() {/,/^}/p' "$ROOT/tests/run.sh"
    cat <<'LIB'
section() { printf '== %s ==\n' "$1"; }
LIB
    awk '/^printf .rigforge tests:/ {s=1} s' "$ROOT/tests/run.sh" | sed '1i finish() {' | sed '$a }'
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
grep -q '^skip	python3 not present (kcov container)$' "$WORK/serial.m" || fail "the explicit skip row is missing"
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
    group_b_once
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
expect_refusal "a duplicated skip fails" "skip differs without an allowed reason: python3 not present .kcov container. (1 -> 2)" \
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

rc=0
manifest compare "$WORK/serial.m" >/dev/null 2>&1 || rc=$?
[ "$rc" = 2 ] || fail "a bad call exited $rc, expected 2"
printf 'PASS: a malformed call is a usage error\n'
printf 'suite manifest regressions: PASS\n'
