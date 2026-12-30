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

eq "doctor may report findings" "$(_measure_rc_ok "doctor --json" 1 && echo ok)" "ok"
eq "a failing status run is rejected" "$(_measure_rc_ok status 1 || echo rejected)" "rejected"
eq "a doctor run without a report is rejected" "$(_measure_rc_ok "doctor --json" no-report || echo rejected)" "rejected"

if [ "$(uname -s)" != Linux ]; then
    if bash "$ROOT/tests/measure-refresh-baseline.sh" --reps 1 >/dev/null 2>&1; then
        bad "non-Linux host is refused" "script exited 0 on $(uname -s)"
    else
        ok "non-Linux host is refused"
    fi
fi

if [ "$(uname -s)" = Linux ] && ! command -v python3 >/dev/null 2>&1; then
    echo "  SKIP: python3 not present (kcov container) — the measurement run is covered by the other CI jobs"
elif [ "$(uname -s)" = Linux ]; then
    OUT="$(mktemp -d)/raw.tsv"
    if bash "$ROOT/tests/measure-refresh-baseline.sh" --reps 2 --warmup 1 --label control-arm --out "$OUT" >"$OUT.stdout" 2>"$OUT.stderr"; then
        ok "measurement run completes on Linux"
        grep -q '^SUMMARY.control-arm.api-refresh.' "$OUT.stdout" && ok "summary covers api-refresh" || bad "summary covers api-refresh" "no api-refresh summary line"
        grep -q $'^SUMMARY\tcontrol-arm\tversion\t' "$OUT.stdout" && ok "summary covers the version start-up proxy" || bad "summary covers the version start-up proxy" "no version summary line"
        grep -q $'^SUMMARY\tcontrol-arm\tstatus\t' "$OUT.stdout" && ok "summary covers status" || bad "summary covers status" "no status summary line"
        grep -q $'^SUMMARY\tcontrol-arm\tdoctor --json\t' "$OUT.stdout" && ok "summary covers doctor --json" || bad "summary covers doctor --json" "no doctor summary line"
        grep -q $'^SUMMARY\tcontrol-arm\tapply --dry-run\t' "$OUT.stdout" && ok "summary covers apply --dry-run" || bad "summary covers apply --dry-run" "no apply summary line"
        grep -q $'^SUMMARY\tcontrol-arm\tapply --dry-run\t' "$OUT" && ok "the --out file carries the summary lines" || bad "the --out file carries the summary lines" "no SUMMARY row in the raw file"
        if [ -x /usr/bin/time ]; then
            awk -F'\t' '$1 == "control-arm" && $2 == "version" && $6 + 0 < 1 { bad = 1 } END { exit bad }' "$OUT" && ok "peak RSS is measured with GNU time" || bad "peak RSS is measured with GNU time" "no RSS recorded"
        fi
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
    OUT2="$(mktemp -d)/two.tsv"
    if bash "$ROOT/tests/measure-refresh-baseline.sh" --reps 2 --warmup 0 --script "$ROOT/rigforge.sh" --label a --script "$ROOT/rigforge.sh" --label b --out "$OUT2" >/dev/null 2>&1; then
        [ "$(grep -c $'^commit\t' "$OUT2")" = 2 ] && ok "each arm's commit is recorded" || bad "each arm's commit is recorded" "commit lines differ from arms"
        order="$(awk -F'\t' '$1 == "a" || $1 == "b" { printf "%s", $1 }' "$OUT2")"
        eq "arms run in turn and swap order each repetition" "$order" "aaaaabbbbbbbbbbaaaaa"
    else
        bad "two-arm run completes" "script failed"
    fi
    rm -rf "$(dirname "$OUT2")"
    BD="$(mktemp -d)"
    printf 'exit 3\n' >"$BD/broken.sh"
    bash "$ROOT/tests/measure-refresh-baseline.sh" --reps 1 --warmup 0 --script "$BD/broken.sh" --label broken >"$BD/out" 2>&1
    eq "a crashing verb fails the measurement" "$?" "1"
    grep -q $'^commit\tbroken\t' "$BD/out" && ok "stdout carries the measured commit" || bad "stdout carries the measured commit" "no commit line"
    printf 'case "$1" in doctor) exit 1 ;; esac\n' >"$BD/nodoctor.sh"
    bash "$ROOT/tests/measure-refresh-baseline.sh" --reps 1 --warmup 0 --script "$BD/nodoctor.sh" --label nodoctor >"$BD/out" 2>&1
    eq "a doctor run that dies without a report fails the measurement" "$?" "1"
    grep -q 'nodoctor doctor --json exited no-report' "$BD/out" && ok "the failed doctor run is named" || bad "the failed doctor run is named" "no message"
    printf 'if [ -e "$0.$1" ]; then exit 1; fi\n: >"$0.$1"\n[ "$1" != doctor ] || echo {}\n' >"$BD/flaky.sh"
    bash "$ROOT/tests/measure-refresh-baseline.sh" --reps 1 --warmup 0 --script "$BD/flaky.sh" --label flaky >"$BD/out" 2>&1
    eq "runs that disagree on exit status fail the measurement" "$?" "1"
    grep -q 'flaky status exited rc-mismatch' "$BD/out" && ok "the disagreeing run is named" || bad "the disagreeing run is named" "no message"
    mkdir "$BD/bin"
    printf '#!/bin/sh\nexit 0\n' >"$BD/bin/pgrep"
    chmod +x "$BD/bin/pgrep"
    eq "a running miner is recorded" "$(PATH="$BD/bin:$PATH" _measure_miner)" "running"
    printf '#!/bin/sh\nexit 1\n' >"$BD/bin/pgrep"
    eq "an idle host is recorded" "$(PATH="$BD/bin:$PATH" _measure_miner)" "not-running"
    env -u RIGFORGE_TEST_OVERRIDES RIGFORGE_IMPL=rust RIGFORGE_BIN="$BD/absent" bash "$ROOT/tests/measure-refresh-baseline.sh" --reps 1 --warmup 0 >"$BD/out" 2>&1
    eq "the default script runs under its default label" "$?" "0"
    grep -q $'^miner\t' "$BD/out" && ok "stdout carries the miner state" || bad "stdout carries the miner state" "no miner line"
    FX="$(_measure_setup_fixture "$BD/fixture")"
    mkdir -p "$FX/no-hw/dmi"
    printf 'FixtureVendor\n' >"$FX/no-hw/dmi/board_vendor"
    printf 'FixtureBoard\n' >"$FX/no-hw/dmi/board_name"
    seen="$(unset RIGFORGE_TEST_OVERRIDES && _measure_env "$FX" "$FX/realbin:$PATH" bash "$ROOT/rigforge.sh" doctor --json 2>/dev/null)"
    case "$seen" in
    *FixtureVendor*) ok "the fixture's host overrides are in effect" ;;
    *) bad "the fixture's host overrides are in effect" "doctor read the host, not the fixture" ;;
    esac
    names="$(sed -n 's/^\[ "\${RIGFORGE_TEST_OVERRIDES:-0}" = 1 \] || unset //p' "$ROOT/rigforge.sh" | tr ' ' '\n' |
        grep -vxE 'XMRIG_VERSION|XMRIG_COMMIT|API_CMD|SERVICE_NAME|RIGFORGE_TRUST_USER|CONTROL_UPDATE_CHECK_TIMEOUT')"
    names="$names RIGFORGE_PKG_STATE RIGFORGE_NET_SYSFS RIGFORGE_OS_VERSION_FILE RIGFORGE_CGROUP_ROOT RIGFORGE_PROC_CGROUP NODE_SYS"
    names="$names THERMAL_ZONE HWMON_DIR RAPL_DIR NODE_SYSFS RIGFORGE_MAC_FILE RIGFORGE_CPUINFO RIGFORGE_HOME RIGFORGE_API_DATA RIGFORGE_CONTROL_STATE RIGFORGE_REVISION_KEY RIGFORGE_CONFIG_META"
    seen="$(_measure_env "$FX" "$PATH" env)"
    stray=""
    for name in $names; do
        case $'\n'"$seen"$'\n' in
        *$'\n'"$name=$FX/"*) ;;
        *) stray="$stray $name" ;;
        esac
    done
    [ "$(wc -w <<<"$names")" -gt 20 ] && eq "every host path override points into the fixture" "$stray" "" || bad "every host path override points into the fixture" "the override list was not read from rigforge.sh"
    bash "$ROOT/tests/measure-refresh-baseline.sh" --bogus >/dev/null 2>&1
    eq "unknown option is refused" "$?" "2"
    rm -rf "$BD"
    GD="$(mktemp -d)"
    git -C "$GD" init -q && git -C "$GD" -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m x
    clean="$(_measure_commit "$GD")"
    printf x >"$GD/f"
    eq "an unrelated file does not mark the measured code dirty" "$(_measure_commit "$GD")" "$clean"
    printf x >"$GD/rigforge.sh"
    dirty="$(_measure_commit "$GD")"
    [ "$dirty" = "$clean-dirty" ] && ok "a dirty tree is marked in the recorded commit" || bad "a dirty tree is marked in the recorded commit" "$clean vs $dirty"
    rm -rf "$GD"
fi

printf 'measure-refresh-baseline: %d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
