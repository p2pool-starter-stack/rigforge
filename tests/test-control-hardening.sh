#!/usr/bin/env bash
# shellcheck disable=SC1090,SC2034
set -euo pipefail
command -v flock >/dev/null || exit 0 # Linux-only consumer; Linux CI carries the coverage.
SCRIPT="$1"
D=$(mktemp -d)
trap 'rm -rf "$D"' EXIT
source "$SCRIPT"
if ! command -v python3 >/dev/null; then _fsync_paths() { :; }; fi

export RIGFORGE_CONTROL_LOCK="$D/control.lock"
flock -x "$RIGFORGE_CONTROL_LOCK" sh -c 'touch "$1"; while [ ! -e "$2" ]; do sleep .02; done' _ "$D/locked" "$D/release" &
HOLDER=$!
while [ ! -e "$D/locked" ]; do
    kill -0 "$HOLDER" 2>/dev/null || {
        wait "$HOLDER"
        exit 1
    }
    sleep .02
done
RIGFORGE_HOME="$D" bash "$SCRIPT" control-apply >/dev/null 2>&1 &
P1=$!
RIGFORGE_HOME="$D" bash "$SCRIPT" control-upgrade >/dev/null 2>&1 &
P2=$!
sleep .1
kill -0 "$P1" "$P2"
touch "$D/release"
wait "$HOLDER"
set +e
wait "$P1"
R1=$?
wait "$P2"
R2=$?
set -e
[ "$R1" -ne 0 ] && [ "$R2" -ne 0 ]

mkdir -p "$D/state/spool" "$D/target"
printf '1.0.0' >"$D/VERSION"
printf '{"pools":[{"url":"h:3333"}]}' >"$D/config.json"
printf '{"version":"v9.9.9"}' >"$D/state/spool/upgrade-abc123def4567890.json"
before=$(ls -ld "$D/target")
ln -s "$D/target" "$D/processing"
OS_TYPE=Linux SCRIPT_DIR="$D" CONFIG_JSON="$D/config.json" RIGFORGE_CONTROL_STATE="$D/state" RIGFORGE_CONTROL_PROCESSING="$D/processing" control_upgrade >/dev/null 2>&1
[ "$(jq -r .status "$D/state/status.json")" = failed ]
[ "$before" = "$(ls -ld "$D/target")" ]
printf '{"DONATION":2}' >"$D/state/spool/pending-fedcba9876543210.json"
OS_TYPE=Linux SCRIPT_DIR="$D" CONFIG_JSON="$D/config.json" RIGFORGE_CONTROL_STATE="$D/state" RIGFORGE_CONTROL_PROCESSING="$D/processing" control_apply >/dev/null 2>&1
[ "$(jq -r '.status + ":" + .change_id' "$D/state/status.json")" = failed:fedcba9876543210 ]

rm "$D/processing"
mkdir -m 700 "$D/processing"
for stat_result in 0:0:755 1:0:700; do
    printf '{"version":"v9.9.9"}' >"$D/state/spool/upgrade-abc123def4567890.json"
    stat() { printf '%s\n' "$stat_result"; }
    OS_TYPE=Linux SCRIPT_DIR="$D" CONFIG_JSON="$D/config.json" RIGFORGE_CONTROL_STATE="$D/state" RIGFORGE_CONTROL_PROCESSING="$D/processing" control_upgrade >/dev/null 2>&1
    [ "$(jq -r .status "$D/state/status.json")" = failed ]
done

rm -rf "$D/processing"
mkdir -m 700 "$D/processing"
printf '{"DONATION":2}' >"$D/state/spool/pending-fedcba9876543210.json"
stat() { printf '0:0:700\n'; }
_control_commit() { [ "$1" = "$D/processing/fedcba9876543210.json" ] && [ ! -e "$D/state/spool/pending-fedcba9876543210.json" ] && printf 'committed backup'; }
_control_fast_path_eligible() { return 1; }
_control_do_apply() { return 0; }
_sweep_config_backups() { :; }
OS_TYPE=Linux SCRIPT_DIR="$D" CONFIG_JSON="$D/config.json" RIGFORGE_CONTROL_STATE="$D/state" RIGFORGE_CONTROL_PROCESSING="$D/processing" control_apply >/dev/null 2>&1
[ "$(jq -r .status "$D/state/status.json")" = applied ]
[ ! -e "$D/processing/fedcba9876543210.json" ]

export RIGFORGE_CONTROL_PROCESSING="$D/processing"
for kind in directory fifo; do
    src="$D/state/spool/pending-$kind.json"
    [ "$kind" = directory ] && mkdir "$src" || mkfifo "$src"
    ! _control_claim_staged "$src" "$kind" >/dev/null
done
printf '{"DONATION":2}' >"$D/state/spool/pending-frozen.json"
exec 7<>"$D/state/spool/pending-frozen.json"
frozen=$(_control_claim_staged "$D/state/spool/pending-frozen.json" frozen)
printf '{"DONATION":99}' >&7
exec 7>&-
[ "$(jq -r .DONATION "$frozen")" = 2 ]

