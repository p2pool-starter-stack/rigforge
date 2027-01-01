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
systemctl() {
    if [ "$1" = show ]; then
        case "$2" in "$UP_UNIT") echo active ;; "$LOST_UNIT") return 1 ;; *) echo inactive ;; esac
    else
        printf '%s\n' "$*" >>"$D/systemctl"
    fi
}
UP_UNIT="" LOST_UNIT=""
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

for lost in archives upgrades build.log.absent root-guard.absent tree; do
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

refuses() {
    local label="$1" rc
    _shared_host_restore_build >"$D/out" 2>&1
    rc=$?
    check "$label refuses the restore" [ "$rc" != 0 ]
    check "$label leaves the live build" holds "$W/xmrig/build/xmrig" new
    check "$label leaves the guard record" holds "$D/guard" allow
    check "$label leaves the archives" eval '[ -d "$W/xmrig-keep" ] && [ -d "$W/xmrig-new" ]'
    check "$label keeps the saved build" holds "$_SHARED_SAVED/tree/build/xmrig" old
}
rig
mkdir "$W/xmrig-keep"
_shared_host_save_build "$W"
rebuild
echo 4242 >"$_SHARED_SAVED/upgrades"
ps() { return 1; }
refuses "a failed process lookup"
ps() {
    echo "$$ bash"
    return 1
}
refuses "a process lookup that fails partway"
ps() { :; }
refuses "an empty process list"
unset -f ps
RIGFORGE=false
refuses "a failed miner stop"
RIGFORGE=true
UP_UNIT=xmrig
refuses "a miner still active after the stop"
UP_UNIT="" LOST_UNIT=xmrig
refuses "an unreadable miner state"
LOST_UNIT=""
for step in cmake make; do
    UP_UNIT="rigforge-build-4242-$step.service"
    refuses "a $step unit still active"
done
UP_UNIT=""
cat() {
    case "$1" in */upgrades) return 1 ;; *) command cat "$@" ;; esac
}
refuses "an unreadable upgrade record"
unset -f cat
grep() { return 2; }
refuses "a failed archive comparison"
unset -f grep
find() { return 1; }
refuses "a failed archive listing"
unset -f find
rm -f "$D/systemctl"
for record in '*' '4242 *' '42x'; do
    echo "$record" >"$_SHARED_SAVED/upgrades"
    refuses "the upgrade record '$record'"
done
check "a malformed upgrade record stops no unit" absent "$D/systemctl"
: >"$_SHARED_SAVED/upgrades"
cp "$_SHARED_SAVED/archives" "$D/archives"
: >"$_SHARED_SAVED/archives"
refuses "a truncated archive manifest"
cp "$D/archives" "$_SHARED_SAVED/archives"
check "the same copy restores once nothing fails" _shared_host_restore_build
check "the archive from before the run stays" [ -d "$W/xmrig-keep" ]
check "the archive from the run is removed" absent "$W/xmrig-new"

rig
mkdir "$W/xmrig-keep"
_shared_host_save_build "$W"
echo 4242 >"$_SHARED_SAVED/upgrades"
ps() {
    echo "$$ bash"
    [ ! -e "$W/xmrig-20270101_000000" ] || return 0
    echo "4242 bash /x/$RIGFORGE upgrade --no-root-guard"
    mv "$W/xmrig" "$W/xmrig-20270101_000000"
    mkdir -p "$W/xmrig/build"
    echo new >"$W/xmrig/build/xmrig"
}
check "a restore waits for an upgrade that is swapping its build in" _shared_host_restore_build
unset -f ps
check "an archive made while the restore waits is removed" absent "$W/xmrig-20270101_000000"
check "the archive from before that upgrade stays" [ -d "$W/xmrig-keep" ]
check "the original build replaces that upgrade's build" holds "$W/xmrig/build/xmrig" old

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
    [ "$broken" != tree ] || check "a failed copy back of the tree leaves the live build" holds "$W/xmrig/build/xmrig" new
    check "a failed copy back of $broken keeps the recovery copy" holds "$_SHARED_SAVED/tree/build/xmrig" old
done
_SHARED_MARKER_OWNED=1
mkdir "$W/.rigforge-shared-host"
for stuck in xmrig.new xmrig xmrig-new .rigforge-shared-host; do
    rm() {
        case "$*" in *"/$stuck") return 1 ;; *) command rm "$@" ;; esac
    }
    check "a failed removal of $stuck fails the restore" eval '! _shared_host_restore_build'
    unset -f rm
    check "a failed removal of $stuck keeps the recovery copy" holds "$_SHARED_SAVED/tree/build/xmrig" old
    check "a failed removal of $stuck nests no tree" absent "$W/xmrig/tree"
    check "a failed removal of $stuck nests no staged tree" absent "$W/xmrig/xmrig.new"
