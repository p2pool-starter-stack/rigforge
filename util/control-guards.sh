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

_control_update_check_listing() {
    local out="$1" run offered note=""
    run=$(printf '%s\n' "$out" | sed -n 's/^rig-update: running v\([0-9][0-9.]*\), release channel offers v\([0-9][0-9.]*\) .*/\1/p' | head -n1)
    offered=$(printf '%s\n' "$out" | sed -n 's/^rig-update: running v\([0-9][0-9.]*\), release channel offers v\([0-9][0-9.]*\) .*/\2/p' | head -n1)
    [ -n "$run" ] && [ -n "$offered" ] || return 1
    case "$out" in
    *replayed*) note="the release channel may have replayed an older listing" ;;
    *"stale or frozen"*) note="the release channel may be stale or frozen" ;;
    esac
    jq -n --arg r "$run" --arg o "$offered" --arg n "$note" --arg rf "${2:-}" --arg when "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '{kind: "appliance", listing_seen_at: $when, os: {running: $r, available: $o, newer: (([$r, $o] | map(split(".") | map(tonumber)) | .[0] < .[1]))}, rigforge: {running: $rf, available: null, note: "RigForge ships inside the OS bundle on an appliance"}, note: (if $n == "" then null else $n end)}'
}

_control_update_check_run() {
    local running body remote out rc=0
    running=$(tr -d '[:space:]' <"$(_lib_dir)/VERSION" 2>/dev/null || true)
    UPDATE_CHECK_FAIL=""
    UPDATE_CHECK_JSON=""
    if [ "${RIGFORGE_APPLIANCE:-0}" = 1 ]; then
        out=$(
            cd "${RIGFORGE_PITHEAD_DIR:-/data/pithead}" 2>/dev/null && [ -f ./pithead ] && [ -x ./pithead ] || exit 127
            timeout "${CONTROL_UPDATE_CHECK_TIMEOUT:-240}" ./pithead rig-update check 2>&1
        ) || rc=$?
        if [ "$rc" -eq 127 ] && [ -z "$out" ]; then
            UPDATE_CHECK_FAIL="this appliance image carries no pithead updater; nothing was checked"
            return 1
        fi
        printf '%s\n' "$out" | while IFS= read -r line; do printf 'control-update-check: %s\n' "$line" >&2; done
        if [ "$rc" -ne 0 ]; then
            UPDATE_CHECK_FAIL="the image updater refused the check (exit $rc); its reason is in this rig's journal (journalctl -u rigforge-control-update-check); nothing was changed"
            [ "$rc" -ne 124 ] || UPDATE_CHECK_FAIL="the image updater did not finish within ${CONTROL_UPDATE_CHECK_TIMEOUT:-240} seconds; nothing was changed"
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
    UPDATE_CHECK_JSON=$(jq -n --arg r "$running" --arg a "$remote" --arg when "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '{kind: "standalone", listing_seen_at: $when, os: null, rigforge: {running: $r, available: $a, newer: (($r | test("^[0-9]+\\.[0-9]+\\.[0-9]+$")) and (([$r, $a] | map(split(".") | map(tonumber))) | .[0] < .[1]))}, note: "standalone install: update with the git upgrade path"}')
}

control_update_check() {
    [ "$OS_TYPE" != "Linux" ] && error "control-update-check is driven by the rigforge-control-update-check.path unit and is Linux-only."
    local state="${RIGFORGE_CONTROL_STATE:-/var/lib/rigforge-control}" status cid staged acc thr=0
    # shellcheck disable=SC2034
    RIGFORGE_CONTROL_VERB=update-check
    status="$state/update-check-status.json"
    _control_spool_claim "$state/spool" update-check "$status" "" "could not secure staged update check (processing directory, move, or symlink)"
    [ -n "$staged" ] || return 0
    if ! [[ "$cid" =~ ^[0-9a-f]{16}$ ]]; then
        rm -f -- "$staged" "$RIGFORGE_CONTROL_ACTIVE"
        warn "control-update-check: refused a staged check with a malformed change id."
        return 0
    fi
    # shellcheck disable=SC2034
    RIGFORGE_CONTROL_TERMINAL_WRITTEN="" RIGFORGE_CONTROL_RUN=("$status" "$cid" "" "the update check ended before recording an outcome (aborted or killed); nothing was changed")
    trap _control_run_incomplete EXIT
    acc=$(stat -c %Y "$staged" 2>/dev/null) || acc=""
    rm -f "$staged"
    if ! [[ "$acc" =~ ^[0-9]+$ ]] || [ $(($(date +%s) - acc)) -gt 600 ]; then
        _control_status "$status" rejected "$cid" "" "refused: the update check request expired after waiting more than 600 seconds; nothing was requested" ""
        warn "control-update-check: $cid refused — expired."
        return 0
    fi
    _control_throttle_ok "${RIGFORGE_CONTROL_PROCESSING:-/run/rigforge-control}" update-check 60 || thr=$?
    if [ "$thr" -ne 0 ]; then
        local why="too soon since the last update check"
        [ "$thr" -eq 1 ] || why="the update check cooldown state is unavailable"
        _control_status "$status" throttled "$cid" "" "throttled: $why; nothing was requested" ""
        warn "control-update-check: $cid throttled — $why."
        return 0
    fi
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

# shellcheck source=util/control-release.sh
source "${RIGFORGE_LIB:-$(_script_dir)}/util/control-release.sh"

_control_update_trusted() {
    [ "$(id -u)" != 0 ] || [ -z "$(find -H "$@" -maxdepth 0 \( ! -user "${RIGFORGE_TRUST_USER:-root}" -o -perm -020 -o -perm -002 \) 2>/dev/null)" ]
}

_control_update_marker() { printf '%s/update-settle' "${RIGFORGE_CONTROL_STATE:-/var/lib/rigforge-control}"; }

_control_update_unmark() { rm -rf -- "$(_control_update_marker)" 2>/dev/null || true; }

_control_update_relock() {
    exec 8>"${RIGFORGE_CONTROL_LOCK:-/run/rigforge-control/consumer.lock}" && flock -x 8
}

_control_update_boot() { tr -d '[:space:]' <"${RIGFORGE_BOOT_ID_FILE:-/proc/sys/kernel/random/boot_id}" 2>/dev/null || true; }

_control_update_mark() {
    local base
    base=$(cd -P -- "${RIGFORGE_CONTROL_STATE:-/var/lib/rigforge-control}" 2>/dev/null && pwd -P) || return 0
    (cd -P -- "$base" && _control_status_put "$base" update-settle "$(_control_update_boot)") 2>/dev/null || true
}

_control_update_verdict() {
    local f="${RIGFORGE_PITHEAD_DIR:-/data/pithead}/rig-update.json" row
    UPDATE_V_STATE="" UPDATE_V_FROM="" UPDATE_V_TO="" UPDATE_V_TS=0
    [ -f "$f" ] && [ ! -L "$f" ] && _control_update_trusted "$f" || return 1
    row=$(timeout 5 head -c 65536 "$f" 2>/dev/null | jq -r 'select(type == "object") | [(.state | if type == "string" and test("\\A(pending|refused|updated|rolled_back)\\z") then . else "" end), (.from | if type == "string" and test("\\A[0-9]{1,6}(\\.[0-9]{1,6}){2}\\z") then . else "" end), (.to | if type == "string" and test("\\A[0-9]{1,6}(\\.[0-9]{1,6}){2}\\z") then . else "" end), (.ts | if type == "number" and . >= 0 and . < 1e12 then floor else 0 end)] | join("|")' 2>/dev/null) || return 1
    [ -n "$row" ] || return 1
    IFS='|' read -r UPDATE_V_STATE UPDATE_V_FROM UPDATE_V_TO UPDATE_V_TS <<<"$row"
    [ -n "$UPDATE_V_STATE" ]
}

_control_update_obj() {
    jq -nc --arg s "$UPDATE_V_STATE" --arg f "$UPDATE_V_FROM" --arg t "$UPDATE_V_TO" '{state: $s, from: (if $f == "" then null else $f end), to: (if $t == "" then null else $t end)}'
}

_control_update_settle() {
    local f="$1" row cid to epoch tries i=0 boot was
    row=""
    if [ -f "$f" ] && [ ! -L "$f" ]; then
        row=$(timeout 5 head -c 65536 "$f" 2>/dev/null | jq -r 'select(type == "object" and .status == "started") | [(.change_id // ""), (if (.update | type) == "object" and .update.state == "pending" then (.update.to // "") else "" end), ((.applied_at // "") | try fromdateiso8601 catch 0)] | join("|")' 2>/dev/null) || row=""
    fi
    IFS='|' read -r cid to epoch <<<"$row"
    if ! [[ "$cid" =~ ^[0-9a-f]{16}$ ]]; then
        _control_update_unmark
        return 0
    fi
    if [ -z "$to" ] && _control_update_verdict && [ "$UPDATE_V_STATE" != refused ] && [[ "$epoch" =~ ^[0-9]+$ ]] && [ "$UPDATE_V_TS" -ge "$epoch" ]; then
        to="$UPDATE_V_TO"
    fi
    if [ -z "$to" ]; then
        _control_status "$f" failed "$cid" "" "the update run ended before recording an outcome (aborted or killed); check this rig's journal (journalctl -u rigforge-control-update)" ""
        warn "control-update: $cid — a previous run ended before recording an outcome."
        _control_update_unmark
        return 0
    fi
    [[ "$to" =~ ^[0-9]{1,6}(\.[0-9]{1,6}){2}$ ]] || {
        _control_update_unmark
        return 0
    }
    tries="${CONTROL_UPDATE_SETTLE_TRIES:-24}"
    boot=$(_control_update_boot)
    was=""
    if [ -f "$(_control_update_marker)" ] && [ ! -L "$(_control_update_marker)" ]; then was=$(timeout 5 head -c 64 "$(_control_update_marker)" 2>/dev/null | tr -d '[:space:]') || was=""; fi
    [ -z "$boot" ] || [ "$was" != "$boot" ] || tries="${CONTROL_UPDATE_REBOOT_TRIES:-360}"
    while :; do
        if ! _control_update_verdict || [ "$UPDATE_V_TO" != "$to" ]; then
            _control_status "$f" failed "$cid" "" "the image updater's record no longer matches this update; check this rig" ""
            warn "control-update: $cid — the image updater's record does not match the update that was pending."
            break
        fi
        case "$UPDATE_V_STATE" in
        updated)
            RIGFORGE_CONTROL_UPDATE=$(_control_update_obj) _control_status "$f" applied "$cid" "" "" ""
            log "control-update: $cid applied — this rig now runs v$to."
            break
            ;;
        rolled_back)
            RIGFORGE_CONTROL_UPDATE=$(_control_update_obj) _control_status "$f" rolled_back "$cid" "" "the updated image did not come up and the bootloader fell back; this rig runs the previous version" ""
            warn "control-update: $cid rolled back — the updated image never came up."
            break
            ;;
        pending) : ;;
        *)
            _control_status "$f" failed "$cid" "" "the image updater's record no longer matches this update; check this rig" ""
            break
            ;;
        esac
        i=$((i + 1))
        if [ "$i" -ge "$tries" ]; then
            _control_status "$f" failed "$cid" "" "the image updater had not settled the update when the wait ended; check this rig (journalctl -u rigforge-control-update)" ""
            warn "control-update: $cid — the image updater has not settled the update; recorded as failed."
            break
        fi
        UPDATE_SLEPT=1
        exec 8>&-
        sleep "${CONTROL_UPDATE_SETTLE_SLEEP:-5}"
    done
    _control_update_unmark
}

