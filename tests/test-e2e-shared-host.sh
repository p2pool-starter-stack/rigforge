#!/usr/bin/env bash
# shellcheck disable=SC1091,SC2034,SC2329
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
D=$(mktemp -d)
trap 'rm -rf "$D"' EXIT
FAIL=0
check() {
    local label="$1"
    shift
    if "$@" >/dev/null 2>&1; then
        echo "PASS: $label"
    else
        echo "FAIL: $label"
        FAIL=1
    fi
}
absent() { [ ! -e "$1" ]; }
holds() { [ "$(cat "$1" 2>/dev/null)" = "$2" ]; }

source "$ROOT/tests/e2e-shared-host.sh"
systemctl() { printf '%s\n' "$*" >>"$D/systemctl"; }
sleep() { :; }
RIGFORGE=true

rig() {
    rm -rf "$D/w" "$D/guard" "$D/systemctl"
    W="$D/w"
    mkdir -p "$W/xmrig/build"
    echo old >"$W/xmrig/build/xmrig"
    _SHARED_SAVED="$W/.saved"
    _SHARED_GUARD="$D/guard"
}
rebuild() {
    echo new >"$W/xmrig/build/xmrig"
    echo rebuilt >"$W/build.log"
    echo allow >"$D/guard"
    mkdir "$W/xmrig-new"
}

for lost in archives build.log.absent root-guard.absent tree; do
    rig
    mkdir "$W/xmrig-keep"
    _shared_host_save_build "$W"
    rm -rf "${_SHARED_SAVED:?}/$lost"
    rebuild
    _shared_host_restore_build >"$D/out" 2>&1
    rc=$?
    check "a copy without $lost is refused" [ "$rc" != 0 ]
    check "a copy without $lost keeps the existing archive" [ -d "$W/xmrig-keep" ]
    check "a copy without $lost keeps the live guard record" holds "$D/guard" allow
    check "a copy without $lost keeps the live build" holds "$W/xmrig/build/xmrig" new
    check "a copy without $lost keeps itself" [ -d "$_SHARED_SAVED" ]
done

rig
echo '{}' >"$W/xmrig/build/config.json"
_shared_host_save_build "$W"
check "the saved copy is not mistaken for a worker tree" \
    eval '[ "$(find "$W" -path "*/xmrig/build/config.json")" = "$W/xmrig/build/config.json" ]'
rebuild
echo 4242 >"$_SHARED_SAVED/upgrades"
check "restore from a complete copy succeeds" _shared_host_restore_build
check "the original build is back" holds "$W/xmrig/build/xmrig" old
check "an initially absent build.log is absent again" absent "$W/build.log"
check "an initially absent guard record is absent again" absent "$D/guard"
check "an archive made by the run is removed from an empty manifest" absent "$W/xmrig-new"
check "the used copy is removed" absent "$_SHARED_SAVED"
check "only the recorded upgrade's build units are stopped" \
    holds "$D/systemctl" "stop rigforge-build-4242-cmake.service rigforge-build-4242-make.service"

rig
echo before >"$W/build.log"
echo kept >"$D/guard"
mkdir "$W/xmrig-keep"
_shared_host_save_build "$W"
rebuild
for broken in tree build.log root-guard; do
    cp() {
        case "$2" in */"$broken") return 1 ;; *) command cp "$@" ;; esac
    }
    check "a failed copy back of $broken fails the restore" eval '! _shared_host_restore_build'
    unset -f cp
    check "a failed copy back of $broken keeps the recovery copy" holds "$_SHARED_SAVED/tree/build/xmrig" old
done
check "a second restore then succeeds" _shared_host_restore_build
check "the original build.log is back" holds "$W/build.log" before
check "the original guard record is back" holds "$D/guard" kept
check "an existing archive stays" [ -d "$W/xmrig-keep" ]

rig
_shared_host_save_build "$W"
printf '#!/bin/sh\n[ "$1" = upgrade ] || exit 0\nfor i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do /bin/sleep 1; done\n' >"$D/upgrade"
chmod +x "$D/upgrade"
RIGFORGE="$D/upgrade" WLOG="$D/wlog" OURS=1
pgrep() {
    {
        echo "111 systemd-run --quiet --unit=rigforge-build-999999999-make x"
        [ "$OURS" = 0 ] || echo "222 /usr/bin/systemd-run --quiet --unit=rigforge-build-$_SHARED_PID-make x"
    } | awk -v re="$2" '{ pid = $1; sub(/^[^ ]+ /, ""); if ($0 ~ re) print pid }'
}
check "the running make of this upgrade is found" _shared_host_upgrade_to_make "$D/log"
check "another build's client is not picked" [ "$_SHARED_CLIENT" = 222 ]
check "the unit is named after this upgrade" [ "$_SHARED_UNIT" = "rigforge-build-$_SHARED_PID-make.service" ]
check "the upgrade is recorded for cleanup" holds "$_SHARED_SAVED/upgrades" "$_SHARED_PID"
echo new >"$W/xmrig/build/xmrig"
check "a restore is refused while this upgrade still runs" eval '! _shared_host_restore_build'
check "the running upgrade's tree is not replaced" holds "$W/xmrig/build/xmrig" new
kill "$_SHARED_PID" 2>/dev/null
wait "$_SHARED_PID" 2>/dev/null
check "the restore succeeds once the upgrade has ended" _shared_host_restore_build
_shared_host_save_build "$W"

OURS=0 RIGFORGE=true
check "only another build running is not a match" eval '! _shared_host_upgrade_to_make "$D/log"'
check "no client is left to signal" [ -z "$_SHARED_CLIENT" ]
wait "$_SHARED_PID" 2>/dev/null

journalctl() {
    printf '{"UNIT":"rigforge-build-%s-make.service","MESSAGE":"Deactivated successfully."}\n' 7 70
}
check "the journal rows are this upgrade's only" \
    [ "$(_shared_host_build_journal 0 7)" = "rigforge-build-7-make.service job=- Deactivated successfully." ]

exit "$FAIL"
