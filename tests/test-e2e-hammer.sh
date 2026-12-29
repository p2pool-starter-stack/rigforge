# shellcheck shell=bash disable=SC2016,SC2034,SC2329
echo "== unit: api-impact hammer dies with the phase and never holds the rig-lock fd (#653) =="
source "$ROOT/tests/e2e-hammer.sh"
H653="$(mktemp -d "$SANDBOX/hammer653.XXXXXX")"
: >"$H653/lock"

h653_wait_for() {
    local i=0
    while [ ! -e "$1" ] && [ "$i" -lt 50 ]; do
        sleep 0.1
        i=$((i + 1))
    done
    [ -e "$1" ]
}
h653_alive() {
    kill -0 "$1" 2>/dev/null || return 1
    local st
    st="$(sed -n 's/^[0-9]* (.*) \(.\).*/\1/p' "/proc/$1/stat" 2>/dev/null || true)"
    [ -n "$st" ] || st="$(ps -o stat= -p "$1" 2>/dev/null | cut -c1)"
    [ "$st" != Z ]
}
h653_assert_file_eq() { assert_eq "$1" "$(cat "$2" 2>/dev/null)" "$3"; }
h653_assert_ge() { assert_eq "$1" "$([ "$2" -ge "$3" ] 2>/dev/null && echo yes)" yes; }

(
    exec 9<"$H653/lock"
    [ -e /dev/fd/9 ] && printf yes >"$H653/fd9-visible"
    hammer_start sh -c "printf '%s' \$\$ >'$H653/green.child'; if [ -e /dev/fd/9 ]; then echo open >'$H653/green.fd9'; else echo closed >'$H653/green.fd9'; fi; exec sleep 60"
    if h653_wait_for "$H653/green.child"; then
        green_child="$(cat "$H653/green.child")"
        h653_alive "$green_child" && printf alive >"$H653/green.pre"
        hammer_stop
        printf '%s' "$?" >"$H653/green.stop-rc"
        printf '%s' "$HAMMER_PIDS" >"$H653/green.left"
        gone=0
        for _ in $(seq 30); do
            h653_alive "$green_child" || {
                gone=1
                break
            }
            sleep 0.1
        done
        printf '%s' "$gone" >"$H653/green.gone"
    fi
)
assert_eq "api-impact hammer: the stub request started (#653)" "$([ -s "$H653/green.child" ] && echo started)" started
h653_assert_file_eq "api-impact hammer: the request was still running just before the stop (#653)" "$H653/green.pre" alive
h653_assert_file_eq "api-impact hammer: hammer_stop returns 0 (#653)" "$H653/green.stop-rc" 0
h653_assert_file_eq "api-impact hammer: hammer_stop clears the pid list (#653)" "$H653/green.left" ""
h653_assert_file_eq "api-impact hammer: the running request dies with the phase (#653)" "$H653/green.gone" 1
if [ -f "$H653/fd9-visible" ]; then
    h653_assert_file_eq "api-impact hammer: the request inherits no copy of the rig-lock fd (#653)" "$H653/green.fd9" closed
else
    echo "  SKIP: no /dev/fd on this host — the fd-inheritance row runs in the Linux CI jobs"
fi

(
    exec 9<"$H653/lock"
    (
        while :; do
            sh -c "printf '%s' \$\$ >'$H653/red.child'; if [ -e /dev/fd/9 ]; then echo open >'$H653/red.fd9'; else echo closed >'$H653/red.fd9'; fi; exec sleep 60" >/dev/null 2>&1 || true
        done
    ) &
    red_pid=$!
    if h653_wait_for "$H653/red.child"; then
        red_child="$(cat "$H653/red.child")"
        kill "$red_pid" 2>/dev/null || true
        sleep 0.3
        kill -0 "$red_child" 2>/dev/null && printf alive >"$H653/red.survived"
        kill -9 "$red_child" 2>/dev/null || true
    fi
)
h653_assert_file_eq "api-impact hammer: the pre-#653 shape left its request holding a live rig-lock fd copy (#653)" "$H653/red.survived" alive
if [ -f "$H653/fd9-visible" ]; then
    h653_assert_file_eq "api-impact hammer: that surviving request still held the inherited fd (#653)" "$H653/red.fd9" open
fi

