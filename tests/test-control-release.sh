#!/usr/bin/env bash
# shellcheck disable=SC1090,SC2034,SC2329
set -uo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
SCRIPT="$ROOT/rigforge.sh"
PASS=0
FAIL=0
ok() {
    PASS=$((PASS + 1))
    printf '  ok %s\n' "$1"
}
bad() {
    FAIL=$((FAIL + 1))
    printf '  FAIL %s\n      %s\n' "$1" "$2"
}
assert_eq() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "expected [$3], got [$2]"; fi; }
SANDBOX=$(mktemp -d)
trap 'rm -rf "$SANDBOX"' EXIT
STUBS="$SANDBOX/stubs"
mkdir -p "$STUBS"
printf '#!/bin/sh\ncase "$*" in *"%%u:%%g:%%a:%%h"*) echo 0:0:600:1 ;; *"%%u:%%g:%%a"*) echo 0:0:700 ;; *) /usr/bin/stat "$@" ;; esac\n' >"$STUBS/stat"
chmod +x "$STUBS/stat"
export RIGFORGE_CONTROL_LOCK="$SANDBOX/control.lock"
echo "== unit: control_release — a staged release re-keys config.json, revokes the old token and stops the receiver (#681) =="
OLD_TOK=$(printf 'o%.0s' $(seq 32))
crl_run() {
    local d="$SANDBOX/crl-run" mode="$1"
    rm -rf "$d" "$SANDBOX/crl-proc"
    mkdir -p "$d/state/spool" "$d/lib" "$d/worker"
    mkdir -m 700 "$SANDBOX/crl-proc"
    jq -n --arg t "$OLD_TOK" '{pools: [{url: "h:3333"}], ACCESS_TOKEN: $t, ACCESS_TOKENS: {bench: "named-tok"}, api: "enabled", api_allow_from: "10.0.0.5", control: "enabled", control_upgrade: "enabled", watchdog: "enabled"}' >"$d/config.json"
    [ "$mode" = none ] || printf '%s\n' "${CRL_BODY:-{\"release\":true\}}" >"$d/state/spool/release-${CRL_CID:-0123456789abcdef}.json"
    printf '{"pools":[{"url":"h:4444"}]}\n' >"$d/state/spool/pending-aaaaaaaaaaaaaaaa.json"
    printf '{"version":"v9.9.9"}\n' >"$d/state/spool/upgrade-bbbbbbbbbbbbbbbb.json"
    printf '{"restart":true}\n' >"$d/state/spool/restart-cccccccccccccccc.json"
    printf '{}\n' >"$d/state/spool/update-dddddddddddddddd.json"
    [ "$mode" != updatecheck ] || printf '{}\n' >"$d/state/spool/update-check-ffffffffffffffff.json"
    printf '{}\n' >"$SANDBOX/crl-proc/eeeeeeeeeeeeeeee.json"
    (
        source "$SCRIPT"
        OS_TYPE=Linux
        SCRIPT_DIR="$d"
        CONFIG_JSON="$d/config.json"
        RIGFORGE_STATE="$d"
        RIGFORGE_CONTROL_STATE="$d/state"
        RIGFORGE_CONTROL_PROCESSING="$SANDBOX/crl-proc"
        sudo() { echo "$*" >>"$d/sudo"; }
        _fsync_paths() { [ "$mode" != fsyncfail ] || [ "$1" != "$d/config.json" ]; }
        _stop_control_receiver() {
            echo "stop:$(ls "$d/state/spool" | wc -l | tr -d ' ')" >>"$d/order"
            [ "$mode" != stopfail ]
        }
        parse_config() {
            [ "$mode" != badcand ] || [ "$CONFIG_JSON" = "$d/config.json" ]
        }
        _control_do_apply() {
            echo "apply:$(jq -r '.ACCESS_TOKEN + "|" + .control + "|" + .api_allow_from + "|" + .control_upgrade' "$d/config.json")" >>"$d/order"
            [ "$mode" != applyfail ]
        }
        control_apply() { echo "control_apply:${RIGFORGE_CONTROL_VERB:-none}" >>"$d/order"; }
        od() {
            if [ "$mode" = mintfail ]; then
                echo abc
                return 0
            fi
            command od "$@"
        }
        mv() {
            if [ "$mode" = writefail ]; then
                case "$*" in *released-token*) return 1 ;; esac
            fi
            command mv "$@"
        }
        rm() {
            if [ "$mode" = dropfail ]; then
                case "$*" in *update-*) return 1 ;; esac
            fi
            command rm "$@"
        }
        if [ "$mode" = createfail ]; then
            _state_dir() { printf '%s' "$d/missing"; }
        fi
        _rg_config_snapshot() {
            [ "$mode" != snapfail ] || return 1
            [ "$mode" != second ] || printf '{"release":true}\n' >"$d/state/spool/release-ffffffffffffffff.json"
            mkdir -p "${1%/*}" && cat "$CONFIG_JSON" >"$1"
        }
        [ "$mode" != jqfail ] || printf '{bad' >"$d/config.json"
        set +e
        PATH="$STUBS:$PATH" control_release_then_apply >/dev/null 2>"$d/err"
    )
}
crl_cfg() { jq -r "$1" "$SANDBOX/crl-run/config.json"; }
crl_status() { jq -r "$1" "$SANDBOX/crl-run/state/status.json" 2>/dev/null; }
crl_run ok
NEW_TOK=$(cat "$SANDBOX/crl-run/released-token" 2>/dev/null)
assert_eq "release: records an applied outcome carrying the release verb" "$(crl_status .status)|$(crl_status .verb)" "applied|release"
assert_eq "release: the minted token is 64 hex chars, differs from the old one, and is the config's ACCESS_TOKEN" "$([[ "$NEW_TOK" =~ ^[0-9a-f]{64}$ ]] && [ "$NEW_TOK" != "$OLD_TOK" ] && [ "$(crl_cfg .ACCESS_TOKEN)" = "$NEW_TOK" ] && echo y || echo n)" "y"
assert_eq "release: the documented local file is mode 600" "$(ls -l "$SANDBOX/crl-run/released-token" | cut -c1-10)" "-rw-------"
assert_eq "release: the coordinator pin and control trust are cleared, named tokens kept" "$(crl_cfg '[.api_allow_from, .control, .control_upgrade, .ACCESS_TOKENS.bench] | join("|")')" "|disabled|disabled|named-tok"
assert_eq "release: every other key is untouched" "$(crl_cfg '[.pools[0].url, .api, .watchdog] | join("|")')" "h:3333|enabled|enabled"
assert_eq "release: the old config is snapshotted, and the old token is in no status record" "$(grep -l "$OLD_TOK" "$SANDBOX"/crl-run/config-backups/*.json 2>/dev/null | wc -l | tr -d ' ')|$(grep -rl "$OLD_TOK\|$NEW_TOK" "$SANDBOX/crl-run/state" 2>/dev/null | wc -l | tr -d ' ')" "1|0"
assert_eq "release: the receiver is stopped while the old-token requests are still staged, then they are dropped and the re-keying apply runs, and the ordinary apply does not follow" "$(tr '\n' ' ' <"$SANDBOX/crl-run/order")" "stop:4 apply:$NEW_TOK|disabled||disabled "
assert_eq "release: a staged update of the old token is dropped, but an update already claimed for running is left alone" "$([ -e "$SANDBOX/crl-proc/eeeeeeeeeeeeeeee.json" ] && echo kept || echo gone)|$(ls "$SANDBOX/crl-run/state/spool/update-"* 2>/dev/null | wc -l | tr -d ' ')" "kept|0"
assert_eq "release: requests staged with the old token are dropped, and the spool and in-flight marker are clear" "$(ls "$SANDBOX/crl-run/state/spool" | wc -l | tr -d ' ')|$(find "$SANDBOX/crl-run/state" -maxdepth 1 -name 'active-*' | wc -l | tr -d ' ')" "0|0"
crl_run applyfail
assert_eq "release: an apply that does not complete is failed, never applied, and the revocation stays in force" "$(crl_status .status)|$(crl_cfg .ACCESS_TOKEN | grep -c "^$OLD_TOK$")|$(grep -c 'restart rigforge-api.service' "$SANDBOX/crl-run/sudo")" "failed|0|1"
CRL_BODY='{"release":false}' crl_run ok
assert_eq "release: a malformed staged body is rejected and changes nothing" "$(crl_status .status)|$(crl_cfg .ACCESS_TOKEN)|$([ -e "$SANDBOX/crl-run/released-token" ] && echo token || echo none)" "rejected|$OLD_TOK|none"
CRL_CID=ZZZZ crl_run ok
assert_eq "release: a malformed change id is rejected and changes nothing" "$(crl_cfg .ACCESS_TOKEN)|$([ -e "$SANDBOX/crl-run/released-token" ] && echo token || echo none)" "$OLD_TOK|none"
crl_run badcand
assert_eq "release: a re-keyed config that does not parse is refused with the old token intact" "$(crl_status .status)|$(crl_cfg .ACCESS_TOKEN)|$([ -e "$SANDBOX/crl-run/released-token" ] && echo token || echo none)" "failed|$OLD_TOK|none"
crl_run none
assert_eq "release: with nothing staged nothing is re-keyed and the normal apply still runs" "$(crl_cfg .ACCESS_TOKEN)|$(tr '\n' ' ' <"$SANDBOX/crl-run/order")" "$OLD_TOK|control_apply:none "
crl_run stopfail
assert_eq "release: a receiver that cannot be stopped is reported failed, never applied, and no apply runs" "$(crl_status .status)|$(tr '\n' ' ' <"$SANDBOX/crl-run/order")|$(crl_cfg .ACCESS_TOKEN | grep -c "^$OLD_TOK$")" "failed|stop:4 |0"
assert_eq "release: even then the requests staged with the old token are dropped" "$(ls "$SANDBOX/crl-run/state/spool" | wc -l | tr -d ' ')" "0"
crl_run dropfail
assert_eq "release: a staged update that cannot be removed fails the release while the re-key stays in force" "$(crl_status .status)|$(crl_cfg .ACCESS_TOKEN | grep -c "^$OLD_TOK$")|$(ls "$SANDBOX/crl-run/state/spool/update-"* 2>/dev/null | wc -l | tr -d ' ')|$(ls "$SANDBOX/crl-run/state/spool" | wc -l | tr -d ' ')|$(tr '\n' ' ' <"$SANDBOX/crl-run/order")" "failed|0|1|1|stop:4 apply:$(cat "$SANDBOX/crl-run/released-token")|disabled||disabled "
crl_run fsyncfail
assert_eq "release: a flush failure after the config is installed keeps the new token file and still revokes" "$(crl_status .status)|$([ "$(cat "$SANDBOX/crl-run/released-token")" = "$(crl_cfg .ACCESS_TOKEN)" ] && echo match || echo drift)" "applied|match"
CRL_BODY='{"release":false}' crl_run ok
assert_eq "release: the apply that follows a rejected release records no release verb" "$(tr '\n' ' ' <"$SANDBOX/crl-run/order")" "control_apply:none "
crl_run second
assert_eq "release: a second release staged with the old token during the re-key is dropped, not left to fire later" "$(crl_status .status)|$(ls "$SANDBOX/crl-run/state/spool" | wc -l | tr -d ' ')" "applied|0"
crl_run updatecheck
assert_eq "release: a staged update check is dropped with the other requests of the old token (#700)" "$(crl_status .status)|$(head -n1 "$SANDBOX/crl-run/order")|$(ls "$SANDBOX/crl-run/state/spool" | wc -l | tr -d ' ')" "applied|stop:5|0"
for m in mintfail writefail createfail jqfail snapfail; do
    crl_run "$m"
    assert_eq "release: $m fails closed - the old token stays in force and no token file is left" "$(crl_status .status)|$([ "$m" = jqfail ] || crl_cfg .ACCESS_TOKEN)|$(ls "$SANDBOX"/crl-run/released-token* 2>/dev/null | wc -l | tr -d ' ')|$(tr '\n' ' ' <"$SANDBOX/crl-run/order" 2>/dev/null)" "failed|$([ "$m" = jqfail ] || echo "$OLD_TOK")|0|control_apply:none "
done
[ "$FAIL" -eq 0 ]
