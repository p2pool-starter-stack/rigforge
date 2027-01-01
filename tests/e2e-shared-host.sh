# shellcheck shell=bash
_SHARED_GUARD=/etc/rigforge-root-guard

_shared_host_state() {
    local f
    printf 'nr_hugepages=%s\n' "$(cat /proc/sys/vm/nr_hugepages 2>/dev/null || echo unreadable)"
    printf 'nr_overcommit_hugepages=%s\n' "$(cat /proc/sys/vm/nr_overcommit_hugepages 2>/dev/null || echo unreadable)"
    printf 'governors=%s\n' "$(cat /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor 2>/dev/null | sort | uniq -c | tr -s ' ' | tr '\n' ';')"
    printf 'msr_module=%s\n' "$([ -d /sys/module/msr ] && echo loaded || echo absent)"
    printf 'cmdline=%s\n' "$(sha256sum </proc/cmdline | cut -c1-16)"
    for f in /etc/fstab /etc/security/limits.conf /etc/modules /etc/default/grub; do
        printf '%s=%s\n' "$f" "$(if [ -f "$f" ]; then sha256sum <"$f" | cut -c1-16; else echo absent; fi)"
    done
}

_shared_host_diagnose() {
    systemctl show xmrig -p ActiveState -p SubState -p Result -p ExecMainStatus -p User -p ControlGroup 2>&1 | sed 's/^/shared-host: /'
    stat -c 'shared-host: log owner %U:%G mode %a size %s' "$WLOG" 2>&1 || true
}

_shared_host_wait_share() {
    local waited=0
    while [ "$waited" -lt "${E2E_SHARED_SHARE_TIMEOUT:-600}" ] && ! grep -q 'accepted (' "$WLOG" 2>/dev/null; do
        sleep 5
        waited=$((waited + 5))
    done
    grep -q 'accepted (' "$WLOG" 2>/dev/null
}

_shared_host_build_journal() {
    journalctl -q --since "@$1" _PID=1 -o json 2>/dev/null |
        jq -r --arg own "rigforge-build-$2-" 'select((.UNIT | type) == "string" and (.UNIT | startswith($own))) | "\(.UNIT) job=\(.JOB_TYPE // "-") \(.MESSAGE)"'
}

_shared_host_miner_bounded() {
    local pid
    pid=$(systemctl show xmrig -p MainPID --value)
    systemctl is-active --quiet xmrig && [ "$(systemctl show xmrig -p Slice --value)" = rigforge.slice ] &&
        grep -q '^0::/rigforge.slice/' "/proc/${pid:-0}/cgroup" 2>/dev/null && [ "/proc/$pid/exe" -ef "$1" ]
}

_shared_host_upgrade_to_make() {
    local waited
    _SHARED_CLIENT="" _SHARED_UNIT=""
    KEEP_ARCHIVES=1000 sh -c 'echo "$$" >>"$0" && exec "$@"' "$_SHARED_SAVED/upgrades" "$RIGFORGE" upgrade --no-root-guard >"$1" 2>&1 &
    _SHARED_PID=$!
    for ((waited = 0; waited < 1800; waited += 2)); do
        _SHARED_CLIENT=$(pgrep -f "^([^ ]*/)?systemd-run .*--unit=rigforge-build-$_SHARED_PID-make " | head -n 1)
        if [ -n "$_SHARED_CLIENT" ]; then
            _SHARED_UNIT="rigforge-build-$_SHARED_PID-make.service"
            if systemctl is-active --quiet "$_SHARED_UNIT"; then
                : >"$WLOG"
                return 0
            fi
        fi
        kill -0 "$_SHARED_PID" 2>/dev/null || return 1
        sleep 2
    done
    return 1
}