(
    exec 9<"$H653/lock"
    : >"$H653/ticks"
    hammer_start sh -c "printf x >>'$H653/ticks'; sleep 0.2"
    hammer_start sh -c "printf x >>'$H653/ticks'; sleep 0.2"
    printf '%s\n' $HAMMER_PIDS | grep -c . >"$H653/ticks.pids"
    sleep 1
    hammer_stop
    sleep 0.4
    wc -c <"$H653/ticks" | tr -d ' ' >"$H653/ticks.mid"
    sleep 0.4
    wc -c <"$H653/ticks" | tr -d ' ' >"$H653/ticks.after"
    printf '%s' "$HAMMER_PIDS" >"$H653/ticks.left"
)
assert_eq "api-impact hammer: each hammer_start records exactly one pid (#653)" "$(cat "$H653/ticks.pids" 2>/dev/null)" "2"
h653_assert_ge "api-impact hammer: a running hammer keeps issuing requests back to back (#653)" "$(cat "$H653/ticks.mid" 2>/dev/null)" 2
assert_eq "api-impact hammer: nothing hits the endpoint after hammer_stop (#653)" "$(cat "$H653/ticks.after" 2>/dev/null)" "$(cat "$H653/ticks.mid" 2>/dev/null)"
assert_eq "api-impact hammer: the pid list is empty after the stop (#653)" "$(cat "$H653/ticks.left" 2>/dev/null)" ""

PH653="$(sed -n '/^phase_api_impact()/,/^}/p' "$ROOT/tests/e2e-pithead.sh")"
assert_contains "phase_api_impact starts its load through hammer_start (#653)" "$PH653" "hammer_start curl"
assert_contains "phase_api_impact stops its load through hammer_stop (#653)" "$PH653" "hammer_stop"
assert_absent "phase_api_impact keeps no raw pid-only kill loop (#653)" "$PH653" 'kill "$p"'
assert_absent "phase_api_impact starts no bare background subshell (#653)" "$PH653" ") &"

echo "== unit: api-impact judges the median of interleaved baseline/loaded pairs (#2926) =="
assert_eq "api-impact median: a clean path passes" "$(api_impact_median_pct 3 100:100 100:101 100:99 >/dev/null && echo pass || echo fail)" pass
assert_eq "api-impact median: one noisy window among three pairs passes" "$(api_impact_median_pct 3 37463.7:35649.4 37400:37450 37500:37480 >/dev/null && echo pass || echo fail)" pass
assert_eq "api-impact median: a persistent 5% shave in every pair fails" "$(api_impact_median_pct 3 100:95 200:190 300:285 >/dev/null && echo pass || echo fail)" fail
assert_eq "api-impact median: a shave in two of three pairs fails" "$(api_impact_median_pct 3 100:95 100:100 100:94 >/dev/null && echo pass || echo fail)" fail
assert_eq "api-impact median: prints the median ratio" "$(api_impact_median_pct 3 100:90 100:100 100:95 2>/dev/null || true)" "95.00"
assert_eq "api-impact median: no pairs is an error" "$(api_impact_median_pct 3 >/dev/null 2>&1 && echo pass || echo fail)" fail
assert_eq "api-impact median: a zero baseline is an error" "$(api_impact_median_pct 3 0:5 >/dev/null 2>&1 && echo pass || echo fail)" fail
assert_eq "api-impact median: a dropped pair among valid ones is an error" "$(api_impact_median_pct 3 100:100 0:5 100:100 >/dev/null 2>&1 && echo pass || echo fail)" fail
assert_eq "api-impact median: an invalid pair prints no median" "$(api_impact_median_pct 3 0:5 2>/dev/null || true)" invalid