_control_update_incomplete() {
    UPDATE_KEEP="${UPDATE_KEEP:-}"
    if [ -z "${RIGFORGE_CONTROL_TERMINAL_WRITTEN:-}" ] && [ -n "${UPDATE_START:-}" ] && [ "${#RIGFORGE_CONTROL_RUN[@]}" -eq 4 ] && _control_update_verdict && [ "$UPDATE_V_STATE" = pending ] && [ "$UPDATE_V_TS" -ge "$UPDATE_START" ]; then
        RIGFORGE_CONTROL_UPDATE=$(_control_update_obj) _control_status "${RIGFORGE_CONTROL_RUN[0]}" started "${RIGFORGE_CONTROL_RUN[1]}" "" "the image updater verified the update and is rebooting this rig; the verdict is recorded after the boot" ""
        RIGFORGE_CONTROL_TERMINAL_WRITTEN=1
        UPDATE_KEEP=1
    fi
    _control_run_incomplete
    [ -n "$UPDATE_KEEP" ] || _control_update_unmark
}

_control_update_handoff() {
    local dir="${RIGFORGE_PITHEAD_DIR:-/data/pithead}" limit="${CONTROL_UPDATE_TIMEOUT:-9000}" rc=0 fresh=""
    local -a args=()
    [ -z "$1" ] || args+=(--tag "$1")
    [ -z "$2" ] || args+=(--max-version "$2")
    exec 8>&-
    UPDATE_START=$(date +%s)
    (cd "$dir" && timeout "$limit" ./pithead rig-update install ${args[@]+"${args[@]}"}) >&2 || rc=$?
    if _control_update_verdict && [ "$UPDATE_V_TS" -ge "$UPDATE_START" ]; then fresh=1; fi
    UPDATE_RC=$rc UPDATE_FRESH=$fresh UPDATE_LIMIT=$limit
}

