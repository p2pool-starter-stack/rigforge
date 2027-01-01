#!/usr/bin/env bash
# shellcheck disable=SC1090,SC2034,SC2218,SC2329
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
SCRIPT="${1:-$ROOT/rigforge.sh}"
D=$(mktemp -d)
trap 'rm -rf "$D"' EXIT
export RIGFORGE_HOME="$D" RIGFORGE_APPLIANCE=1
source "$SCRIPT"
REAL_SHARED_HOST_RUN=$(declare -f _shared_host_run)

fail() {
    printf 'shared host lifecycle regression: %s\n' "$1" >&2
    exit 1
}
assert_fails() {
    local label="$1"
    shift
    if ("$@") >"$D/result" 2>&1; then fail "$label unexpectedly passed"; fi
}
sudo() { "$@"; }
hostname() { :; }
lscpu() { printf 'Model name: Fixture CPU\nFlags: aes avx2\n'; }

OS_TYPE=Linux
SCRIPT_DIR="$ROOT"
WORKER_ROOT="$D/worker"
SYSTEMD_DIR="$D/systemd"
CONFIG_JSON="$D/config.json"
POOLS_JSON='[]'
ACCESS_TOKEN=''
DONATION=3
THREADS_CAP=2
MINER_USER=rigforge-miner
SHARED_HOST=true
mkdir -p "$WORKER_ROOT/xmrig/build" "$SYSTEMD_DIR"
printf '{"cpu":{"yield":false,"priority":2,"rx":99,"rx/wow":[0,1],"huge-pages":true,"memory-pool":true},"randomx":{"wrmsr":true,"rdmsr":true,"cache_qos":true,"1gb-pages":true,"numa":true},"pools":[{"user":"fixture"}],"http":{"access-token":"sentinel"},"donate-level":99,"autosave":true}\n' >"$WORKER_ROOT/tune-overrides.json"
(
    cd "$WORKER_ROOT/xmrig/build"
    generate_xmrig_config >/dev/null
)
cfg="$WORKER_ROOT/xmrig/build/config.json"
jq -e '
  .autosave == false and .cpu.yield == true and .cpu.priority == 1 and
  .cpu.rx == [-1,-1] and .cpu."*" == .cpu.rx and (.cpu | has("rx/wow") | not) and
  .cpu."huge-pages" == false and .cpu."memory-pool" == false and
  .randomx.wrmsr == false and .randomx.rdmsr == false and .randomx.cache_qos == false and
  .randomx."1gb-pages" == false and .randomx.numa == false and .randomx.init == 2 and
  ."donate-level" == 3 and .pools == [] and .http."access-token" == null
' "$cfg" >/dev/null || fail 'hostile tune overrides escaped shared safeguards'
cp "$cfg" "$D/first.json"
(
    cd "$WORKER_ROOT/xmrig/build"
    generate_xmrig_config >/dev/null
)
cmp -s "$D/first.json" "$cfg" || fail 'repeated generation changed shared safeguards'

BUILD_DIR="$WORKER_ROOT/xmrig/build"
CPUPOWER_PATH=cpupower
NFT_PATH=nft
_render_xmrig_unit
unit="$SYSTEMD_DIR/$SERVICE_NAME.service"
grep -qFx '# RigForge shared-host profile' "$unit" || fail 'shared unit lacks ownership marker'
grep -qFx 'Slice=rigforge.slice' "$unit" || fail 'miner not placed in budgeted slice'
! grep -q 'frequency-set -g performance' "$unit" || fail 'shared unit retunes governor'
! grep -q '^ExecStartPre=.*msr-apply' "$unit" || fail 'shared unit writes MSRs'
SHARED_HOST=false
_render_xmrig_unit
grep -q 'frequency-set -g performance' "$unit" || fail 'dedicated governor changed'
grep -q '^ExecStartPre=.*msr-apply' "$unit" || fail 'dedicated MSR behavior changed'
! grep -qFx 'Slice=rigforge.slice' "$unit" || fail 'dedicated miner retained shared slice'