PHI2926="$(sed -n '/^_api8081_active()/p; /^phase_api_impact()/,/^}/p' "$ROOT/tests/e2e-pithead.sh")"
source "$ROOT/tests/e2e-wait.sh"
phase_api_impact_health() {
    (
        eval "$PHI2926"
        ASKED=$(mktemp) LATE=$1 DOWN=${2:-}
        phase() { :; }
        set_cfg() { :; }
        hammer_start() { :; }
        hammer_stop() { :; }
        api8081() {
            local answers
            case "$DOWN:$*" in all:* | summary:*/2/summary) return 0 ;; *:*/2/summary) echo '{}' && return 0 ;; esac
            echo >>"$ASKED"
            answers=$(wc -l <"$ASKED")
            [ "$DOWN" != health ] || [ "$answers" -lt 2 ] || return 0
            printf '{"service_active":%s}' "$([ "$answers" -gt "$LATE" ] && echo true || echo false)"
        }
        sleep() { SECONDS=$((SECONDS + $1)); }
        live_hashrate() { [ -z "$DOWN" ] || echo 100; }
        ok() { echo "ok: $1"; }
        bad() { echo "bad: $1"; }
        phase_api_impact 2>/dev/null
        rm -f "$ASKED"
    )
}
assert_contains "api-impact phase: a stale first health answer is asked again (#978)" "$(phase_api_impact_health 6)" "ok: sister API serving"
assert_contains "api-impact phase: a miner that never reads active goes red (#978)" "$(phase_api_impact_health 1000)" "bad: sister API did not come up"
assert_contains "api-impact phase: an API that never answers goes red (#978)" "$(phase_api_impact_health 0 all)" "bad: sister API did not come up"
assert_contains "api-impact phase: an API that serves nothing under load goes red (#978)" "$(phase_api_impact_health 0 summary)" "bad: sister API did not serve /2/summary"
assert_contains "api-impact phase: an API that stops answering under load goes red (#978)" "$(phase_api_impact_health 0 health)" "bad: sister API gave no valid /health answer"
assert_absent "api-impact phase: an API that answers throughout stays green (#978)" "$(phase_api_impact_health 0 none)" "bad:"
assert_eq "api-impact phase: the readiness wait and its last request end within 45s (#978)" "$(sed -n 's/.*wait_for \([0-9]*\) 3 _api8081_active.*/\1/p' <<<"$PHI2926")+$(sed -n 's/^_api8081_active.*{1:-\([0-9]*\)}.*/\1/p' <<<"$PHI2926")" "40+5"
phase_api_impact_run() {
    (
        eval "$PHI2926"
        HON=0 BASE=37000 CFG=/dev/null SHAVE=$1
        phase() { :; }
        set_cfg() { :; }
        api8081() { echo '{"service_active":true}'; }
        sleep() { :; }
        live_hashrate() { awk -v b="$BASE" -v h="$HON" -v s="$SHAVE" 'BEGIN{printf "%.1f", h ? b * (1 - s / 100) : b}'; }
        hammer_start() { HON=1; }
        hammer_stop() { HON=0; }
        ok() { echo "ok: $1"; }
        bad() { echo "bad: $1"; }
        phase_api_impact
    )
}
phi_red="$(phase_api_impact_run 5 2>&1)"
phi_green="$(phase_api_impact_run 0 2>&1)"
assert_contains "api-impact phase: a persistent 5% shave in every pair goes red (#2926)" "$phi_red" "bad: sister API load shaved hashrate beyond 3%"
assert_absent "api-impact phase: a persistent shave is not also reported green (#2926)" "$phi_red" "ok: hashrate under API hammering"
assert_contains "api-impact phase: the unmodified path goes green (#2926)" "$phi_green" "ok: hashrate under API hammering within 3%"
assert_absent "api-impact phase: the unmodified path reports no shave (#2926)" "$phi_green" "bad: sister API load shaved"
assert_contains "api-impact phase: every raw sample is logged (#2926)" "$phi_red" "samples pair 3 loaded: 35150.0 35150.0 35150.0"
assert_eq "api-impact phase: three interleaved pairs run" "$(printf '%s\n' "$phi_green" | grep -c '    pair [0-9]:')" 3

phase_api_impact_windowed() {
    (
        eval "$PHI2926"
        CFG=/dev/null SHAVE=$1
        CLK=$(mktemp) IV=$(mktemp)
        echo 0 >"$CLK"
        : >"$IV"
        phase() { :; }
        set_cfg() { :; }
        api8081() { echo '{"service_active":true}'; }
        sleep() { echo $(($(cat "$CLK") + $1)) >"$CLK"; }
        hammer_start() { echo "$(cat "$CLK") open" >>"$IV"; }
        hammer_stop() { echo "$(cat "$CLK") close" >>"$IV"; }
        live_hashrate() {
            awk -v now="$(cat "$CLK")" -v s="$SHAVE" '
                $2 == "open" { st = $1; o = 1 }
                $2 == "close" { if (o) { lo = (st > now - 10) ? st : now - 10; hi = ($1 < now) ? $1 : now; if (hi > lo) a += hi - lo } o = 0 }
                END { if (o) { lo = (st > now - 10) ? st : now - 10; if (now > lo) a += now - lo }
                      printf "%.1f", 37000 * (1 - s / 100 * a / 10) }' "$IV"
        }
        ok() { echo "ok: $1"; }
        bad() { echo "bad: $1"; }
        phase_api_impact
        rm -f "$CLK" "$IV"
    )
}
phw_red="$(phase_api_impact_windowed 3.5 2>&1)"
phw_green="$(phase_api_impact_windowed 0 2>&1)"
assert_contains "api-impact phase: a persistent 3.5% shave under a 10s-window hashrate goes red (#2926)" "$phw_red" "bad: sister API load shaved hashrate beyond 3%"
assert_contains "api-impact phase: no shave under a 10s-window hashrate goes green (#2926)" "$phw_green" "ok: hashrate under API hammering within 3%"
