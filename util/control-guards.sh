# shellcheck shell=bash
_control_upgrade_throttle_ok() (
    local dir="$1" lock="$1/.upgrade-throttle.lock" stamp="$1/upgrade-last" now tmp min="${CONTROL_UPGRADE_MIN_INTERVAL:-21600}" last=0
    [ ! -L "$dir" ] && [ -d "$dir" ] && [ "$(stat -c '%u:%g:%a' "$dir" 2>/dev/null)" = "0:0:700" ] || return 2
    if [ -e "$lock" ] || [ -L "$lock" ]; then
        [ ! -L "$lock" ] && [ -f "$lock" ] && [ "$(stat -c '%u:%g:%a:%h' "$lock" 2>/dev/null)" = "0:0:600:1" ] || return 2
    fi
    umask 077
    exec 9>>"$lock" 2>/dev/null || return 2
    flock -x 9 2>/dev/null || return 2
    if [ -e "$stamp" ] || [ -L "$stamp" ]; then
        [ ! -L "$stamp" ] && [ -f "$stamp" ] && [ "$(stat -c '%u:%g:%a:%h' "$stamp" 2>/dev/null)" = "0:0:600:1" ] || return 2
        last=$(cat "$stamp" 2>/dev/null) || return 2
    fi
    case "$last" in '' | *[!0-9]*) return 2 ;; esac
    now=$(date +%s) || return 2
    if [ $((now - last)) -lt "$min" ] 2>/dev/null; then
        return 1
    fi
    tmp=$(mktemp "$dir/.upgrade-last.XXXXXX") || return 2
    if ! printf '%s\n' "$now" >"$tmp" || ! mv -f "$tmp" "$stamp"; then
        rm -f "$tmp"
        return 2
    fi
    return 0
)

_control_upgrade_reown() {
    local dir="$1" ids uid gid f skip
    [ "$(id -u)" -eq 0 ] || return 0
    ids=$(stat -c '%u:%g' "$dir" 2>/dev/null) || return 0
    uid="${ids%%:*}" gid="${ids##*:}"
    [ "$uid" != 0 ] || return 0
    skip="$(printf '%s' "$dir" | sed 's/[][\\*?]/\\&/g')/data"
    while IFS= read -r -d '' f; do
        chown -h "$uid:$gid" "$f" 2>/dev/null || warn "control-upgrade: could not reown $f to $uid:$gid"
    done < <(find "$dir" -xdev -path "$skip" -prune -o \( ! -user "$uid" -o ! -group "$gid" \) -print0 2>/dev/null)
}

_control_upgrade_mark() {
    local m="$1/upgrade-pending"
    RIGFORGE_UPGRADE_UNMOVED="upgrade state unavailable under $1"
    if [ -e "$m" ] || [ -L "$m" ]; then
        [ ! -L "$m" ] && [ -f "$m" ] && [ "$(stat -c '%u:%g:%a:%h' "$m" 2>/dev/null)" = "0:0:600:1" ] || return 2
    fi
    # shellcheck disable=SC2034
    (umask 077 && : >"$m") && RIGFORGE_UPGRADE_UNMOVED=""
}

_control_upgrade_do() {
    local rc=0
    _control_upgrade_steps "$1" || rc=$?
    _control_upgrade_reown "$(_lib_dir)"
    return "$rc"
}

control_restart() {
    [ "$OS_TYPE" != "Linux" ] && error "control-restart is driven by the rigforge-control-restart.path unit and is Linux-only."
    parse_config
    local state="${RIGFORGE_CONTROL_STATE:-/var/lib/rigforge-control}" status cid staged
    # shellcheck disable=SC2034
    RIGFORGE_CONTROL_VERB=restart
    status="$state/status.json"
    _control_spool_claim "$state/spool" restart "$state/restart-refused.json" "" "could not secure staged restart (processing directory, move, or symlink)"
    [ -n "$staged" ] || return 0
    rm -f "$staged"
    exec 8>"${RIGFORGE_CONTROL_LOCK:-/run/rigforge-control/consumer.lock}" || error "Could not open the privileged control lock."
    if ! flock -xn 8; then
        _control_status "$state/restart-refused.json" rejected "$cid" "" "refused: an apply or upgrade holds the privileged control lock; nothing was restarted" ""
        warn "control-restart: $cid refused — an apply or upgrade is in flight."
        return 0
    fi
    # shellcheck disable=SC2034
    RIGFORGE_CONTROL_TERMINAL_WRITTEN="" RIGFORGE_CONTROL_RUN=("$status" "$cid" "" "the restart run ended before recording an outcome (aborted or killed); check the miner with status")
    trap _control_run_incomplete EXIT
    if [ -f "$WORKER_ROOT/watchdog.thermal-hold" ]; then
        _control_status "$status" rejected "$cid" "" "refused: the watchdog is holding the miner stopped above max_temp_c; nothing was restarted" ""
        warn "control-restart: $cid refused — thermal hold."
        return 0
    fi
    _control_status "$status" started "$cid" "" "" ""
    log "control-restart: $cid restarting $SERVICE_NAME..."
    if svc_restart && _wait_miner_live "${CONTROL_LIVE_TRIES:-20}"; then
        _control_status "$status" applied "$cid" "" "miner restarted and live" ""
        log "control-restart: $cid restarted."
    else
        _control_status "$status" failed "$cid" "" "the miner was restarted but did not report a live hashrate" ""
        warn "control-restart: $cid — the miner did not come back live."
    fi
}
