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
    [ "${CR_KEEP:-}" = 1 ] || rm -rf "$SANDBOX/cr-proc"
    [ -d "$SANDBOX/cr-proc" ] || mkdir -m 700 "$SANDBOX/cr-proc"
    : >"$d/count"
    printf '{"pools":[{"url":"h:3333"}]}\n' >"$d/config.json"
    if [ "$1" = yes ]; then
        printf '{"restart":true}\n' >"$d/state/spool/restart-${CR_CID:-abc123def4567890}.json"
        touch -d "@$(($(date +%s) - ${CR_AGE:-0}))" "$d/state/spool/restart-${CR_CID:-abc123def4567890}.json"
    fi
    (
        source "$SCRIPT"
        OS_TYPE=Linux
        SCRIPT_DIR="$d"
        CONFIG_JSON="$d/config.json"
        RIGFORGE_CONTROL_STATE="$d/state"
        RIGFORGE_CONTROL_LOCK="${CR_LOCK:-$d/lock}"
        RIGFORGE_CONTROL_PROCESSING="$SANDBOX/cr-proc"
        sudo() { echo "$*" >>"$d/sudo"; }
        _read_temp() { echo "${CR_TEMP:-50.0}"; }
        svc_restart() {
            echo x >>"$d/count"
            [ ! -e "$d/state/active-restart" ] || echo active >>"$d/during"
            [ "$mode" = hardexit ] && exit 1
            [ "$mode" != hold ] || : >"$d/worker/watchdog.thermal-hold"
            return 0
        }
        _wait_miner_live() { [ "$mode" != down ]; }
        parse_config() {
            [ ! -e "$d/state/active-restart" ] || echo active >>"$d/handoff"
            if [ -n "${CR_GUARD:-}" ]; then
                "$CR_PY" -c 'import runpy, sys; print(runpy.run_path(sys.argv[1])["restart_blocker"](sys.argv[2]))' "$CR_GUARD" "$d/state" >>"$d/handoff"
            fi
            [ "$mode" != badcfg ] || error "watchdog_interval_min must be a whole number of minutes, 1-1440 (got: 0)."
            WORKER_ROOT="$d/worker"
            SERVICE_NAME=xmrig
            MAX_TEMP_C="${CR_MAX:-}"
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
s="$(cr_run yes ok free)"
assert_eq "restart: the active marker exists across the claim-to-started handoff and the restart, then is removed" "$(cat "$SANDBOX/cr-run/handoff" "$SANDBOX/cr-run/during" 2>/dev/null | tr '\n' ' ')|$([ -e "$SANDBOX/cr-run/state/active-restart" ] && echo left || echo gone)" "active active |gone"
CR_PY=$(PATH="${PATH//"$STUBS":/}" command -v python3 || true)
if [ -n "$CR_PY" ]; then
    CR_GUARD="$ROOT/util/control-guard.py" cr_run yes ok free >/dev/null
    assert_eq "restart: the receiver refuses a second restart during the claim-to-started handoff" "$(tail -n1 "$SANDBOX/cr-run/handoff")" "a restart is already in flight"
else
    echo "  SKIP: python3 not present (kcov container); the receiver handoff check runs in the other CI jobs"
fi
s="$(CR_KEEP=1 cr_run yes ok free)"
assert_eq "restart: the root consumer enforces its own minimum interval, whatever the receiver admitted" "$(st "$s")|$(wc -l <"$SANDBOX/cr-run/count" | tr -d ' ')" "throttled|0"
assert_contains "restart: the consumer throttle says why" "$s" "too soon since the last restart"
s="$(CR_MAX=80 CR_TEMP=91.0 cr_run yes ok free)"
assert_eq "restart: refused above max_temp_c before the watchdog has stopped the miner, never restarted" "$(st "$s")|$(wc -l <"$SANDBOX/cr-run/count" | tr -d ' ')" "rejected|0"
assert_contains "restart: the temperature refusal names the reading" "$s" "temp 91.0°C is above max_temp_c=80°C"
s="$(CR_AGE=3600 cr_run yes ok free)"
assert_eq "restart: a request accepted more than ten minutes ago is refused as expired, never restarted" "$(st "$(cat "$SANDBOX/cr-run/state/changes/abc123def4567890.json" 2>/dev/null)")|$s|$(wc -l <"$SANDBOX/cr-run/count" | tr -d ' ')" "rejected||0"
assert_contains "restart: the expiry says why" "$(cat "$SANDBOX/cr-run/state/changes/abc123def4567890.json" 2>/dev/null)" "expired after waiting more than 600 seconds"
s="$(CR_CID=ZZZZ cr_run yes ok free)"
assert_eq "restart: a staged restart with a malformed change id is claimed and dropped, never restarted, and leaves no in-flight marker" "$s|$(wc -l <"$SANDBOX/cr-run/count" | tr -d ' ')|$(ls "$SANDBOX/cr-run/state/spool" | wc -l | tr -d ' ')|$([ -e "$SANDBOX/cr-run/state/active-restart" ] && echo left || echo gone)" "|0|0|gone"
s="$(cr_run yes hold free)"
assert_eq "restart: a thermal hold taken while the miner restarts stops it again and fails the restart" "$(st "$s")|$(grep -c 'systemctl stop xmrig' "$SANDBOX/cr-run/sudo" 2>/dev/null)" "failed|1"
assert_contains "restart: the post-restart hold is named" "$s" "the watchdog took a thermal hold during the restart"
s="$(cr_run yes badcfg free)"
rj="$(cat "$SANDBOX/cr-run/state/changes/abc123def4567890.json" 2>/dev/null)"
assert_eq "restart: a config that does not parse still records a terminal outcome for the accepted id and drains the spool" "$(st "$rj")|$(st "$s")|$(wc -l <"$SANDBOX/cr-run/count" | tr -d ' ')|$(ls "$SANDBOX/cr-run/state/spool" | wc -l | tr -d ' ')" "failed|failed|0|0"
s="$(CR_LOCK="$SANDBOX/cr-run/no-such-dir/lock" cr_run yes ok free)"
rj="$(cat "$SANDBOX/cr-run/state/changes/abc123def4567890.json" 2>/dev/null)"
assert_eq "restart: a lock that cannot be opened still records a terminal outcome for the accepted id, off the shared status" "$(st "$rj")|$s|$(wc -l <"$SANDBOX/cr-run/count" | tr -d ' ')" "failed||0"

echo "== unit: control_apply and control_upgrade mark themselves in flight for the restart receiver (#874) =="
cm_run() {
    local d="$SANDBOX/cm-run" verb="$1"
    rm -rf "$d"
    mkdir -p "$d/state/spool" "$d/worker"
    mkdir -m 700 "$d/proc"
    printf '{"pools":[{"url":"h:3333"}]}\n' >"$d/config.json"
    printf '1.0.0\n' >"$d/VERSION"
    if [ "$verb" = apply ]; then
        printf '{"pools":[{"url":"h:4444"}]}\n' >"$d/state/spool/pending-abc123def4567890.json"
    else
        printf '{"version":"v9.9.9"}\n' >"$d/state/spool/upgrade-abc123def4567890.json"
    fi
    (
        source "$SCRIPT"
        OS_TYPE=Linux
        SCRIPT_DIR="$d"
        CONFIG_JSON="$d/config.json"
        RIGFORGE_CONTROL_STATE="$d/state"
        RIGFORGE_CONTROL_LOCK="$d/lock"
        RIGFORGE_CONTROL_PROCESSING="$d/proc"
        RIGFORGE_CONTROL_UPGRADE_STATE="$d/upgrade-state"
        cm_probe() {
            find "$d/state" -maxdepth 1 -name 'active-*' -exec basename {} \; >>"$d/during"
            if [ -n "${CR_PY:-}" ]; then
                "$CR_PY" -c 'import runpy, sys; print(runpy.run_path(sys.argv[1])["restart_blocker"](sys.argv[2]))' "$ROOT/util/control-guard.py" "$d/state" >>"$d/during"
            fi
        }
        _control_commit() {
            cm_probe
            echo "rejected probe"
            return 1
        }
        _package_install() {
            cm_probe
            return 0
        }
        parse_config() {
            WORKER_ROOT="$d/worker"
            SERVICE_NAME=xmrig
        }
        set +e
        PATH="$STUBS:$PATH" "control_$verb" >/dev/null 2>&1
    )
    printf '%s|%s' "$(tr '\n' ' ' <"$d/during" 2>/dev/null)" "$(find "$d/state" -maxdepth 1 -name 'active-*' | wc -l | tr -d ' ')"
}
if [ -n "$CR_PY" ]; then
    assert_eq "apply: a running control_apply is marked active-apply and the receiver refuses a restart, then the marker is gone" "$(cm_run apply)" "active-apply an apply is in flight |0"
    assert_eq "upgrade: a running control_upgrade is marked active-upgrade and the receiver refuses a restart, then the marker is gone" "$(cm_run upgrade)" "active-upgrade an upgrade is in flight |0"
else
    assert_eq "apply: a running control_apply is marked active-apply, then the marker is gone" "$(cm_run apply)" "active-apply |0"
    assert_eq "upgrade: a running control_upgrade is marked active-upgrade, then the marker is gone" "$(cm_run upgrade)" "active-upgrade |0"
fi

echo "== unit: rigforge-control-restart.service — a release without the restart verb drops the restart units (#874) =="
crr_run() {
    local d="$SANDBOX/crr" cmd
    rm -rf "$d"
    mkdir -p "$d/lib/systemd" "$d/units" "$d/bin"
    : >"$d/units/rigforge-control-restart.path"
    : >"$d/units/rigforge-control-restart.service"
    printf '#!/bin/sh\necho "$*" >>"%s/systemctl"\n' "$d" >"$d/bin/systemctl"
    printf '#!/bin/sh\necho "$*" >>"%s/ran"\n' "$d" >"$d/lib/rigforge.sh"
    chmod +x "$d/bin/systemctl" "$d/lib/rigforge.sh"
    [ "$1" = new ] && : >"$d/lib/systemd/rigforge-control-restart.service.template"
    cmd=$(sed -n 's/^ExecStart=//p' "$ROOT/systemd/rigforge-control-restart.service.template" | sed -e "s#\$SCRIPT_DIR#$d/lib#g" -e "s#\$SYSTEMD_DIR#$d/units#g" -e 's/\$\$/$/g')
    (
        PATH="$d/bin:$PATH"
        eval "$cmd"
    ) >/dev/null 2>&1
}
crr_run old
assert_eq "unit: after a rollback to a release without the restart verb, the watcher is disabled, both units removed and nothing is run" "$(grep -c 'disable --now rigforge-control-restart.path' "$SANDBOX/crr/systemctl")|$(grep -c daemon-reload "$SANDBOX/crr/systemctl")|$(ls "$SANDBOX/crr/units" | wc -l | tr -d ' ')|$([ -e "$SANDBOX/crr/ran" ] && echo ran || echo idle)" "2|1|0|idle"
crr_run new
assert_eq "unit: a release that ships the restart verb runs control-restart and keeps its units" "$(cat "$SANDBOX/crr/ran" 2>/dev/null)|$(ls "$SANDBOX/crr/units" | wc -l | tr -d ' ')|$([ -e "$SANDBOX/crr/systemctl" ] && echo touched || echo untouched)" "control-restart|2|untouched"

source "$ROOT/tests/test-control-update-check.sh"