_control_update_dispatch() {
    local status="$1" cid="$2" staged="$3" acc tag="" coord="" dir="${RIGFORGE_PITHEAD_DIR:-/data/pithead}"
    acc=$(stat -c %Y "$staged" 2>/dev/null) || acc=""
    if jq -e 'type == "object" and ((keys - ["tag", "coordinator_version"]) | length) == 0 and all(.[]; type == "string")' "$staged" >/dev/null 2>&1; then
        tag=$(jq -r '.tag // ""' "$staged" 2>/dev/null) || tag="?"
        coord=$(jq -r '.coordinator_version // ""' "$staged" 2>/dev/null) || coord="?"
    else
        tag="?"
    fi
    rm -f "$staged"
    if [ "$tag" = "?" ] || { [ -n "$tag" ] && ! [[ "$tag" =~ ^v[0-9]{1,6}(\.[0-9]{1,6}){2}$ ]]; } || { [ -n "$coord" ] && ! [[ "$coord" =~ ^[0-9]{1,6}(\.[0-9]{1,6}){2}$ ]]; }; then
        _control_status "$status" rejected "$cid" "" "refused: the staged update request was malformed; nothing was changed" ""
        warn "control-update: $cid refused — malformed."
    elif ! [[ "$acc" =~ ^[0-9]+$ ]] || [ $(($(date +%s) - acc)) -gt 600 ]; then
        _control_status "$status" rejected "$cid" "" "refused: the update request expired after waiting more than 600 seconds; nothing was requested" ""
        warn "control-update: $cid refused — expired."
    elif [ "${RIGFORGE_APPLIANCE:-0}" != 1 ]; then
        _control_status "$status" rejected "$cid" "" "refused: this rig is not an appliance image; update it with the git upgrade path (control_upgrade); nothing was changed" ""
        warn "control-update: $cid refused — not an appliance image."
    elif ! [ -f "$dir/pithead" ] || ! [ -x "$dir/pithead" ]; then
        _control_status "$status" rejected "$cid" "" "this appliance image carries no pithead updater; nothing was updated" ""
        warn "control-update: $cid refused — no image updater at the appliance path."
    elif ! _control_update_trusted "$dir" "$dir/pithead"; then
        _control_status "$status" rejected "$cid" "" "refused: the image updater is not root-owned or is writable by others; nothing was changed" ""
        warn "control-update: $cid refused — the image updater is not root-owned."
    else
        # shellcheck disable=SC2034
        RIGFORGE_CONTROL_RUN=("$status" "$cid" "" "the update run ended before recording an outcome (aborted or killed); check this rig's journal (journalctl -u rigforge-control-update)")
        trap _control_update_incomplete EXIT
        _control_status "$status" started "$cid" "" "" ""
        _control_update_mark
        log "control-update: $cid handing off to the image updater (tag ${tag:-latest})..."
        _control_update_handoff "$tag" "$coord"
        _control_update_finish "$status" "$cid"
    fi
}

