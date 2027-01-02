#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
D=$(mktemp -d)
trap 'rm -rf "$D"' EXIT
source "$ROOT/tests/e2e-pithead-control.sh"
CFG="$D/config.json"
export E2E_APPLIANCE_POLICY_DROPIN="$D/units/policy.conf"
phase() { :; }
ok() { printf '%s\n' "$1"; }
bad() {
    printf '%s\n' "$1" >&2
    exit 1
}
systemctl() {
    [ "$1" = daemon-reload ] || return 1
    printf 'reload\n' >>"$D/reloads"
}
sha256sum() { cksum "$@"; }
sleep() { :; }
_control_curl() {
    local output="" request="" arg url=""
    shift
    while [ "$#" -gt 0 ]; do
        arg="$1"
        shift
        case "$arg" in
        -o)
            output="$1"
            shift
            ;;
        --data-binary)
            request="${1#@}"
            shift
            ;;
        http://*) url="$arg" ;;
        esac
    done
    if [ -n "$output" ]; then
        jq -e '.pools == [{url:"pool.example:3333"}] and .watchdog_interval_min == 6' "$request" >/dev/null || return 1
        grep -qx 'Environment=RIGFORGE_APPLIANCE=1' "$E2E_APPLIANCE_POLICY_DROPIN" || return 1
        printf '{"change_id":"0123456789abcdef"}' >"$output"
        [ "$mode" != refused ] && printf 202 || printf 403
    elif [[ "$url" == */status* ]]; then
        case "$mode" in
        applied) printf '{"status":"applied"}' ;;
        wrong-reason) printf '{"status":"rejected","reason":"other"}' ;;
        timeout) printf '{"status":"pending"}' ;;
        *)
            [ "$mode" != mutated ] || printf '{} ' >"$CFG"
            printf '{"status":"rejected","reason":"rejected appliance-pools-read-only:change rig.json"}'
            [ "$mode" != cut ] || return 18
            ;;
        esac
    else return 1; fi
}
for mode in success refused applied wrong-reason timeout mutated cut; do
    printf '{"pools":[{"url":"pool.example:3333"}]}' >"$CFG"
    : >"$D/reloads"
    rc=0
    (appliance_pool_refusal synthetic 8082) >"$D/$mode.log" 2>&1 || rc=$?
    if [ "$mode" = success ]; then
        [ "$rc" = 0 ]
        grep -q 'appliance pool edit rejected with ownership reason and config unchanged' "$D/$mode.log"
    else
        [ "$rc" != 0 ]
    fi
    [ ! -e "$E2E_APPLIANCE_POLICY_DROPIN" ]
    [ "$(wc -l <"$D/reloads" | tr -d ' ')" = 2 ]
done
systemctl() {
    case "$1" in
    show) printf x >>"$D/$mode.starts" && wc -c <"$D/$mode.starts" | tr -d ' ' ;;
    *) return 0 ;;
    esac
}
_control_curl() {
    if [ "$4" = -o ] || [ "$3" = -o ]; then
        printf '{"change_id":"0123456789abcdef"}' >"$D/restart-response"
        cp "$D/restart-response" "$resp"
        printf x >>"$D/$mode.posts"
        [ "$(wc -c <"$D/$mode.posts")" -gt 1 ] && printf 409 || printf 202
        return 0
    fi
    printf '{"status":"applied"}'
    [ "$mode" != restart-cut ] || return 18
}
for mode in restart restart-cut; do
    rc=0
    (control_restart_leg synthetic 8082) >"$D/$mode.log" 2>&1 || rc=$?
    [ "$mode" = restart ] && [ "$rc" = 0 ] || grep -q "did not reach 'applied' within 300s" "$D/$mode.log"