printf '{"shared_host":{"cpu_quota_percent":75,"memory_max_mb":4096}}\n' >"$CONFIG_JSON"
assert_fails 'starting an unbounded unit' svc_start
assert_fails 'restarting an unbounded unit' svc_restart
SHARED_HOST=true
_render_xmrig_unit
LOADED_SLICE=rigforge.slice
LOADED_PRECHECK='rigforge.sh shared-host-check'
systemctl() {
    case "$*" in
    "show $SERVICE_NAME -p Slice --value") printf '%s\n' "$LOADED_SLICE" ;;
    "show $SERVICE_NAME -p ExecStartPre --value") printf '%s\n' "$LOADED_PRECHECK" ;;
    *) printf '%s\n' "$*" >>"$D/systemctl-calls" ;;
    esac
}
LOADED_SLICE=system.slice
assert_fails 'marked unit with stale loaded slice' svc_start
[ ! -e "$D/systemctl-calls" ] || fail 'stale loaded slice reached systemctl start'
LOADED_SLICE=rigforge.slice
LOADED_PRECHECK=''
assert_fails 'marked unit without loaded startup check' svc_restart
[ ! -e "$D/systemctl-calls" ] || fail 'missing loaded startup check reached systemctl restart'
LOADED_PRECHECK='rigforge.sh shared-host-check'
svc_start >/dev/null
svc_restart >/dev/null
grep -qFx "start $SERVICE_NAME" "$D/systemctl-calls" || fail 'bounded start not passed to systemd'
grep -qFx "restart $SERVICE_NAME" "$D/systemctl-calls" || fail 'bounded restart not passed to systemd'

assert_fails 'direct offline benchmark' _xmrig_bench unused 1M ''
parse_config() { SHARED_HOST=true; }
assert_fails 'full live tuning' tune --live

systemd-run() {
    printf '%s\n' "$@" >"$D/scope-args"
    IFS= read -r -d '' power_command || fail 'helper power command frame is missing'
    printf '%s' "$power_command" >"$D/helper-power-command"
}
AUTOTUNE_TARGET=efficiency TUNE_POWER_CMD='printf 42' AUTOTUNE_SAMPLES=2 AUTOTUNE_INTERVAL=3 \
    AUTOTUNE_WARMUP=4 AUTOTUNE_MARGIN=0.05 AUTOTUNE_MODES='0 2' _shared_host_run true
grep -q -- '--slice=rigforge.slice' "$D/scope-args" || fail 'helper did not enter budgeted slice'
grep -q -- '--property=Nice=19' "$D/scope-args" || fail 'helper scheduling was not conservative'
grep -qFx 'printf 42' "$D/helper-power-command" || fail 'helper power command did not reach stdin'
! grep -qF 'printf 42' "$D/scope-args" || fail 'helper power command leaked into systemd arguments'
for setting in 'AUTOTUNE_TARGET=efficiency' 'AUTOTUNE_SAMPLES=2' \
    'AUTOTUNE_INTERVAL=3' 'AUTOTUNE_WARMUP=4' 'AUTOTUNE_MARGIN=0.05' 'AUTOTUNE_MODES=0 2'; do
    grep -qFx -- "--setenv=$setting" "$D/scope-args" || fail "helper lost $setting"
done
_shared_host_check() { [ "$1" = helper ] || fail 'helper used the wrong guard'; }
printf '%s\0' 'printf 42' | (_shared_host_exec bash -c '[ "$TUNE_POWER_CMD" = "printf 42" ]') ||
    fail 'valid helper power command frame was not exported'
