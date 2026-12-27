#!/usr/bin/env bash
# #546: execute the control phase with fake APIs, units and time, never against the host.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [ "$#" = 0 ]; then
    TEST_WINDOW_DIR=$(mktemp -d)
    export TEST_WINDOW_DIR
    trap 'rm -rf "$TEST_WINDOW_DIR"' EXIT
    bash "$0" fresh >"$TEST_WINDOW_DIR/fresh.log" 2>&1
    grep -q 'new direct sister-API summary within' "$TEST_WINDOW_DIR/fresh.log"
    grep -q '^finish-window elapsed=30[0-9]' "$TEST_WINDOW_DIR/fresh.log"
    grep -q '^POST thermal=99$' "$TEST_WINDOW_DIR/fresh-posts"
    grep -q '^profile started$' "$TEST_WINDOW_DIR/fresh.log"
    bash "$0" substituted >"$TEST_WINDOW_DIR/substituted.log" 2>&1
    grep -q '^substituted response pathname preserved sentinel$' "$TEST_WINDOW_DIR/substituted.log"
    if bash "$0" allocation-failed >"$TEST_WINDOW_DIR/allocation-failed.log" 2>&1; then
        printf 'failed thermal response allocation unexpectedly succeeded\n' >&2
        exit 1
    fi
    grep -q 'could not allocate the thermal response file' "$TEST_WINDOW_DIR/allocation-failed.log"
    [ ! -e "$TEST_WINDOW_DIR/allocation-failed-posts" ]
    if ! bash "$0" listener-delayed >"$TEST_WINDOW_DIR/listener-delayed.log" 2>&1; then
        printf 'delayed control listener was not awaited before POST\n' >&2
        tail -n 5 "$TEST_WINDOW_DIR/listener-delayed.log" >&2
        exit 1
    fi
    [ "$(cat "$TEST_WINDOW_DIR/listener-delayed-ready")" = 5 ]
    grep -q 'service=control stage=setup elapsed_s=4' "$TEST_WINDOW_DIR/listener-delayed.log"
    [ ! -e "$TEST_WINDOW_DIR/listener-delayed-early-post" ]
    if bash "$0" listener-down >"$TEST_WINDOW_DIR/listener-down.log" 2>&1; then exit 1; fi
    grep -q 'listener did not become ready after setup within 30s' "$TEST_WINDOW_DIR/listener-down.log"
    [ ! -e "$TEST_WINDOW_DIR/listener-down-write-attempt" ]
    cmp "$TEST_WINDOW_DIR/listener-down.json" "$TEST_WINDOW_DIR/listener-down.json.original"
    for mode in setup-edit-failed setup-apply-failed; do
        if bash "$0" "$mode" >"$TEST_WINDOW_DIR/$mode.log" 2>&1; then exit 1; fi
        grep -q 'could not enable the control path' "$TEST_WINDOW_DIR/$mode.log"
        [ ! -e "$TEST_WINDOW_DIR/$mode-posts" ]
        cmp "$TEST_WINDOW_DIR/$mode.json" "$TEST_WINDOW_DIR/$mode.json.original"
    done
    for mode in stale late oldstamp rejected; do
        if bash "$0" "$mode" >"$TEST_WINDOW_DIR/$mode.log" 2>&1; then
            printf '%s unexpectedly passed freshness assertion\n' "$mode" >&2
            exit 1
        fi
        if [ "$mode" != rejected ]; then
            grep -q 'feed stale after 90s' "$TEST_WINDOW_DIR/$mode.log"
            grep -q '^finish-window elapsed=30[0-9]' "$TEST_WINDOW_DIR/$mode.log"
        fi
    done
    for read in settlement status summary; do
        mode="$read-transport-failed"
        if bash "$0" "$mode" >"$TEST_WINDOW_DIR/$mode.log" 2>&1; then
            printf '%s consumed JSON from a failed transport\n' "$mode" >&2
            exit 1
        fi
        if [ "$read" = settlement ]; then
            grep -q "did not reach 'applied' within 300s" "$TEST_WINDOW_DIR/$mode.log"
            [ ! -e "$TEST_WINDOW_DIR/$mode-posts" ]
        else
            grep -q 'feed stale after 90s' "$TEST_WINDOW_DIR/$mode.log"
            grep -q '^finish-window elapsed=30[0-9]' "$TEST_WINDOW_DIR/$mode.log"
        fi
        marker="$read"
        [ "$read" != settlement ] || marker=status
        grep -q "^pithead-read: $marker transport failed$" "$TEST_WINDOW_DIR/$mode.log"
        cmp "$TEST_WINDOW_DIR/$mode.json" "$TEST_WINDOW_DIR/$mode.json.original"
        mode="$read-transport-retry"
        bash "$0" "$mode" >"$TEST_WINDOW_DIR/$mode.log" 2>&1
        grep -q "^pithead-read: $marker transport failed$" "$TEST_WINDOW_DIR/$mode.log"
        grep -q 'new direct sister-API summary within' "$TEST_WINDOW_DIR/$mode.log"
        grep -q '^finish-window elapsed=30[0-9]' "$TEST_WINDOW_DIR/$mode.log"
    done
    ! grep -q 'private-transport-detail' "$TEST_WINDOW_DIR"/*.log
    ! grep -q "$(printf '%064d' 0)" "$TEST_WINDOW_DIR"/*.log
    printf 'thermal refresh-window regressions: PASS\n'
    exit 0
fi
mode="$1"
case "$mode" in listener-delayed | listener-down)
    unset SECONDS
    SECONDS=0
    ;;
esac
CFG="$TEST_WINDOW_DIR/$mode.json"
# shellcheck disable=SC2034 # consumed by the sourced phase
RIGFORGE=control_test_apply
started=0 # the sourced phase shadows this clock origin in its dynamic scope
printf '{"DONATION":1,"max_temp_c":100,"control_port":8082,"api_port":8081}' >"$CFG"
source "$ROOT/tests/e2e-pithead-control.sh"
phase() { :; }
appliance_pool_refusal() { :; }
control_restart_leg() { :; }
control_release_leg() { :; }
ok() { printf '%s\n' "$1"; }
bad() {
    printf '%s\n' "$1" >&2
    exit 1
}
# Exercise the actual shared editor, not a setup stub (#554).
eval "$(sed -n '/^set_cfg()/,/^}/p' "$ROOT/tests/e2e-pithead.sh")"
jq() {
    local arg
    for arg in "$@"; do
        [[ "$arg" != *"$(printf '%064d' 0)"* ]] || return 91
    done
    if [ "$mode" = setup-edit-failed ] && [ "${1:-}" = --rawfile ]; then return 1; fi
    command jq "$@"
}
control_test_apply() {
    [ "$1" = apply ] || return 1
    cmp -s "$SAVED_CFG" "$CFG" && return 0 # restoration applies the saved config
    [ "$mode" != setup-apply-failed ] || return 1
    jq -e '
        (if has("tor_socks5") then .DONATION == 0 and .tor_socks5 == "127.0.0.1:9050"
         else .DONATION == 1 end) and
        .ACCESS_TOKEN == ("0" * 64) and .api == "enabled" and .control == "enabled" and
        .watchdog == "enabled" and .max_temp_c == 100 and
        .api_allow_from == "127.0.0.1/32"' "$CFG" >/dev/null
}
xxd() {
    cat >/dev/null
    printf '%064d\n' 0
}
sleep() { SECONDS=$((SECONDS + $1)); }
date() { printf '2026-09-30T00:00:00Z\n'; }
refresh_profile_start() { printf 'profile started\n'; }
refresh_profile_state() { :; }
refresh_profile_finish() { printf 'finish-window elapsed=%s\n' "$((SECONDS - started))"; }
curl() {
    if [ "$1 $2 $3 $4" = '-q --noproxy * -s' ]; then
        [[ "${*: -1}" == */status ]] || return 99
        local probes=0
        if [ -f "$TEST_WINDOW_DIR/$mode-ready" ]; then probes=$(cat "$TEST_WINDOW_DIR/$mode-ready"); fi
        printf '%s' "$((probes + 1))" >"$TEST_WINDOW_DIR/$mode-ready"
        if [ "$mode" = listener-down ] || { [ "$mode" = listener-delayed ] && [ "$probes" -lt 4 ]; }; then
            printf 000
            return 7
        fi
        printf 401
        return 0
    fi
    [[ "$*" != *Bearer* ]] || return 1
    [ "$1 $2 $3 $4 $5" = "-q --noproxy * --config -" ] || return 1
    grep -Eq '^header = "Authorization: Bearer [0-9a-f]{64}"$' || return 1
    local output="" data="" url="" arg temp=100 stamp='2026-09-30T00:00:00Z'
    while [ "$#" -gt 0 ]; do
        arg="$1"
        shift
        case "$arg" in
        -o)
            output="$1"
            shift
            ;;
        -d)
            data="$1"
            shift
            ;;
        http://*) url="$arg" ;;
        esac
    done
    if [ -n "$data" ]; then
        : >"$TEST_WINDOW_DIR/$mode-write-attempt"
        if [ "$mode" = listener-down ] || { [ "$mode" = listener-delayed ] && { [ ! -e "$TEST_WINDOW_DIR/$mode-ready" ] || [ "$(cat "$TEST_WINDOW_DIR/$mode-ready")" -lt 5 ]; }; }; then
            : >"$TEST_WINDOW_DIR/$mode-early-post"
            printf 000
            return 7
        fi
    fi
    if [ -n "$output" ]; then
        if [[ "$data" == *DONATION* ]]; then
            local dval tor
            dval=$(printf '%s' "$data" | jq -r '.DONATION')
            tor=$(jq -r '.tor_socks5 // ""' "$CFG")
            if [ -n "$tor" ] && [ "$dval" != 0 ]; then
                printf '{"error":"refused via the remote control path: DONATION above 0 is refused while Tor is in effect (tor_socks5 is set, or unset on an appliance rig; a donation pool would dial direct; set DONATION to 0 or set tor_socks5 to null); change it locally on the rig with rigforge.sh if intended"}' >"$output"
                printf 400
                return
            fi
            jq --argjson d "$dval" '.DONATION = $d' "$CFG" >"$CFG.tmp"
            mv "$CFG.tmp" "$CFG"
        else
            printf 'POST thermal=%s\n' "$(printf '%s' "$data" | jq -r '.max_temp_c')" >>"$TEST_WINDOW_DIR/$mode-posts"
            if [ "$mode" = rejected ]; then
                printf '{}' >"$output"
                printf 403
                return 0
            fi
        fi
        printf '{"change_id":"0123456789abcdef"}' >"$output"
        if [ "$mode" = substituted ] && [[ "$data" != *DONATION* ]]; then
            LC_ALL=C ls -ld "$output" | cut -c1-10 >"$TEST_WINDOW_DIR/$mode-response-mode"
        fi
        printf 202
    elif [[ "$url" == */status* ]]; then
        printf '{"status":"applied"}'
        local read=settlement
        [ ! -e "$TEST_WINDOW_DIR/$mode-posts" ] || read=status
        if [[ "$mode" = "$read-transport-"* ]]; then
            if [ "$mode" = "$read-transport-failed" ] || [ ! -e "$TEST_WINDOW_DIR/$mode-read" ]; then
                : >"$TEST_WINDOW_DIR/$mode-read"
                printf 'private-transport-detail\n' >&2
                return 18
            fi
        fi
    else
        if [ "$mode" != stale ] && { [ "$mode" != late ] || [ "$((SECONDS - started))" -ge 95 ]; }; then
            temp=99
            [ "$mode" = oldstamp ] || stamp='2026-09-30T00:00:01Z'
        fi
        printf '{"generated_at":"%s","rigforge":{"watchdog":{"max_temp_c":%s}}}' "$stamp" "$temp"
        if [[ "$mode" = summary-transport-* ]]; then
            if [ "$mode" = summary-transport-failed ] || [ ! -e "$TEST_WINDOW_DIR/$mode-read" ]; then
                : >"$TEST_WINDOW_DIR/$mode-read"
                printf 'private-transport-detail\n' >&2
                return 18
            fi
        fi
    fi
}
# Install the real EXIT snapshot/cleanup trap before running any failure case.
source "$ROOT/tests/e2e-hammer.sh"
eval "$(sed -n '/^_cleanup()/,/^}/p; /^snapshot_config()/,/^}/p' "$ROOT/tests/e2e-pithead.sh")"
# shellcheck disable=SC2034 # consumed by the extracted cleanup function
HAMMER_PIDS='' RIG_LOCK_HOLDER="$TEST_WINDOW_DIR/holder"
_restore_xmrig() { :; }
systemctl() { [ "$1" = is-active ]; }
journalctl() { :; }
cp "$CFG" "$CFG.original"
snapshot_config
PLANTED_RESPONSE=""
if [ "$mode" = substituted ]; then
    SENTINEL="$TEST_WINDOW_DIR/sentinel"
    printf 'preserve original bytes\n' >"$SENTINEL"
    rm() {
        command rm "$@"
        if [ "$*" = "-f ${resp:-}" ] && [ -z "$PLANTED_RESPONSE" ]; then
            ln -s "$SENTINEL" "$resp"
            PLANTED_RESPONSE="$resp"
        fi
    }
elif [ "$mode" = allocation-failed ]; then
    mktemp() {
        local n=0
        [ ! -e "$TEST_WINDOW_DIR/$mode-n" ] || n=$(cat "$TEST_WINDOW_DIR/$mode-n")
        n=$((n + 1))
        printf '%s' "$n" >"$TEST_WINDOW_DIR/$mode-n"
        [ "$n" -lt 5 ] && command mktemp "$@"
        [ "$n" -lt 5 ]
    }
fi
phase_control
_cleanup
trap - EXIT
cmp "$CFG" "$CFG.original"
if [ "$mode" = substituted ]; then
    [ -n "$PLANTED_RESPONSE" ] || bad "response substitution fixture did not run"
    command rm -f "$PLANTED_RESPONSE"
    [ "$(cat "$SENTINEL")" = 'preserve original bytes' ] || bad "substituted response pathname overwrote sentinel"
    [ "$(cat "$TEST_WINDOW_DIR/$mode-response-mode")" = '-rw-------' ] || bad "thermal response file was not secured"
    printf 'substituted response pathname preserved sentinel\n'
fi
