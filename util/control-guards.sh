# shellcheck shell=bash
_control_throttle_ok() (
    local dir="$1" name="$2" now tmp min="$3" last=0
    local lock="$dir/.$name-throttle.lock" stamp="$dir/$name-last"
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
    tmp=$(mktemp "$dir/.$name-last.XXXXXX") || return 2
    if ! printf '%s\n' "$now" >"$tmp" || ! mv -f "$tmp" "$stamp"; then
        rm -f "$tmp"
        return 2
    fi
    return 0
)

_control_upgrade_throttle_ok() { _control_throttle_ok "$1" upgrade "${CONTROL_UPGRADE_MIN_INTERVAL:-21600}"; }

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

_control_restart_hot() {
    local t
    hot=""
    if [ -f "$WORKER_ROOT/watchdog.thermal-hold" ]; then
        hot="the watchdog is holding the miner stopped above max_temp_c"
    elif [ -n "${MAX_TEMP_C:-}" ] && t=$(_read_temp 2>/dev/null) && [ -n "$t" ] && awk -v t="$t" -v m="$MAX_TEMP_C" 'BEGIN { exit !(t > m) }'; then
        hot="temp ${t}°C is above max_temp_c=${MAX_TEMP_C}°C, so the watchdog would stop the miner"
    fi
    [ -n "$hot" ]
}

control_restart() {
    [ "$OS_TYPE" != "Linux" ] && error "control-restart is driven by the rigforge-control-restart.path unit and is Linux-only."
    local state="${RIGFORGE_CONTROL_STATE:-/var/lib/rigforge-control}" status refused cid staged hot acc ok=0 thr=0
    # shellcheck disable=SC2034
    RIGFORGE_CONTROL_VERB=restart
    status="$state/status.json" refused="$state/restart-refused.json"
    _control_spool_claim "$state/spool" restart "$refused" "" "could not secure staged restart (processing directory, move, or symlink)"
    [ -n "$staged" ] || return 0
    if ! [[ "$cid" =~ ^[0-9a-f]{16}$ ]]; then
        rm -f -- "$staged" "$RIGFORGE_CONTROL_ACTIVE"
        warn "control-restart: refused a staged restart with a malformed change id."
        return 0
    fi
    # shellcheck disable=SC2034
    RIGFORGE_CONTROL_TERMINAL_WRITTEN="" RIGFORGE_CONTROL_RUN=("$refused" "$cid" "" "the restart run ended before recording an outcome (aborted, killed, or the config did not parse); check the miner with status")
    trap _control_run_incomplete EXIT
    acc=$(stat -c %Y "$staged" 2>/dev/null) || acc=""
    rm -f "$staged"
    if ! [[ "$acc" =~ ^[0-9]+$ ]] || [ $(($(date +%s) - acc)) -gt 600 ]; then
        _control_status "$refused" rejected "$cid" "" "refused: the restart request expired after waiting more than 600 seconds; nothing was restarted" ""
        warn "control-restart: $cid refused — expired."
        return 0
    fi
    exec 8>"${RIGFORGE_CONTROL_LOCK:-/run/rigforge-control/consumer.lock}" || error "Could not open the privileged control lock."
    if ! flock -xn 8; then
        _control_status "$refused" rejected "$cid" "" "refused: an apply or upgrade holds the privileged control lock; nothing was restarted" ""
        warn "control-restart: $cid refused — an apply or upgrade is in flight."
        return 0
    fi
    # shellcheck disable=SC2034
    RIGFORGE_CONTROL_RUN[0]="$status"
    parse_config
    if _control_restart_hot; then
        _control_status "$status" rejected "$cid" "" "refused: $hot; nothing was restarted" ""
        warn "control-restart: $cid refused — $hot."
        return 0
    fi
    _control_throttle_ok "${RIGFORGE_CONTROL_PROCESSING:-/run/rigforge-control}" restart 60 || thr=$?
    if [ "$thr" -ne 0 ]; then
        local why="too soon since the last restart"
        [ "$thr" -eq 1 ] || why="the restart cooldown state is unavailable"
        _control_status "$status" throttled "$cid" "" "throttled: $why; nothing was restarted" ""
        warn "control-restart: $cid throttled — $why."
        return 0
    fi
    _control_status "$status" started "$cid" "" "" ""
    log "control-restart: $cid restarting $SERVICE_NAME..."
    svc_restart && _wait_miner_live "${CONTROL_LIVE_TRIES:-20}" && ok=1
    if [ -f "$WORKER_ROOT/watchdog.thermal-hold" ]; then
        sudo systemctl stop "$SERVICE_NAME" 2>/dev/null || true
        _control_status "$status" failed "$cid" "" "the watchdog took a thermal hold during the restart, so the miner was stopped again" ""
        warn "control-restart: $cid — the watchdog took a thermal hold during the restart; the miner was stopped again."
    elif [ "$ok" -eq 1 ]; then
        _control_status "$status" applied "$cid" "" "miner restarted and live" ""
        log "control-restart: $cid restarted."
    else
        _control_status "$status" failed "$cid" "" "the miner was restarted but did not report a live hashrate" ""
        warn "control-restart: $cid — the miner did not come back live."
    fi
}