assert_fails 'missing helper power command frame' _shared_host_exec true </dev/null
_shared_host_in_slice() { return 1; }
_shared_host_run() {
    printf '%s\n' "$*" >"$D/autotune-scope"
    printf '%s\n' "$AUTOTUNE_TARGET" >"$D/autotune-target"
}
autotune >/dev/null
grep -q 'rigforge.sh autotune' "$D/autotune-scope" || fail 'autotune bypassed budgeted helper scope'
parse_config() {
    SHARED_HOST=true
    AUTOTUNE_TARGET="$CONFIG_AUTOTUNE_TARGET"
}
CONFIG_AUTOTUNE_TARGET=efficiency
AUTOTUNE_TARGET='' tune --now --perf >/dev/null
grep -qFx perf "$D/autotune-target" || fail 'explicit performance target lost before helper hop'
CONFIG_AUTOTUNE_TARGET=perf
AUTOTUNE_TARGET='' tune --now --efficiency >/dev/null
grep -qFx efficiency "$D/autotune-target" || fail 'explicit efficiency target lost before helper hop'
autotune() { printf 'bounded live trial\n' >"$D/live-trial"; }
tune --now >/dev/null
[ -f "$D/live-trial" ] || fail 'bounded quick tune did not use autotune'

reown_case() {
    rm -f "$D/reown-calls"
    (
        id() { printf '0\n'; }
        chown() { printf 'chown %s\n' "$*" >>"$D/reown-calls"; }
        touch() { printf 'touch %s\n' "$*" >>"$D/reown-calls"; }
        chmod() { printf 'chmod %s\n' "$*" >>"$D/reown-calls"; }
        OS_TYPE=Linux MINER_USER='' RIGFORGE_APPLIANCE=0 REAL_USER=operator SHARED_HOST="$1"
        _reown_worker
    )
}
reown_case true
grep -qFx "touch $WORKER_ROOT/xmrig.log" "$D/reown-calls" || fail 'shared root miner log not created before re-own'
grep -qFx "chown root:operator $WORKER_ROOT/xmrig/build/config.json $WORKER_ROOT/xmrig.log" "$D/reown-calls" || fail 'shared root miner cannot write its log without DAC capabilities'
grep -qFx "chmod 0640 $WORKER_ROOT/xmrig/build/config.json" "$D/reown-calls" || fail 'shared generated config unreadable for the operator'
reown_case false
! grep -q 'root:' "$D/reown-calls" || fail 'dedicated root miner ownership changed'

printf 'MemTotal: 16777216 kB\n' >"$D/meminfo16"
[ "$(SHARED_HOST=false MEMINFO="$D/meminfo16" compute_build_jobs 8)" = 8 ] || fail 'dedicated build parallelism changed'
[ "$(SHARED_HOST=true SHARED_MEMORY_MAX_MB=3072 MEMINFO="$D/meminfo16" compute_build_jobs 8)" = 1 ] || fail 'shared build sized from host RAM'
[ "$(SHARED_HOST=true SHARED_MEMORY_MAX_MB=8192 MEMINFO="$D/meminfo16" compute_build_jobs 8)" = 4 ] || fail 'shared build ignored its ceiling'
(
    trap - EXIT
    git() {
        case "$1" in
        clone)
            mkdir -p xmrig.new/src
            printf 'constexpr const int kDefaultDonateLevel = 1;\nconstexpr const int kMinimumDonateLevel = 1;\n' >xmrig.new/src/donate.h
            ;;
        -C) printf '%s\n' "$XMRIG_COMMIT" ;;
        esac
    }
    nproc() { printf '8\n'; }
    systemctl() {
        case "$1" in
        is-active) return 0 ;;
        stop) printf 'stop %s\n' "$2" >>"$D/compile-calls" ;;
        esac
    }
    _shared_host_run() { printf '%s\n' "$*" >>"$D/compile-calls"; }
    generate_xmrig_config() { :; }
    _activate_xmrig_build() { _compile_disarm_restart; }
    MEMINFO="$D/meminfo16" SHARED_HOST=true SHARED_MEMORY_MAX_MB=3072 XMRIG_REBUILD=true XMRIG_VERSION=v0 XMRIG_COMMIT=fixture DONATION=3
    compile_xmrig >/dev/null
)
[ "$(head -n1 "$D/compile-calls")" = "stop $SERVICE_NAME.service" ] || fail 'shared build started beside a running miner'
grep -qFx 'make -j1' "$D/compile-calls" || fail 'shared build parallelism exceeded the memory ceiling'