done
check "a second restore then succeeds" _shared_host_restore_build
check "the original build.log is back" holds "$W/build.log" before
check "the original guard record is back" holds "$D/guard" kept
check "an existing archive stays" [ -d "$W/xmrig-keep" ]
check "the run's own marker is removed" absent "$W/.rigforge-shared-host"
_SHARED_MARKER_OWNED=0

rig
mkdir "$W/xmrig-keep"
_shared_host_save_build "$W"
rebuild
ln -s "$W" "$D/link"
_SHARED_SAVED="$D/link/.saved"
check "a restore through another path to the worker succeeds" _shared_host_restore_build
check "a restore through another path keeps the existing archive" [ -d "$W/xmrig-keep" ]
check "a restore through another path removes the run's archive" absent "$W/xmrig-new"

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
ln -s "$D" "$D/alias"
RIGFORGE="$D/alias/upgrade"
check "a restore is refused when the upgrade was started by another path" eval '! _shared_host_restore_build'
RIGFORGE="$D/upgrade"
check "the running upgrade's tree is not replaced" holds "$W/xmrig/build/xmrig" new
kill "$_SHARED_PID" 2>/dev/null
wait "$_SHARED_PID" 2>/dev/null
check "the restore succeeds once the upgrade has ended" _shared_host_restore_build
_shared_host_save_build "$W"

OURS=0 RIGFORGE=true
check "only another build running is not a match" eval '! _shared_host_upgrade_to_make "$D/log"'
check "no client is left to signal" [ -z "$_SHARED_CLIENT" ]
wait "$_SHARED_PID" 2>/dev/null

_SHARED_SAVED="$D/missing"
printf '#!/bin/sh\ntouch "%s/launched"\n' "$D" >"$D/upgrade"
RIGFORGE="$D/upgrade"
check "an upgrade that cannot be recorded is a failure" eval '! _shared_host_upgrade_to_make "$D/log"'
wait "$_SHARED_PID" 2>/dev/null
check "an upgrade that cannot be recorded is not launched" absent "$D/launched"

printf '#!/bin/sh\n[ "$1" != "$REFUSED" ] || exit 1\necho "$1" >"%s/miner"\n' "$D" >"$D/verb"
chmod +x "$D/verb"
RIGFORGE="$D/verb"
export REFUSED=""
ok() { :; }
bad() {
    echo "$1" >>"$D/bad"
    return 1
}
_shared_host_rebuild_rows() {
    cat "$D/miner" >"$D/rows"
    cat "$1/xmrig/build/xmrig" >>"$D/rows"
    rebuild
}
recovery_run() {
    rig
    rm -f "$D/bad" "$D/rows"
    _SHARED_SAVED="$W/.e2e-shared-host-saved"
    [ "$1" = fresh ] || _shared_host_save_build "$W"
    [ "$1" = fresh ] || rebuild
    echo running >"$D/miner"
    _shared_host_rebuild "$W" >"$D/out" 2>&1
}
recovery_run fresh
check "a run without a saved copy leaves the miner alone before the rows" holds "$D/rows" "running
old"
check "a run without a saved copy reports no failure" absent "$D/bad"
recovery_run interrupted
check "a run after an interrupted one starts the miner on the restored build before the rows" holds "$D/rows" "start
old"
check "a run after an interrupted one reports no failure" absent "$D/bad"
check "a run after an interrupted one restores the build again" holds "$W/xmrig/build/xmrig" old
for REFUSED in stop start; do
    recovery_run interrupted
    check "a refused $REFUSED after an interrupted run fails the phase" \
        holds "$D/bad" "could not restore the build an interrupted run saved and start the miner on it"
    check "a refused $REFUSED after an interrupted run skips the rows" absent "$D/rows"
done

journalctl() {
    printf '{"UNIT":"rigforge-build-%s-make.service","MESSAGE":"Deactivated successfully."}\n' 7 70
}
check "the journal rows are this upgrade's only" \
    [ "$(_shared_host_build_journal 0 7)" = "rigforge-build-7-make.service job=- Deactivated successfully." ]

exit "$FAIL"