_control_update_check_units() {
    local svc="$SYSTEMD_DIR/rigforge-control-update-check.service" path="$SYSTEMD_DIR/rigforge-control-update-check.path"
    if [ "${1:-}" = remove ]; then
        [ ! -f "$path" ] || sudo systemctl disable ${ENABLE_RUNTIME:+"$ENABLE_RUNTIME"} --now rigforge-control-update-check.path 2>/dev/null || return 1
        sudo rm -f "$svc" "$path"
        return 0
    fi
    RIGFORGE_OPERATOR="$REAL_USER" RIGFORGE_APPLIANCE="$RIGFORGE_APPLIANCE" SCRIPT_DIR="$(_lib_dir)" SYSTEMD_DIR="$SYSTEMD_DIR" \
        envsubst '$RIGFORGE_OPERATOR $RIGFORGE_APPLIANCE $SCRIPT_DIR $SYSTEMD_DIR' \
        <"$(_lib_dir)/systemd/rigforge-control-update-check.service.template" | _unit_split_env | sudo tee "$svc" >/dev/null || return 1
    sudo tee "$path" <"$(_lib_dir)/systemd/rigforge-control-update-check.path.template" >/dev/null
}

_control_update_check_listing() {
    local out="$1" run offered note
    run=$(printf '%s\n' "$out" | sed -n 's/^rig-update: running v\([0-9][0-9.]*\), release channel offers v\([0-9][0-9.]*\) .*/\1/p' | head -n1)
    offered=$(printf '%s\n' "$out" | sed -n 's/^rig-update: running v\([0-9][0-9.]*\), release channel offers v\([0-9][0-9.]*\) .*/\2/p' | head -n1)
    [ -n "$run" ] && [ -n "$offered" ] || return 1
    note=$(printf '%s\n' "$out" | sed -n 's/^rig-update: //p' | grep -v '^running v' | grep -v '^this rig already runs' | head -n1 || true)
    jq -n --arg r "$run" --arg o "$offered" --arg n "$note" --arg rf "${2:-}" --arg when "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '{
        kind: "appliance", listing_seen_at: $when,
        os: {running: $r, available: $o, newer: (([$r, $o] | map(split(".") | map(tonumber)) | .[0] < .[1]))},
        rigforge: {running: $rf, available: null, note: "RigForge ships inside the OS bundle on an appliance"},
        note: (if $n == "" then null else $n end)}'
}