run_verb() {
    OS_TYPE=Linux SCRIPT_DIR="$D" CONFIG_JSON="$D/config.json" RIGFORGE_CONTROL_STATE="$2" RIGFORGE_CONTROL_PROCESSING="$D/processing" "$1" 2>&1
}
count() { ls -A "$1" | wc -l | tr -d ' '; }
held=$(count "$D/processing")
mkdir -p "$D/lnk-state" "$D/spooltarget"
printf '{"DONATION":2}' >"$D/spooltarget/pending-aaaaaaaaaaaaaaaa.json"
printf '{"DONATION":3}' >"$D/spooltarget/pending-bbbbbbbbbbbbbbbb.json"
printf '{"version":"v9.9.9"}' >"$D/spooltarget/upgrade-abc123def4567890.json"
ln -s "$D/spooltarget" "$D/lnk-state/spool"
for verb in control_apply control_upgrade; do
    [[ "$(run_verb "$verb" "$D/lnk-state")" == *"not taken from the spool"* ]]
    [ ! -e "$D/lnk-state/status.json" ]
    [ "$(count "$D/spooltarget")" = 3 ]
    [ "$(count "$D/processing")" = "$held" ]
done
mkdir -p "$D/file-state"
printf 'plain' >"$D/file-state/spool"
for verb in control_apply control_upgrade; do
    [[ "$(run_verb "$verb" "$D/file-state")" == *"not taken from the spool"* ]]
    [ "$(cat "$D/file-state/spool")" = plain ]
    [ ! -e "$D/file-state/status.json" ]
done
mkdir -p "$D/dangling-state"
ln -s "$D/nowhere" "$D/dangling-state/spool"
for verb in control_apply control_upgrade; do
    [[ "$(run_verb "$verb" "$D/dangling-state")" == *"not taken from the spool"* ]]
done
mkdir -p "$D/empty-state" "$D/bare-state/spool"
printf '{"version":"v9.9.9"}' >"$D/bare-state/spool/upgrade-abc123def4567890.json"
for st in empty-state bare-state; do
    [[ "$(run_verb control_apply "$D/$st")" == *"nothing staged"* ]]
    [ ! -e "$D/$st/status.json" ]
done
[[ "$(run_verb control_upgrade "$D/empty-state")" == *"nothing staged"* ]]
[ ! -e "$D/empty-state/status.json" ]
rm -f "$D/state/status.json"
printf 'keep' >"$D/outside-keep"
ln -s "$D/outside-keep" "$D/state/spool/pending-0000000000000001.json"
touch -h -t 202001010000 "$D/state/spool/pending-0000000000000001.json"
printf '{"DONATION":4}' >"$D/state/spool/pending-0000000000000002.json"
touch -t 202001020000 "$D/state/spool/pending-0000000000000002.json"
printf '{"version":"v9.9.9"}' >"$D/state/spool/upgrade-abc123def4567890.json"
printf '{"DONATION":2}' >"$D/state/spool/pending-fedcba9876543210.json"
ln -s "$D/state" "$D/state-link"
run_verb control_apply "$D/state-link" >/dev/null
[ "$(jq -r '.status + ":" + .change_id' "$D/state/status.json")" = applied:fedcba9876543210 ]
[ "$(cat "$D/outside-keep")" = keep ]
[ "$(ls "$D/state/spool")" = upgrade-abc123def4567890.json ]

take_case() {
    TAKE="$D/take-$1"
    mkdir -p "$TAKE/spool" "$TAKE/pending"
    rm -f "$D/processing"/*
    printf '{"max_temp_c":80}' >"$TAKE/spool/pending-1111111111111111.json"
    touch -t 202001010000 "$TAKE/spool/pending-1111111111111111.json"
    printf '{"DONATION":8}' >"$TAKE/spool/pending-2222222222222222.json"
    ${2:-:}
    (${3:-:} && _control_spool_take "$TAKE/spool" pending "$TAKE" "$TAKE/status.json" '?') >"$TAKE/out" 2>/dev/null
}
take_case plain
[ "$(head -1 "$TAKE/out")" = 2222222222222222 ]
[ "$(jq -r '.status + .reason' "$TAKE/changes/1111111111111111.json")" = "supersededsuperseded by 2222222222222222" ]
[ ! -e "$TAKE/changes/2222222222222222.json" ]
eval "$(declare -f _control_drain_superseded | sed '1s/.*/_real_drain ()/')"
late_hook() {
    _control_drain_superseded() {
        printf '{"DONATION":9}' >"$TAKE/spool/pending-3333333333333333.json"
        _real_drain "$@"
    }
}
take_case late : late_hook
[ "$(head -1 "$TAKE/out")" = 2222222222222222 ]
[ -e "$TAKE/spool/pending-3333333333333333.json" ] && [ ! -e "$TAKE/changes/3333333333333333.json" ] && [ ! -e "$TAKE/changes/2222222222222222.json" ]
forge_seed() {
    printf '{"DONATION":9}' >"$TAKE/spool/$(printf 'pending-zz\npending-3333333333333333.json')"
    mkdir "$TAKE/spool/pending-5555555555555555.json"
    : >"$TAKE/spool/pending-5555555555555555.json/pending-2222222222222222.json"
    touch -t 202001010000 "$TAKE"/spool/pending-zz* "$TAKE/spool/pending-5555555555555555.json"
}
take_case forge forge_seed
[ "$(head -1 "$TAKE/out")" = 2222222222222222 ]
[ ! -e "$TAKE/changes/3333333333333333.json" ] && [ ! -e "$TAKE/changes/2222222222222222.json" ]