control_update() {
    [ "$OS_TYPE" != "Linux" ] && error "control-update is driven by the rigforge-control-update.path unit and is Linux-only."
    local state="${RIGFORGE_CONTROL_STATE:-/var/lib/rigforge-control}" status cid staged
    # shellcheck disable=SC2034
    RIGFORGE_CONTROL_VERB=update
    status="$state/update-status.json"
    UPDATE_START="" UPDATE_KEEP="" UPDATE_SLEPT=""
    _control_update_settle "$status"
    [ -z "$UPDATE_SLEPT" ] || _control_update_relock || {
        warn "control-update: could not take the privileged control lock again; the staged update waits for the next run."
        return 0
    }
    _control_spool_claim "$state/spool" update "$status" "" "could not secure staged update (processing directory, move, or symlink)"
    [ -n "$staged" ] || return 0
    if ! [[ "$cid" =~ ^[0-9a-f]{16}$ ]]; then
        rm -f -- "$staged" "$RIGFORGE_CONTROL_ACTIVE"
        warn "control-update: refused a staged update with a malformed change id."
        return 0
    fi
    # shellcheck disable=SC2034
    RIGFORGE_CONTROL_TERMINAL_WRITTEN="" RIGFORGE_CONTROL_RUN=()
    _control_update_dispatch "$status" "$cid" "$staged"
    trap - EXIT
    _control_run_incomplete
    [ -n "$UPDATE_KEEP" ] || _control_update_unmark
    # shellcheck disable=SC2034
    RIGFORGE_CONTROL_TERMINAL_WRITTEN="" RIGFORGE_CONTROL_RUN=() RIGFORGE_CONTROL_ACTIVE=""
    return 0
}

