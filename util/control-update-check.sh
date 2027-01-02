# shellcheck shell=bash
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
            _control_update_trusted . ./pithead || exit 126
            timeout "${CONTROL_UPDATE_CHECK_TIMEOUT:-240}" ./pithead rig-update check 2>&1
        ) || rc=$?
        if [ "$rc" -eq 127 ] && [ -z "$out" ]; then
            UPDATE_CHECK_FAIL="this appliance image carries no pithead updater; nothing was checked"
            return 1
        fi
        if [ "$rc" -eq 126 ] && [ -z "$out" ]; then
            UPDATE_CHECK_FAIL="refused: the image updater is not root-owned or is writable by others; nothing was changed"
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