_shared_host_rebuild_rows() {
    local worker=$1 log=$2 bin="$1/xmrig/build/xmrig" since old rc journal step
    rm -f "$worker/xmrig/.rigforge-commit"
    old=$(stat -c %i "$bin")
    since=$(date +%s)
    if ! _shared_host_upgrade_to_make "$log"; then bad "make was never seen running in a named build unit"; fi
    rc=0
    wait "$_SHARED_PID" || rc=$?
    journal=$(_shared_host_build_journal "$since" "$_SHARED_PID")
    printf '%s\n' "$journal" | sed 's/^/shared-host: journal /'
    if [ "$rc" = 0 ] && [ "$(stat -c %i "$bin")" != "$old" ]; then ok "upgrade rebuilt XMRig under shared_host"; else
        tail -n 30 "$log" "$worker/build.log" | sed 's/^/shared-host: upgrade /'
        bad "forced rebuild under shared_host failed (upgrade exit $rc)"
    fi
    for step in cmake make; do
        if grep -qE "^rigforge-build-$_SHARED_PID-$step\.service .*Deactivated successfully" <<<"$journal"; then
            ok "$step finished in its named build unit"
        else
            bad "no finished rigforge-build $step unit in the journal"
        fi
    done
    if _shared_host_miner_bounded "$bin" && wait_for_job 120; then ok "rebuilt miner runs under the shared profile"; else
        _shared_host_diagnose
        bad "miner is not mining under the shared profile after the rebuild"
    fi

    rm -f "$worker/xmrig/.rigforge-commit"
    old=$(sha256sum <"$bin")
    since=$(date +%s)
    if _shared_host_upgrade_to_make "$log" && kill -KILL "$_SHARED_CLIENT"; then
        ok "interrupted the build while make ran in its named unit"
    else
        bad "the build could not be interrupted while make ran in a named unit"
    fi
    rc=0
    wait "$_SHARED_PID" || rc=$?
    journal=$(_shared_host_build_journal "$since" "$_SHARED_PID")
    printf '%s\n' "$journal" | sed 's/^/shared-host: journal /'
    tail -n 15 "$log" | sed 's/^/shared-host: upgrade /'
    if [ "$rc" != 0 ] && grep -qF 'started again on the previous build' "$log"; then ok "failed build reported the restart on the previous build"; else bad "failed build did not report a restart (upgrade exit $rc)"; fi
    if [ -n "$_SHARED_UNIT" ] && grep -q "^$_SHARED_UNIT job=stop " <<<"$journal" &&
        [ -z "$(systemctl list-units --all --no-legend "rigforge-build-$_SHARED_PID-*")" ]; then
        ok "still-running build unit was stopped and none is left"
    else
        systemctl list-units --all --no-legend "rigforge-build-$_SHARED_PID-*" | sed 's/^/shared-host: left /'
        bad "a build unit survived the failed build or was never stopped"
    fi
    if [ "$(sha256sum <"$bin")" = "$old" ] && _shared_host_miner_bounded "$bin" && wait_for_job 120; then
        ok "miner is active again on the previous build under the shared profile"
    else
        _shared_host_diagnose
        bad "miner is not running the previous build after the failed build"
    fi
}

_shared_host_save_file() {
    if [ -e "$1" ]; then cp -p "$1" "$2"; else : >"$2.absent"; fi
}

_shared_host_restore_file() {
    if [ -f "$1" ]; then cp -p "$1" "$2"; else rm -f "$2"; fi
}

_shared_host_archives() {
    (cd "$1" && find . -maxdepth 1 -name 'xmrig-*')
}

_shared_host_save_build() {
    local part="$_SHARED_SAVED.partial"
    rm -rf "$part" && mkdir "$part" && cp -a "$1/xmrig" "$part/tree" || return 1
    _shared_host_save_file "$1/build.log" "$part/build.log" || return 1
    _shared_host_save_file "$_SHARED_GUARD" "$part/root-guard" || return 1
    : >"$part/upgrades" || return 1
    _shared_host_archives "$1" >"$part/archives" && echo end >>"$part/archives" && mv "$part" "$_SHARED_SAVED"
}

