# shellcheck shell=bash disable=SC1090,SC2034,SC2329
echo "== unit: control_restart — staged restart runs the local restart path, refuses under the control lock (#874) =="
if ! command -v flock >/dev/null; then
    mkdir -p "$SANDBOX/flock-stub-r"
    printf '#!/bin/sh\nexit 0\n' >"$SANDBOX/flock-stub-r/flock"
    chmod +x "$SANDBOX/flock-stub-r/flock"
    PATH="$SANDBOX/flock-stub-r:$PATH"
    HAVE_FLOCK=0
else
    HAVE_FLOCK=1
fi
cr_run() {
    local d mode="$2" lockm="$3"
    d="$SANDBOX/cr-run"
    rm -rf "$d"
    mkdir -p "$d"
    mkdir -p "$d/state/spool"
    : >"$d/count"
    printf '{"pools":[{"url":"h:3333"}]}\n' >"$d/config.json"
    [ "$1" = yes ] && printf '{"restart":true}\n' >"$d/state/spool/restart-abc123def4567890.json"
    (
        source "$SCRIPT"
        OS_TYPE=Linux
        SCRIPT_DIR="$d"
        CONFIG_JSON="$d/config.json"
        RIGFORGE_CONTROL_STATE="$d/state"
        RIGFORGE_CONTROL_LOCK="$d/lock"
        svc_restart() {
            echo x >>"$d/count"
            [ "$mode" = hardexit ] && exit 1
            return 0
        }
        _wait_miner_live() { [ "$mode" != down ]; }
        parse_config() {
            WORKER_ROOT="$d/worker"
            SERVICE_NAME=xmrig
        }
        mkdir -p "$d/worker"
        [ "${CR_HOLD:-}" = 1 ] && : >"$d/worker/watchdog.thermal-hold"
        if [ "$lockm" = held ]; then
            exec 7>"$d/lock"
            flock -x 7
        fi
        set +e
        PATH="$STUBS:$PATH" control_restart >/dev/null 2>&1
    )
    cat "$d/state/status.json" 2>/dev/null
}
s="$(cr_run yes ok free)"
assert_eq "restart: a staged restart runs the local restart once and records applied" "$(st "$s")|$(wc -l <"$SANDBOX/cr-run/count" | tr -d ' ')" "applied|1"
assert_eq "restart: the record keeps its change_id and names no config keys" "$(printf '%s' "$s" | jq -r '.change_id + "|" + (.changed_keys | length | tostring)')" "abc123def4567890|0"
assert_eq "restart: the record carries the restart verb so pollers can tell it apart" "$(printf '%s' "$s" | jq -r .verb)" "restart"
assert_eq "restart: the staged file is consumed" "$(ls "$SANDBOX/cr-run/state/spool" | wc -l | tr -d ' ')" "0"
s="$(cr_run yes down free)"
assert_eq "restart: a miner that never reports hashrate is failed, not applied" "$(st "$s")" "failed"
assert_contains "restart: the failure says the miner did not come back live" "$s" "did not report a live hashrate"
s="$(cr_run yes hardexit free)"
assert_eq "restart: a hard exit still records a terminal outcome, not started" "$(st "$s")" "failed"
assert_contains "restart: the lost run names itself" "$s" "the restart run ended before recording an outcome"
assert_eq "restart: the lost run still carries the restart verb" "$(printf '%s' "$s" | jq -r .verb)" "restart"
s="$(cr_run no ok free)"
assert_eq "restart: nothing staged -> no status file and no restart" "$s|$(wc -l <"$SANDBOX/cr-run/count" | tr -d ' ')" "|0"
if [ "$HAVE_FLOCK" = 1 ]; then
    s="$(cr_run yes ok held)"
    rj="$(cat "$SANDBOX/cr-run/state/changes/abc123def4567890.json" 2>/dev/null)"
    assert_eq "restart: refused, not queued, while an apply or upgrade holds the control lock" "$(st "$rj")|$(wc -l <"$SANDBOX/cr-run/count" | tr -d ' ')" "rejected|0"
    assert_contains "restart: the refusal names the in-flight apply or upgrade" "$rj" "an apply or upgrade holds the privileged control lock"
    assert_eq "restart: a refusal never overwrites the shared status of the run holding the lock" "$s" ""
    assert_eq "restart: the refused request is drained from the spool" "$(ls "$SANDBOX/cr-run/state/spool" | wc -l | tr -d ' ')" "0"
fi
s="$(CR_HOLD=1 cr_run yes ok free)"
assert_eq "restart: refused while the watchdog holds the miner stopped above max_temp_c, never restarted" "$(st "$s")|$(wc -l <"$SANDBOX/cr-run/count" | tr -d ' ')" "rejected|0"
assert_contains "restart: the thermal refusal names the hold" "$s" "the watchdog is holding the miner stopped above max_temp_c"
assert_eq "restart: the thermal refusal drains the spool" "$(ls "$SANDBOX/cr-run/state/spool" | wc -l | tr -d ' ')" "0"
