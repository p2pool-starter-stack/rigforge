#!/usr/bin/env bash
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0
FAIL=0
ok() {
    PASS=$((PASS + 1))
    printf '  PASS: %s\n' "$1"
}
bad() {
    FAIL=$((FAIL + 1))
    printf '  FAIL: %s — %s\n' "$1" "$2" >&2
}
eq() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "expected [$3], got [$2]"; fi; }

source "$ROOT/tests/measure-refresh-baseline.sh"

eq "median of an odd set" "$(_measure_median 3 1 2)" "2"
eq "median of an even set averages the middle pair" "$(_measure_median 4 1 3 2)" "2.500"
eq "median of one value" "$(_measure_median 7)" "7"
eq "min of a set" "$(_measure_min 9 2 5)" "2"
eq "max of a set" "$(_measure_max 9 2 5)" "9"
eq "spread is max minus min" "$(_measure_spread 1.5 4.25 2.0)" "2.750"
eq "spread of one value is zero" "$(_measure_spread 3.5)" "0.000"

if [ "$(uname -s)" != Linux ]; then
    if bash "$ROOT/tests/measure-refresh-baseline.sh" --reps 1 >/dev/null 2>&1; then
        bad "non-Linux host is refused" "script exited 0 on $(uname -s)"
    else
        ok "non-Linux host is refused"
    fi
    if bash "$ROOT/tests/measure-refresh-baseline.sh" --bogus >/dev/null 2>&1; then
        bad "unknown option is refused" "script exited 0"
    else
        ok "unknown option is refused"
    fi
fi

if [ "$(uname -s)" = Linux ]; then
    OUT="$(mktemp -d)/raw.tsv"
    if bash "$ROOT/tests/measure-refresh-baseline.sh" --reps 2 --warmup 1 --label control-arm --out "$OUT" >"$OUT.stdout" 2>"$OUT.stderr"; then
        ok "measurement run completes on Linux"
        grep -q '^SUMMARY.control-arm.api-refresh.' "$OUT.stdout" && ok "summary covers api-refresh" || bad "summary covers api-refresh" "no api-refresh summary line"
        grep -q $'^SUMMARY\tcontrol-arm\tversion\t' "$OUT.stdout" && ok "summary covers the version start-up proxy" || bad "summary covers the version start-up proxy" "no version summary line"
        grep -q $'^SUMMARY\tcontrol-arm\tstatus\t' "$OUT.stdout" && ok "summary covers status" || bad "summary covers status" "no status summary line"
        grep -q $'^SUMMARY\tcontrol-arm\tdoctor --json\t' "$OUT.stdout" || bad "summary covers doctor --json" "no doctor summary line"
        grep -q $'^SUMMARY\tcontrol-arm\tapply --dry-run\t' "$OUT.stdout" || bad "summary covers apply --dry-run" "no apply summary line"
        [ "$(awk -F'\t' '$1 == "control-arm" && $2 == "api-refresh" { n++ } END { print n + 0 }' "$OUT")" = 2 ] && ok "two measured api-refresh reps recorded" || bad "two measured api-refresh reps recorded" "raw row count differs"
        grep -q $'^commit\tcontrol-arm\t' "$OUT" && ok "raw output records the measured commit" || bad "raw output records the measured commit" "no commit line"
        awk -F'\t' '$1 == "control-arm" && $2 == "api-refresh" && $3 != 0 { bad = 1 } END { exit bad }' "$OUT" && ok "measured api-refresh ticks succeed" || bad "measured api-refresh ticks succeed" "a tick returned non-zero"
        awk -F'\t' '$1 == "control-arm" && ($2 == "status" || $2 == "apply --dry-run") && $3 != 0 { bad = 1 } END { exit bad }' "$OUT" && ok "status and apply --dry-run run to completion on the fixture" || bad "status and apply --dry-run run to completion on the fixture" "a verb returned non-zero"
        awk -F'\t' '$1 == "control-arm" && $2 == "api-refresh" && ($7 + 0 < 1 || $8 + 0 < 1) { bad = 1 } END { exit bad }' "$OUT" && ok "spawn counts are recorded per tick" || bad "spawn counts are recorded per tick" "empty spawn count"
    else
        bad "measurement run completes on Linux" "$(cat "$OUT.stderr")"
        cat "$OUT.stderr" >&2
        cat "$OUT.stdout" >&2
    fi
    rm -rf "$(dirname "$OUT")"
fi

printf 'measure-refresh-baseline: %d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