_shared_host_snapshot_complete() {
    [ -f "$1/tree/build/xmrig" ] && [ -f "$1/upgrades" ] && [ "$(tail -n 1 "$1/archives" 2>/dev/null)" = end ] &&
        { [ -f "$1/build.log" ] || [ -f "$1/build.log.absent" ]; } &&
        { [ -f "$1/root-guard" ] || [ -f "$1/root-guard.absent" ]; }
}

_shared_host_upgrade_gone() {
    local waited list line
    for ((waited = 0; waited < 120; waited += 2)); do
        list=$(ps -A -ww -o pid= -o args=) || return 1
        line=$(awk -v pid="$1" -v self="$$" '$1 == self { seen = 1 } $1 == pid { print } END { exit !seen }' <<<"$list") || return 1
        case "$line" in *"${RIGFORGE##*/} upgrade "*) sleep 2 ;; *) return 0 ;; esac
    done
    return 1
}

_shared_host_unit_down() {
    local state
    state=$(systemctl show "$1" -p ActiveState --value) || return 1
    [ "$state" = inactive ] || [ "$state" = failed ]
}

_shared_host_keep_copy() {
    echo "shared-host: $1; the saved build is kept and the worker tree is left as it is"
    return 1
}

_shared_host_restore_build() {
    local saved="${_SHARED_SAVED:-}" worker dir pid pids step archives extra
    [ -d "$saved" ] || return 0
    _shared_host_snapshot_complete "$saved" || _shared_host_keep_copy 'the saved build is incomplete' || return 1
    worker=$(dirname "$saved")
    pids=$(cat "$saved/upgrades") || _shared_host_keep_copy 'the upgrade record cannot be read' || return 1
    case "$pids" in *[!0-9$'\n']*) _shared_host_keep_copy 'the upgrade record is not a list of process IDs' || return 1 ;; esac
    for pid in $pids; do
        systemctl stop "rigforge-build-$pid-cmake.service" "rigforge-build-$pid-make.service" 2>/dev/null || true
        _shared_host_upgrade_gone "$pid" || _shared_host_keep_copy 'an upgrade this test started is not confirmed ended' || return 1
        for step in cmake make; do
            _shared_host_unit_down "rigforge-build-$pid-$step.service" || _shared_host_keep_copy "the $step unit of an upgrade this test started is not confirmed stopped" || return 1
        done
    done
    archives=$(_shared_host_archives "$worker") || _shared_host_keep_copy 'the archives cannot be listed' || return 1
    extra=$(grep -vxF -f "$saved/archives" <<<"$archives") || [ $? = 1 ] || _shared_host_keep_copy 'the archives cannot be compared' || return 1
    { "$RIGFORGE" stop >/dev/null 2>&1 && _shared_host_unit_down xmrig; } || _shared_host_keep_copy 'the miner is not confirmed stopped' || return 1
    rm -rf "$worker/xmrig.new" && cp -a "$saved/tree" "$worker/xmrig.new" || return 1
    rm -rf "$worker/xmrig" && mv "$worker/xmrig.new" "$worker/xmrig" || return 1
    _shared_host_restore_file "$saved/build.log" "$worker/build.log" || return 1
    _shared_host_restore_file "$saved/root-guard" "$_SHARED_GUARD" || return 1
    while IFS= read -r dir; do
        [ -z "$dir" ] || rm -rf "${worker:?}/$dir" || return 1
    done <<<"$extra" || return 1
    [ "${_SHARED_MARKER_OWNED:-0}" = 0 ] || rm -rf "$worker/.rigforge-shared-host" || return 1
    rm -rf "$saved.used" && mv "$saved" "$saved.used" && rm -rf "$saved.used"
}

_shared_host_status() { return "$1"; }