install_compile_stubs() {
    git() {
        case "$1" in
        clone)
            mkdir -p xmrig.new/src
            printf 'constexpr const int kDefaultDonateLevel = 1;\nconstexpr const int kMinimumDonateLevel = 1;\n' >xmrig.new/src/donate.h
            ;;
        -C) printf '%s\n' "$XMRIG_COMMIT" ;;
        esac
    }
    nproc() { printf '8\n'; }
    _read_temp() { printf '%s\n' "$TEMP"; }
    MAX_TEMP_C=80
    systemctl() {
        case "$1" in
        is-active) [ "$(cat "$D/miner-state")" = active ] ;;
        stop) printf 'stop %s\n' "${@:2}" >>"$D/compile-calls" && printf 'inactive\n' >"$D/miner-state" ;;
        start)
            printf 'start %s\n' "$2" >>"$D/compile-calls"
            [ "${START_FAILS:-0}" != 1 ] || return 1
            printf 'active\n' >"$D/miner-state"
            ;;
        esac
    }
    _reown_worker() { printf 'reown\n' >>"$D/compile-calls"; }
    eval "$REAL_SHARED_HOST_RUN"
    build_step() {
        printf '%s\n' "$*" >>"$D/compile-calls"
        if [ "${HOLD_DURING:-0}" = 1 ] && [ "$1" = make ]; then touch "$WORKER_ROOT/watchdog.thermal-hold"; fi
        [ "$FAIL_STEP" != "$1" ] || return 3
    }
    cmake() { build_step cmake "$@"; }
    make() { build_step make "$@"; }
    systemd-run() {
        cat >/dev/null
        while [ "$1" != shared-host-run ]; do
            case "$1" in --unit=*) printf 'unit %s\n' "${1#--unit=}" >>"$D/compile-calls" ;; esac
            shift
        done
        shift
        "$@"
    }
    generate_xmrig_config() {
        [ "$FAIL_STEP" != generate ] || return 1
    }
    mv() {
        if [ "$FAIL_STEP" = activate ] && [ "$1" = xmrig ]; then return 1; fi
        if [ "$FAIL_STEP" = swap ] && [ "$1" = xmrig.new ]; then return 1; fi
        command mv "$@"
    }
}

install_upgrade_stubs() {
    _persist_appliance_mode() { :; }
    check_prerequisites() { :; }
    _root_guard_check() { :; }
    parse_config() { :; }
    _shared_host_prepare() { :; }
    decide_rebuild() { :; }
    prepare_workspace() { :; }
    compile_xmrig() { :; }
    generate_xmrig_config() { :; }
    install_api_firewall() { :; }
    install_service() { :; }
    install_autotune() { :; }
    install_watchdog() { :; }
    install_api() { :; }
    install_control() { :; }
    _reown_worker() { :; }
    _pkg_restart_gate() { :; }
    _post_upgrade_retune() { :; }
    _shared_host_remove() { :; }
    _control_failed() { :; }
    _sister_api_failed() { :; }
    _pkg_upgrade_clear() { :; }
}