_control_update_finish() {
    local status="$1" cid="$2" rc="$UPDATE_RC" obj=""
    [ -z "$UPDATE_FRESH" ] || obj=$(_control_update_obj)
    if [ -n "$UPDATE_FRESH" ] && [ "$UPDATE_V_STATE" = pending ]; then
        local why="the image updater verified the update and is rebooting this rig; the verdict is recorded after the boot"
        [ "$rc" -eq 0 ] || why="the image updater recorded a pending update but did not confirm the reboot; check this rig; the verdict is recorded after the boot"
        RIGFORGE_CONTROL_UPDATE="$obj" _control_status "$status" started "$cid" "" "$why" ""
        RIGFORGE_CONTROL_TERMINAL_WRITTEN=1
        UPDATE_KEEP=1
        log "control-update: $cid handed off; the verdict is recorded after the reboot."
    elif [ "$rc" -eq 124 ]; then
        _control_status "$status" failed "$cid" "" "the image updater did not finish within $UPDATE_LIMIT seconds; check this rig's journal (journalctl -u rigforge-control-update)" ""
    elif [ "$rc" -eq 0 ]; then
        _control_status "$status" failed "$cid" "" "the image updater finished without recording a pending update; check this rig's journal (journalctl -u rigforge-control-update)" ""
    elif [ -n "$UPDATE_FRESH" ] && [ "$UPDATE_V_STATE" = refused ]; then
        RIGFORGE_CONTROL_UPDATE="$obj" _control_status "$status" rejected "$cid" "" "the image updater refused the update (exit $rc); its reason is in this rig's journal (journalctl -u rigforge-control-update); nothing was changed" ""
    else
        _control_status "$status" failed "$cid" "" "the image updater refused the update (exit $rc); its reason is in this rig's journal (journalctl -u rigforge-control-update); nothing was changed" ""
    fi
    warn "control-update: $cid finished (exit $rc)."
}
_control_drain_superseded() {
    local prefix="$1" winner="$2" f
    while IFS= read -r f; do
        { [ -n "$f" ] && [ "$f" != "$prefix-$winner.json" ]; } || continue
        [[ "$f" =~ ^"$prefix"-([0-9a-f]{16})\.json$ ]] && _control_status "$3" superseded "${BASH_REMATCH[1]}" "$4" "superseded by $winner" ""
        rm -rf -- "$f"
    done <<<"$5"
}
