# shellcheck shell=bash
RIGFORGE_RELEASED_TOKEN_FILE="released-token"
RIGFORGE_RELEASED=""

_control_release_drop_staged() {
    local spool="$1" pat file rc=0
    for pat in pending-*.json upgrade-*.json update-*.json restart-*.json release-*.json; do
        for file in "$spool"/$pat; do
            [ -e "$file" ] || continue
            rm -f -- "$file" 2>/dev/null || rc=1
        done
    done
    return "$rc"
}

_control_release_write_token() {
    local file="$1" token="$2" tmp
    tmp="$file.$$.$RANDOM$RANDOM"
    if ! (set -C && umask 077 && printf '%s\n' "$token" >"$tmp") 2>/dev/null; then
        return 1
    fi
    if ! { [ -z "${RIGFORGE_OPERATOR:-}" ] || [ "$(id -u)" -ne 0 ] || chown -h "$RIGFORGE_OPERATOR" "$tmp"; } || ! mv -f "$tmp" "$file"; then
        rm -f "$tmp"
        return 1
    fi
}

_control_release_install() {
    local token="$1" cand="$CONFIG_JSON.release.$$" backup="$2"
    (umask 077 && T="$token" jq '.ACCESS_TOKEN = env.T | .api_allow_from = "" | .control = "disabled" | .control_upgrade = "disabled"' "$CONFIG_JSON" >"$cand") 2>/dev/null || {
        rm -f "$cand"
        return 1
    }
    if ! (CONFIG_JSON="$cand" && parse_config) >/dev/null 2>&1; then
        rm -f "$cand"
        return 1
    fi
    _rg_config_snapshot "$backup" && _fsync_paths "$backup" "$(dirname "$backup")" && chmod 600 "$cand" && _fsync_paths "$cand" && mv -f "$cand" "$CONFIG_JSON" || {
        rm -f "$cand"
        return 1
    }
    _fsync_paths "$CONFIG_JSON" "$(dirname "$CONFIG_JSON")" || warn "control-release: could not flush the re-keyed config.json; it is installed"
    return 0
}

control_release() {
    [ "$OS_TYPE" != "Linux" ] && error "control-release is driven by the rigforge-control-apply.path unit and is Linux-only."
    local state="${RIGFORGE_CONTROL_STATE:-/var/lib/rigforge-control}" spool status cid staged token tokfile backup rc=0 why="" stopped="" dropped=""
    spool="$state/spool"
    status="$state/status.json"
    compgen -G "$spool/release-*.json" >/dev/null || return 0
    # shellcheck disable=SC2034
    RIGFORGE_CONTROL_VERB=release
    _control_spool_claim "$spool" release "$status" "" "could not secure staged release (processing directory, move, or symlink)"
    [ -n "$staged" ] || return 0
    # shellcheck disable=SC2034
    RIGFORGE_CONTROL_TERMINAL_WRITTEN="" RIGFORGE_CONTROL_RUN=("$status" "$cid" "" "the release run ended before recording an outcome (aborted or killed); check config.json and $RIGFORGE_RELEASED_TOKEN_FILE, then re-run apply")
    trap _control_run_incomplete EXIT
    if ! [[ "$cid" =~ ^[0-9a-f]{16}$ ]] || ! jq -e '. == {"release": true}' "$staged" >/dev/null 2>&1; then
        rm -f "$staged"
        _control_status "$status" rejected "$cid" "" "refused: the staged release request was malformed; nothing was changed" ""
        warn "control-release: $cid refused — malformed."
    else
        rm -f "$staged"
        parse_config
        tokfile="$(_state_dir)/$RIGFORGE_RELEASED_TOKEN_FILE"
        token=$(od -An -N32 -tx1 /dev/urandom 2>/dev/null | tr -d ' \n')
        backup="$(_state_dir)/config-backups/config-$(date -u +%Y%m%d-%H%M%S).json"
        if [ "${#token}" -ne 64 ]; then
            why="could not mint a new token"
        elif ! _control_release_write_token "$tokfile" "$token"; then
            why="could not write the new token to $tokfile"
        elif ! _control_release_install "$token" "$backup"; then
            rm -f "$tokfile"
            why="could not install the re-keyed config.json"
        fi
        if [ -n "$why" ]; then
            _control_status "$status" failed "$cid" "" "$why; the old token is still in force" ""
            warn "control-release: $cid failed — $why."
        else
            _stop_control_receiver && stopped=1
            _control_release_drop_staged "$spool" && dropped=1
            if [ -z "$stopped" ]; then
                _control_status "$status" failed "$cid" "" "config.json is re-keyed but the control receiver could not be stopped and still holds the old token; stop rigforge-control.service, then run rigforge.sh apply" ""
                warn "control-release: $cid — the control receiver could not be stopped."
            else
                if RIGFORGE_CONFIG_SOURCE=control RIGFORGE_CONFIG_CHANGE_ID="$cid" _control_do_apply; then
                    if [ -z "$dropped" ]; then
                        rc=1
                        _control_status "$status" failed "$cid" "" "config.json is re-keyed and the old token is revoked, but one or more staged requests could not be removed and may still be queued; run rigforge.sh apply on the rig and check $spool" ""
                        warn "control-release: $cid — the re-key is in force but staged-request cleanup was incomplete."
                    else
                        _control_status "$status" applied "$cid" "" "re-keyed: the old token and every read token derived from it are revoked; the new token is in $tokfile" ""
                    fi
                else
                    rc=1
                    sudo systemctl restart rigforge-api.service 2>/dev/null || true
                    _control_status "$status" failed "$cid" "" "config.json is re-keyed and the control receiver is stopped, but the apply did not complete, so the miner may still serve the old token on its own API; run rigforge.sh apply on the rig" ""
                fi
                log "control-release: $cid re-keyed (rc=$rc); new token in $tokfile."
            fi
            RIGFORGE_RELEASED=1
        fi
    fi
    trap - EXIT
    _control_run_incomplete
    # shellcheck disable=SC2034
    RIGFORGE_CONTROL_TERMINAL_WRITTEN="" RIGFORGE_CONTROL_RUN=() RIGFORGE_CONTROL_ACTIVE=""
    return 0
}

control_release_then_apply() {
    RIGFORGE_RELEASED=""
    control_release
    # shellcheck disable=SC2034
    RIGFORGE_CONTROL_VERB=""
    [ -n "$RIGFORGE_RELEASED" ] || control_apply
}