done
sleep() { SECONDS=$((SECONDS + $1)); }
_control_curl() {
    local url="${!#}"
    case "$url" in
    */update-check)
        if [[ "$*" == *' -d null '* ]]; then
            [ "$mode" = check-dropped ] && printf 000 || printf 400
        else
            printf '{"change_id":"0123456789abcdef"}' >"$resp"
            [ "$mode" = check-refused ] && printf 403 || printf 202
        fi
        ;;
    */update)
        [[ "$*" == *'{"coordinator_version":"0.0.1"}'* ]] || return 1
        printf x >>"$D/$mode.updates"
        if [ "$(wc -c <"$D/$mode.updates")" -eq 1 ]; then
            printf '{"error":"an update check is already in flight"}' >"$resp"
            [ "$mode" = check-overlap ] && printf 202 || printf 409
        else
            printf '{"change_id":"fedcba9876543210"}' >"$resp"
            [ "$mode" = check-held ] && printf 409 || printf 202
        fi
        ;;
    */update/status)
        case "$mode" in
        check-listing) printf '{"change_id":"0123456789abcdef","status":"applied","update_check":{"kind":"standalone","os":null,"rigforge":{"available":"1.21.0"}}}' ;;
        check-direct) printf '{"change_id":"0123456789abcdef","status":"failed","reason":"the RigForge release listing could not be read; nothing was changed"}' ;;
        *) printf '{"change_id":"0123456789abcdef","status":"failed","reason":"the RigForge release listing could not be read through tor_socks5 (no direct fallback); nothing was changed"}' ;;
        esac >"$resp"
        ;;
    *=0123456789abcdef)
        case "$mode" in
        check-listing) printf '{"status":"applied"}' ;;
        check-pending) printf '{"status":"pending"}' ;;
        *) printf '{"status":"failed"}' ;;
        esac
        ;;
    *=fedcba9876543210) [ "$mode" = check-installed ] && printf '{"status":"applied"}' || printf '{"status":"rejected"}' ;;
    *) return 1 ;;
    esac
}
while IFS='|' read -r mode want; do
    rc=0
    (control_update_check_leg synthetic 8082) >"$D/$mode.log" 2>&1 </dev/null || rc=$?
    grep -qF -- "$want" "$D/$mode.log"
    case "$mode" in check | check-listing) [ "$rc" = 0 ] ;; *) [ "$rc" != 0 ] ;; esac
done <<'EOF'
check|POST /update is accepted again after the check
check-listing|POST /update is accepted again after the check
check-dropped|with a null body returned HTTP '000'
check-refused|POST /update-check returned HTTP '403'
check-overlap|while a check was in flight returned HTTP '202'
check-direct|ended 'failed' without a standalone answer or the tor_socks5 refusal
check-pending|ended 'pending' without a standalone answer or the tor_socks5 refusal
check-held|POST /update after the check returned HTTP '409'
check-installed|ended 'applied' on an install that is not an appliance image
EOF
release_token=$(printf '%064d' 7)
printf '{"ACCESS_TOKEN":"%s","control":"disabled","api_allow_from":""}' "$release_token" >"$CFG"
systemctl() { [[ "$*" != *control-apply* ]]; }
stat() { printf 600; }
cat() { if [[ "$*" == */released-token ]]; then printf '%s' "$release_token"; else command cat "$@"; fi; }
jq() { if [[ "$*" == *status.json* ]]; then printf applied; else command jq "$@"; fi; }
_control_curl() {
    case "$*" in
    *"-o /dev/null"*"/release"*) printf 401 ;;
    *"/release"*) printf '{"change_id":"0123456789abcdef"}' >"$resp" && printf 202 ;;
    *"-w "*) if [ "$1" = "$release_token" ]; then printf 200; else printf 401; fi ;;
    *) printf '{"hashrate":{"total":[1]}}' && [ "$mode" != release-cut ] || return 18 ;;
    esac
}
api8080() { _control_curl "$release_token" "$@" || true; }
for mode in release release-cut; do
    (control_release_leg old-token 8082 8081) >"$D/$mode.log" 2>&1 || true
done
grep -q '^the miner is active after the release' "$D/release.log"
grep -q '^the miner is not active, or :8080' "$D/release-cut.log"
printf 'appliance pool control harness: PASS\n'