compile_restart_case() {
    local step="$1" miner="$2" hold="$3" temp="$4" shared="$5" want_start="$6" want_final="$7" label="$8" rc reown_at start_at w
    : >"$D/compile-calls"
    rm -f "$D/caller-trap"
    w=$(mktemp -d "$D/cw.XXXXXX")
    mkdir -p "$w/xmrig/build"
    printf 'previous\n' >"$w/xmrig/build/xmrig"
    printf '%s\n' "$miner" >"$D/miner-state"
    [ "$hold" = yes ] && touch "$w/watchdog.thermal-hold"
    HOLD_DURING=0
    [ "$hold" != during ] || HOLD_DURING=1
    set +e
    (
        set -e
        trap - EXIT
        [ "${CALLER_TRAP:-0}" != 1 ] || trap 'printf "caller %s\n" "$?" >>"$D/caller-trap"' EXIT
        install_compile_stubs
        WORKER_ROOT="$w" FAIL_STEP="$step" TEMP="$temp"
        before=$(trap -p EXIT)
        MEMINFO="$D/meminfo16" SHARED_HOST="$shared" SHARED_MEMORY_MAX_MB=3072 XMRIG_REBUILD=true XMRIG_VERSION=v0 XMRIG_COMMIT=fixture DONATION=3 compile_xmrig
        after=$(trap -p EXIT)
        case "$after" in *_compile_restart_on_exit*) printf 'trap left armed\n' >>"$D/compile-calls" ;; esac
        [ "$after" = "$before" ] || printf 'trap changed\n' >>"$D/compile-calls"
        printf 'finished\n' >>"$D/compile-calls"
    ) >"$D/build-out" 2>"$D/build-err"
    rc=$?
    set -e
    if [ "$want_start" = yes ] && [ "${START_FAILS:-0}" != 1 ]; then
        grep -q 'started again on the previous build' "$D/build-err" || fail "$label: the restart was not reported to the caller"
    elif grep -q 'started again on the previous build' "$D/build-err"; then
        fail "$label: a restart that did not happen was reported"
    fi
    if [ "${START_FAILS:-0}" = 1 ]; then
        grep -q 'start it by hand' "$D/build-err" || fail "$label: the failed restart did not reach the caller's stderr"
    fi
    if [ "$hold" != no ] && [ "$step" != none ] && [ "$shared" = true ] && [ "$miner" = active ]; then
        grep -q 'thermal protection holds the miner stopped' "$D/build-err" || fail "$label: the thermal-hold warning did not reach the caller's stderr"
    fi
    case "$step" in
    cmake | make) [ "$rc" -eq 3 ] || fail "$label: the build's exit status 3 became $rc" ;;
    esac
    if [ "$want_start" = yes ]; then
        local stop_at unit
        unit=$(sed -n 's/^unit //p' "$D/compile-calls" | tail -n1)
        case "$unit" in rigforge-build-*-cmake | rigforge-build-*-make) ;; *) fail "$label: the build step ran in an unnamed unit" ;; esac
        stop_at=$({ grep -nFx "stop $unit.service" "$D/compile-calls" || true; } | head -n1 | cut -d: -f1)
        start_at=$({ grep -n '^start ' "$D/compile-calls" || true; } | head -n1 | cut -d: -f1)
        [ -n "$stop_at" ] && [ -n "$start_at" ] && [ "$stop_at" -lt "$start_at" ] || fail "$label: the miner started before the build unit was stopped"
    fi
    if [ "$step" = none ]; then
        [ "$rc" -eq 0 ] || fail "$label: a successful build exited $rc"
        grep -qFx finished "$D/compile-calls" || fail "$label: a successful build did not finish"
        [ ! -e "$w/xmrig.new" ] || fail "$label: a successful build did not swap in the new XMRig build"
    else
        [ "$rc" -ne 0 ] || fail "$label: a failed build reported success"
        if grep -qFx finished "$D/compile-calls"; then
            fail "$label: the build went on past the failed $step"
        fi
        [ "$(cat "$w/xmrig/build/xmrig" 2>/dev/null)" = previous ] || fail "$label: the old build is not in place after the failed build"
    fi
    if grep -qFx 'trap left armed' "$D/compile-calls"; then fail "$label: the restart trap stayed armed after the build"; fi
    if grep -qFx 'trap changed' "$D/compile-calls"; then fail "$label: the build did not leave the caller's EXIT trap as it was"; fi
    if [ "${CALLER_TRAP:-0}" = 1 ]; then
        [ "$(cat "$D/caller-trap" 2>/dev/null)" = "caller $rc" ] || fail "$label: the caller's EXIT trap did not run with status $rc"
    fi
    if [ "$want_start" = yes ]; then
        grep -qFx "start $SERVICE_NAME.service" "$D/compile-calls" || fail "$label: the miner did not run again"
        reown_at=$({ grep -nFx reown "$D/compile-calls" || true; } | head -n1 | cut -d: -f1)
        start_at=$({ grep -n '^start ' "$D/compile-calls" || true; } | head -n1 | cut -d: -f1)
        [ -n "$reown_at" ] && [ -n "$start_at" ] && [ "$reown_at" -lt "$start_at" ] || fail "$label: the miner started before its config ownership was restored"
    elif grep -q '^start ' "$D/compile-calls"; then
        fail "$label: the miner was started when it should have stayed stopped"
    fi
    [ "$(cat "$D/miner-state")" = "$want_final" ] || fail "$label: the miner ended $(cat "$D/miner-state"), not $want_final"
}

