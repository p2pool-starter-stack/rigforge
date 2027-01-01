# shellcheck shell=bash
_parse_log_ring_config() {
    local _logs=${_CV[21]}
    case "$_logs" in
    disabled | false | off | none | null | "") LOGS_MODE=disabled ;;
    enabled | true | on) LOGS_MODE=enabled ;;
    *) error "Invalid \"logs\" value '$_logs' in config.json — use \"disabled\" or \"enabled\"." ;;
    esac
    LOG_RING_MB=${_CV[22]}
    if ! _uint_in_range "$LOG_RING_MB" 1 64; then error "log_ring_mb must be a whole number of MB, 1-64 (got: $LOG_RING_MB)."; fi
}
install_log_ring() {
    [ "$OS_TYPE" == "Linux" ] || return 0
    local svc="$SYSTEMD_DIR/rigforge-log-ring.service"
    if [ "${LOGS_MODE:-disabled}" = "disabled" ]; then
        if [ -f "$svc" ]; then
            _disable_units rigforge-log-ring.service
            sudo rm -f "$svc"
            sudo systemctl daemon-reload 2>/dev/null || true
            log "Log ring disabled."
        fi
        return 0
    fi
    command -v python3 >/dev/null 2>&1 || {
        warn 'The log ring writer needs python3. Install it or disable logs in config.json.'
        return 1
    }
    local lr_bytes=$((${LOG_RING_MB:-2} * 1048576))
    local lr_args="--ring /run/rigforge-api/log-ring.jsonl --max-bytes $lr_bytes"
    if [ "$RIGFORGE_APPLIANCE" = 1 ]; then
        lr_args="--source journal --unit ${SERVICE_NAME:-xmrig} $lr_args"
    else
        lr_args="--source file --file ${WORKER_ROOT:-}/xmrig.log $lr_args"
    fi
    SCRIPT_DIR="$(_lib_dir)" LOG_RING_ARGS="$lr_args" envsubst '$SCRIPT_DIR $LOG_RING_ARGS' <"$(_lib_dir)/systemd/rigforge-log-ring.service.template" | sudo tee "$svc" >/dev/null || return 1
    sudo systemctl daemon-reload || return 1
    sudo systemctl enable ${ENABLE_RUNTIME:+"$ENABLE_RUNTIME"} rigforge-log-ring.service || return 1
    sudo systemctl restart rigforge-log-ring.service || return 1
}
_log_ring_failed() { warn "The log ring writer could NOT be reconciled; check journalctl -u rigforge-log-ring.service, then re-run 'sudo $0 $1'."; }
_log_ring_doctor() {
    [ -f "$CONFIG_JSON" ] || return 0
    case "$(jq -r '.logs // "disabled"' "$CONFIG_JSON" 2>/dev/null || true)" in
    enabled | true | on)
        if systemctl is-active --quiet rigforge-log-ring.service 2>/dev/null; then
            _ck_ok "log-ring writer is active" log-ring
            return 0
        fi
        _ck_warn "log-ring writer is not active — check journalctl -u rigforge-log-ring.service" log-ring
        return 1
        ;;
    esac
    return 0
}