_control_update_check_run() {
    local running body remote out rc=0
    running=$(tr -d '[:space:]' <"$(_lib_dir)/VERSION" 2>/dev/null || true)
    UPDATE_CHECK_FAIL=""
    UPDATE_CHECK_JSON=""
    if [ "${RIGFORGE_APPLIANCE:-0}" = 1 ]; then
        command -v "${RIGFORGE_PITHEAD:-pithead}" >/dev/null 2>&1 || {
            UPDATE_CHECK_FAIL="this appliance image carries no pithead updater; nothing was checked"
            return 1
        }
        out=$(timeout "${CONTROL_UPDATE_CHECK_TIMEOUT:-240}" "${RIGFORGE_PITHEAD:-pithead}" rig-update check 2>&1) || rc=$?
        if [ "$rc" -ne 0 ]; then
            UPDATE_CHECK_FAIL=$(printf '%s\n' "$out" | sed -n 's/^rig-update: //p' | tail -n1 | cut -c1-300)
            [ "$rc" -ne 124 ] || UPDATE_CHECK_FAIL="the image updater did not finish within ${CONTROL_UPDATE_CHECK_TIMEOUT:-240} seconds; nothing was changed"
            : "${UPDATE_CHECK_FAIL:=the image updater refused the check (exit $rc); nothing was changed}"
            return 1
        fi
        UPDATE_CHECK_JSON=$(_control_update_check_listing "$out" "$running") || {
            UPDATE_CHECK_FAIL="the image updater's answer could not be read; nothing was changed"
            return 1
        }
        return 0
    fi
    body=$(_fetch_curl -fsS --max-time 30 "https://api.github.com/repos/p2pool-starter-stack/rigforge/releases/latest" 2>/dev/null) || body=""
    remote=$(printf '%s' "$body" | jq -r '.tag_name // empty' 2>/dev/null || true)
    remote="${remote#v}"
    if ! [[ "$remote" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        UPDATE_CHECK_FAIL="the RigForge release listing could not be read$([ -z "$(_tor_socks5 2>/dev/null)" ] || printf ' through tor_socks5 (no direct fallback)'); nothing was changed"
        return 1
    fi
    UPDATE_CHECK_JSON=$(jq -n --arg r "$running" --arg a "$remote" --arg when "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '{
        kind: "standalone", listing_seen_at: $when, os: null,
        rigforge: {running: $r, available: $a, newer: (($r | test("^[0-9]+\\.[0-9]+\\.[0-9]+$")) and (([$r, $a] | map(split(".") | map(tonumber))) | .[0] < .[1]))},
        note: "standalone install: update with the git upgrade path"}')
}

control_update_check() {
    [ "$OS_TYPE" != "Linux" ] && error "control-update-check is driven by the rigforge-control-update-check.path unit and is Linux-only."
    local state="${RIGFORGE_CONTROL_STATE:-/var/lib/rigforge-control}" status refused cid staged acc
    # shellcheck disable=SC2034
    RIGFORGE_CONTROL_VERB=update-check
    status="$state/status.json" refused="$state/update-check-refused.json"
    _control_spool_claim "$state/spool" update-check "$refused" "" "could not secure staged update check (processing directory, move, or symlink)"
    [ -n "$staged" ] || return 0
    if ! [[ "$cid" =~ ^[0-9a-f]{16}$ ]]; then
        rm -f -- "$staged" "$RIGFORGE_CONTROL_ACTIVE"
        warn "control-update-check: refused a staged check with a malformed change id."
        return 0
    fi
    # shellcheck disable=SC2034
    RIGFORGE_CONTROL_TERMINAL_WRITTEN="" RIGFORGE_CONTROL_RUN=("$refused" "$cid" "" "the update check ended before recording an outcome (aborted or killed); nothing was changed")
    trap _control_run_incomplete EXIT
    acc=$(stat -c %Y "$staged" 2>/dev/null) || acc=""
    rm -f "$staged"
    if ! [[ "$acc" =~ ^[0-9]+$ ]] || [ $(($(date +%s) - acc)) -gt 600 ]; then
        _control_status "$refused" rejected "$cid" "" "refused: the update check request expired after waiting more than 600 seconds; nothing was requested" ""
        warn "control-update-check: $cid refused — expired."
        return 0
    fi
    exec 8>"${RIGFORGE_CONTROL_LOCK:-/run/rigforge-control/consumer.lock}" || error "Could not open the privileged control lock."
    if ! flock -xn 8; then
        _control_status "$refused" rejected "$cid" "" "refused: an apply, upgrade or restart holds the privileged control lock; nothing was requested" ""
        warn "control-update-check: $cid refused — another control run is in flight."
        return 0
    fi
    # shellcheck disable=SC2034
    RIGFORGE_CONTROL_RUN[0]="$status"
    parse_config
    _control_status "$status" started "$cid" "" "" ""
    log "control-update-check: $cid checking the release channel..."
    if _control_update_check_run; then
        RIGFORGE_CONTROL_EXTRA="$UPDATE_CHECK_JSON" _control_status "$status" applied "$cid" "" "" ""
        log "control-update-check: $cid done."
    else
        _control_status "$status" failed "$cid" "" "$UPDATE_CHECK_FAIL" ""
        warn "control-update-check: $cid failed — $UPDATE_CHECK_FAIL."
    fi
}