upgrade_probe_case() {
    : >"$D/upgrade-restart"
    (
        set +e
        install_upgrade_stubs
        systemctl() { return "$UPGRADE_ACTIVE_RC"; }
        _upgrade_restart() { printf '%s\n' "$1" >"$D/upgrade-restart"; }
        XMRIG_REBUILD=false XMRIG_VERSION=v0 XMRIG_COMMIT=fixture
        UPGRADE_ACTIVE_RC="$1" upgrade >/dev/null 2>&1
    )
    [ "$(cat "$D/upgrade-restart")" = "$2" ] || fail "$3"
}

rollback_case() {
    local d status
    d=$(mktemp -d "$D/rollback.XXXXXX")
    mkdir -p "$d/state/spool" "$d/processing" "$d/upgrade-state" "$d/worker"
    chmod 700 "$d/processing" "$d/upgrade-state"
    printf '1.0.0' >"$d/VERSION"
    printf '{"HOME_DIR":"%s","pools":[{"url":"h:3333"}]}\n' "$d" >"$d/config.json"
    printf '{"version":"v9.9.9"}\n' >"$d/state/spool/upgrade-abc123def4567890.json"
    printf '%s\n' "$1" >"$D/miner-state"
    : >"$D/compile-calls"
    rm -f "$D/upgrade-restart"
    set +e
    (
        set -e
        trap - EXIT
        install_compile_stubs
        FAIL_STEP=make TEMP=50
        WORKER_ROOT="$d/worker"
        HOLD_DURING=0
        [ "$2" != yes ] || HOLD_DURING=1
        MEMINFO="$D/meminfo16" SHARED_HOST=true SHARED_MEMORY_MAX_MB=3072 XMRIG_REBUILD=true XMRIG_VERSION=v0 XMRIG_COMMIT=fixture DONATION=3 compile_xmrig >/dev/null
    ) >/dev/null 2>&1
    set -e
    (
        set +e
        set +u
        install_upgrade_stubs
        RIGFORGE_APPLIANCE=0 OS_TYPE=Linux SCRIPT_DIR="$d" CONFIG_JSON="$d/config.json" WORKER_ROOT="$d/worker" SHARED_HOST=true
        RIGFORGE_CONTROL_STATE="$d/state" RIGFORGE_CONTROL_PROCESSING="$d/processing" RIGFORGE_CONTROL_UPGRADE_STATE="$d/upgrade-state"
        CONTROL_UPGRADE_MIN_INTERVAL=0 UDO=0
        systemctl() {
            case "$1" in
            is-active) [ "$(cat "$D/miner-state")" = active ] ;;
            esac
        }
        _upgrade_restart() {
            printf '%s\n' "$1" >"$D/upgrade-restart"
            [ "$1" != yes ] || printf 'active\n' >"$D/miner-state"
        }
        _wait_miner_live() { [ "$(cat "$D/miner-state")" = active ]; }
        _control_upgrade_do() {
            UDO=$((UDO + 1))
            if [ "$UDO" -eq 1 ]; then return 1; fi
            upgrade >/dev/null 2>&1
        }
        git() {
            case "$*" in
            *describe*) echo v0.0.1 ;;
            *rev-parse*) echo deadbeefcafe ;;
            *) return 0 ;;
            esac
        }
        stat() {
            case "$*" in
            *"%u:%g:%a:%h"*) echo 0:0:600:1 ;;
            *"%u:%g:%a"*) echo 0:0:700 ;;
            *) /usr/bin/stat "$@" ;;
            esac
        }
        control_upgrade >/dev/null 2>&1
    )
    status=$(jq -r .status "$d/state/status.json" 2>/dev/null || true)
    if [ "$3" = yes ]; then
        grep -qFx "start $SERVICE_NAME.service" "$D/compile-calls" || fail "$4: the failed build did not start the miner again"
        [ "$(cat "$D/upgrade-restart")" = yes ] || fail "$4: the rollback did not see the miner running"
        [ "$status" = rolled_back ] || fail "$4: the rollback ended as '$status', not rolled_back"
        [ "$(cat "$D/miner-state")" = active ] || fail "$4: the rolled-back miner is not running"
    else
        if grep -q '^start ' "$D/compile-calls"; then fail "$4: a miner that stayed stopped was started"; fi
        [ "$(cat "$D/upgrade-restart")" = no ] || fail "$4: the rollback restarted a miner that stayed stopped"
        [ "$(cat "$D/miner-state")" = inactive ] || fail "$4: a miner that stayed stopped is running"
        [ "$status" != rolled_back ] || fail "$4: the rollback reported rolled_back with the miner stopped"
    fi
}