_shared_host_rebuild() {
    local worker=$1 log prev
    _SHARED_SAVED="$worker/.e2e-shared-host-saved"
    prev=$(trap -p EXIT)
    eval "set -- $prev"
    _SHARED_PREV_EXIT=${3:-}
    if [ -d "$_SHARED_SAVED" ] && ! { _shared_host_restore_build && "$RIGFORGE" start >/dev/null 2>&1; }; then
        bad "could not restore the build an interrupted run saved and start the miner on it" || return 0
    fi
    if ! _shared_host_save_build "$worker"; then
        bad "could not save the rig's XMRig build before the rebuild rows" || return 0
    fi
    trap 'rc=$?; _shared_host_restore_build || rc=1; _shared_host_status "$rc" && :; eval "$_SHARED_PREV_EXIT"' EXIT
    log=$(mktemp)
    _shared_host_rebuild_rows "$worker" "$log" || true
    if _shared_host_restore_build; then ok "rig's original XMRig build restored"; else bad "original XMRig build not restored; it is kept beside the worker tree" || true; fi
    eval "${prev:-trap - EXIT}"
    rm -f "$log"
}

phase_shared_host() {
    phase "shared-host — bounded miner in rigforge.slice, unrelated host settings unchanged (#577)"
    local before during after total huge mem pid cg worker marker_owned=0 peak init st
    worker=$(dirname "$(dirname "$(dirname "$GEN_CFG")")")
    [ -e "$worker/.rigforge-shared-host" ] || marker_owned=1
    _SHARED_MARKER_OWNED=$marker_owned
    before=$(_shared_host_state)
    printf 'shared-host: host state before\n%s\n' "$before"
    total=$(awk '/^MemTotal:/ {print $2}' /proc/meminfo)
    huge=$(awk '/^Hugetlb:/ {print $2}' /proc/meminfo)
    mem=4096
    [ "$(((total - ${huge:-0}) / 1024 - 1024))" -ge "$mem" ] || mem=3072
    "$RIGFORGE" stop >/dev/null 2>&1 || true
    if [ -d /sys/fs/cgroup/rigforge.slice ] && [ -z "$(systemctl show rigforge.slice -p FragmentPath --value)" ] &&
        [ "$(systemctl show rigforge.slice -p ActiveState --value)" = active ] && [ "$(systemctl show rigforge.slice -p Transient --value)" = no ] &&
        [ -z "$(systemctl show rigforge.slice -p DropInPaths -p RequiredBy -p WantedBy --value | tr -d '[:space:]')" ] &&
        [ -z "$(find /sys/fs/cgroup/rigforge.slice -mindepth 1 -type d)" ] && [ -z "$(cat /sys/fs/cgroup/rigforge.slice/cgroup.procs)" ]; then
        printf 'shared-host: stopping an empty rigforge.slice left without a unit file by an earlier run\n'
        systemctl stop rigforge.slice || bad "could not stop the empty leftover rigforge.slice"
    fi
    if ! set_cfg ".shared_host = {cpu_quota_percent: 200, memory_max_mb: $mem, existing_host_tuning: \"preserve\"} | .threads //= 2 | .autotune = \"disabled\" | .pools[0].url = \"$PITHEAD_URL\"" soft; then
        [ "$marker_owned" = 0 ] || rm -rf "$worker/.rigforge-shared-host"
        bad "shared_host apply was refused on this rig (see set_cfg above)"
        return 0
    fi
    [ "$marker_owned" = 0 ] || rm -rf "$worker/.rigforge-shared-host"
    : >"$WLOG" 2>/dev/null || true
    if "$RIGFORGE" start >/dev/null 2>&1; then ok "shared-host miner started through the budget guard"; else bad "shared-host miner did not start"; fi
    if [ "$(systemctl show xmrig -p Slice --value)" = rigforge.slice ]; then ok "miner unit is placed in rigforge.slice"; else bad "miner unit is outside rigforge.slice"; fi
    cg=/sys/fs/cgroup/rigforge.slice
    if [ "$(cat "$cg/cpu.max" 2>/dev/null)" = "200000 100000" ] && [ "$(cat "$cg/memory.max" 2>/dev/null)" = "$((mem * 1048576))" ] &&
        [ "$(cat "$cg/memory.swap.max" 2>/dev/null)" = 0 ]; then
        ok "effective slice limits: cpu.max 200000/100000, memory.max ${mem} MiB, swap 0"
    else
        bad "effective slice limits differ: cpu.max '$(cat "$cg/cpu.max" 2>/dev/null)' memory.max '$(cat "$cg/memory.max" 2>/dev/null)' swap '$(cat "$cg/memory.swap.max" 2>/dev/null)'"
    fi
    pid=$(systemctl show xmrig -p MainPID --value)
    if [ "${pid:-0}" != 0 ] && grep -q '^0::/rigforge.slice/' "/proc/$pid/cgroup" 2>/dev/null; then ok "running miner process is accounted to rigforge.slice"; else bad "running miner process is not in rigforge.slice"; fi
    if jq -e '.cpu."huge-pages" == false and .cpu."memory-pool" == false and .cpu.yield == true and .cpu.priority == 1 and
        .randomx.wrmsr == false and .randomx.rdmsr == false and .randomx."1gb-pages" == false and .randomx.numa == false' "$GEN_CFG" >/dev/null; then
        ok "generated XMRig config uses ordinary pages, yield, priority 1 and no MSR tuning"
    else
        bad "generated XMRig config kept dedicated tuning"
    fi
    st="$("$RIGFORGE" status 2>&1 || true)"
    if [[ "$st" == *'effective CPU quota 200000/100000 us'* ]]; then
        ok "status reports the shared profile's effective limits"
    else
        printf '%s\n' "$st" | sed 's/^/shared-host: status reported /'
        bad "status does not report the effective shared limits"
    fi
    if wait_for_job 120; then ok "shared-host miner received a stratum job"; else
        _shared_host_diagnose
        bad "no stratum job within 120s under shared_host"
    fi
    if _shared_host_wait_share; then
        init=$(grep -oE 'dataset ready \([0-9]+ ms\)' "$WLOG" | tail -1 || true)
        ok "share accepted under shared_host (${init:-dataset init time not logged})"
    else
        _shared_host_diagnose
        bad "no accepted share within ${E2E_SHARED_SHARE_TIMEOUT:-600}s under shared_host"
    fi
    _shared_host_rebuild "$worker"
    peak=$(cat "$cg/memory.peak" 2>/dev/null || echo unavailable)
    printf 'shared-host: slice memory.peak=%s bytes, memory.max=%s bytes\n' "$peak" "$((mem * 1048576))"
    during=$(_shared_host_state)
    if [ "$during" = "$before" ]; then ok "unrelated host settings unchanged while shared"; else bad "host settings changed while shared: $(diff <(printf '%s\n' "$before") <(printf '%s\n' "$during") | tr '\n' ' ')"; fi
    "$RIGFORGE" stop >/dev/null 2>&1 || true
    if cp "$SAVED_CFG" "$CFG" && "$RIGFORGE" apply >/dev/null 2>&1 && _restore_xmrig; then ok "dedicated configuration and run state restored"; else bad "dedicated restoration failed"; fi
    cg=$(systemctl show xmrig -p ControlGroup --value)
    if [ -z "$(systemctl show rigforge.slice -p FragmentPath --value 2>/dev/null)" ] && [ "$(systemctl show rigforge.slice -p ActiveState --value)" = inactive ] &&
        [ "$(systemctl show xmrig -p Slice --value)" != rigforge.slice ] && [ "${cg#/rigforge.slice/}" = "$cg" ]; then ok "owned slice stopped and removed after disabling the profile"; else
        systemctl show rigforge.slice -p LoadState -p ActiveState -p FragmentPath 2>&1 | sed 's/^/shared-host: slice /'
        bad "rigforge.slice survived disabling the profile"
    fi
    after=$(_shared_host_state)
    if [ "$after" = "$before" ]; then ok "unrelated host settings unchanged after restoration"; else bad "host settings changed after restoration: $(diff <(printf '%s\n' "$before") <(printf '%s\n' "$after") | tr '\n' ' ')"; fi
}