compile_restart_case make active no 50 true yes active 'a failed shared-host make left the miner stopped'
compile_restart_case cmake active no 50 true yes active 'a failed shared-host cmake left the miner stopped'
compile_restart_case generate active no 50 true yes active 'a failed config stage left the miner stopped'
compile_restart_case activate active no 50 true yes active 'a failed activation ran past the failed step or left the miner stopped'
compile_restart_case swap active no 50 true yes active 'a failed swap-in moved the previous build back and started the miner'
compile_restart_case make active no 95 true yes active 'a hot miner with no thermal hold stayed stopped after a failed build'
compile_restart_case make active yes 95 true no inactive 'a failed build restarted a miner the thermal protection held'
compile_restart_case make active during 50 true no inactive 'a thermal hold written during the failed build kept the miner stopped'
compile_restart_case make inactive no 50 true no inactive 'a failed build started a miner that was stopped before the build'
compile_restart_case make active no 50 false no active 'a failed dedicated-host build stopped the miner'
compile_restart_case none active no 50 true no inactive 'a successful shared-host build started the miner by itself'
CALLER_TRAP=1 compile_restart_case none active no 50 true no inactive 'a successful shared-host build dropped the caller EXIT trap'
CALLER_TRAP=1 compile_restart_case make active no 50 true yes active 'a failed build ran the caller EXIT trap with the wrong status'
START_FAILS=1 compile_restart_case make active no 50 true yes inactive 'a restart that fails after a failed build'
upgrade_probe_case 0 yes 'an upgrade did not see a running miner, so a rollback would leave it stopped'
upgrade_probe_case 1 no 'an upgrade restarted a miner that was not running'
rollback_case active no yes 'a remote upgrade that fails in the build did not roll back to a running miner'
rollback_case active yes no 'a thermal hold taken during the failed build was overridden by the rollback'
rollback_case inactive no no 'a miner stopped before the upgrade was started by the failed build or its rollback'

printf 'external slice\n' >"$SYSTEMD_DIR/rigforge.slice"
_shared_host_remove
[ -f "$SYSTEMD_DIR/rigforge.slice" ] || fail 'unowned slice was removed'
printf 'Description=RigForge shared-host resource budget\n' >"$SYSTEMD_DIR/rigforge.slice"
RIGFORGE_CGROUP_ROOT="$D/cgroup-remove"
mkdir -p "$RIGFORGE_CGROUP_ROOT/rigforge.slice/run-helper.service"
: >"$RIGFORGE_CGROUP_ROOT/rigforge.slice/cgroup.procs"
printf '4242\n' >"$RIGFORGE_CGROUP_ROOT/rigforge.slice/run-helper.service/cgroup.procs"
systemctl() { printf '%s\n' "$*" >>"$D/remove-calls"; }
_shared_host_remove
[ -f "$SYSTEMD_DIR/rigforge.slice" ] || fail 'owned slice removed while a process still ran in it'
[ ! -e "$D/remove-calls" ] || fail 'slice stopped while a process still ran in it'
: >"$RIGFORGE_CGROUP_ROOT/rigforge.slice/run-helper.service/cgroup.procs"
systemctl() { [ "$1" != stop ] || return 1; }
_shared_host_remove
[ -f "$SYSTEMD_DIR/rigforge.slice" ] || fail 'owned fragment deleted although the slice did not stop'
systemctl() { printf '%s\n' "$*" >>"$D/remove-calls"; }
_shared_host_remove
[ ! -e "$SYSTEMD_DIR/rigforge.slice" ] || fail 'owned slice survived removal'
[ "$(head -n1 "$D/remove-calls")" = 'stop rigforge.slice' ] || fail 'removed slice was left active'

trace() { printf '%s\n' "$1" >>"$D/trace"; }
assert_order() {
    awk -v first="$1" -v second="$2" '
        $0 == first { a = NR }
        $0 == second { b = NR }
        END { exit !(a > 0 && b > a) }
    ' "$D/trace" || fail "$1 was not before $2"
}
_persist_appliance_mode() { :; }
check_prerequisites() { :; }
ensure_config_exists() { :; }
parse_config() {
    SHARED_HOST=true
    trace parse
}
_shared_host_prepare() { trace prepare; }
decide_rebuild() { XMRIG_REBUILD=false; }
prepare_workspace() { :; }
install_dependencies() { :; }
compile_xmrig() { trace compile; }
generate_xmrig_config() { trace generate; }
tune_kernel() { :; }
configure_limits() { :; }
install_service() { trace service; }
install_autotune() { :; }
install_watchdog() { :; }
install_api() { :; }
install_control() { :; }
install_api_firewall() { :; }
link_cli() { :; }
_reown_worker() { trace reown; }
finish_deployment() { :; }
_upgrade_restart() { trace restart; }
_post_upgrade_retune() { :; }
_ensure_miner_user() { :; }
_render_xmrig_unit() { :; }
_apply_runtime() { trace runtime; }
_autotune_apply_notice() { :; }
_stamp_config_meta() { :; }
_apply_pool_check() { :; }

: >"$D/trace"
main >/dev/null
assert_order prepare compile
assert_order prepare service
: >"$D/trace"
upgrade >/dev/null
assert_order prepare compile
assert_order prepare restart
[ "$(grep -n -m1 '^reown$' "$D/trace" | cut -d: -f1)" -lt "$(grep -n '^restart$' "$D/trace" | cut -d: -f1)" ] || fail "upgrade restarted the miner before re-owning the worker tree"
: >"$D/trace"
apply >/dev/null
assert_order prepare runtime

printf 'shared host generation, service and helper lifecycle regressions: PASS\n'
