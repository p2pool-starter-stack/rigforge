#!/usr/bin/env bash

_restore_validate() {
    (CONFIG_JSON="$1" && parse_config) >/dev/null 2>&1
}

_restore_commit() {
    local wr="$2" backups snap && backups="$(_state_dir)/config-backups"
    if [ -f "$CONFIG_JSON" ]; then
        snap="$backups/config-$(date -u +%Y%m%d-%H%M%S)-restore-$$.json"
        if ! _rg_config_snapshot "$snap"; then
            error "Could not snapshot config.json to $backups — existing config left untouched."
        fi
        _sweep_config_backups "$backups" || true
        log "Previous config saved to $snap"
    fi
    _config_replace "$1/config.json" || error "Could not write $CONFIG_JSON."
    _stamp_config_meta restore
    local restored="config.json" f owned=("$CONFIG_JSON")
    [ "$(id -u)" -ne 0 ] || WORKER_ROOT="$wr" _rg_claim_worker || ! WORKER_ROOT="$wr" _rg_worker_kept >/dev/null || error "Could not keep $wr root-owned; the tuning was not restored."
    for f in tune-overrides.json rigforge-tune.json rigforge-bios.json; do
        if [ -f "$1/$f" ]; then
            [ -d "$wr" ] || owned+=("$wr")
            mkdir -p "$wr" 2>/dev/null || sudo mkdir -p "$wr"
            cp "$1/$f" "$wr/$f" 2>/dev/null || sudo cp "$1/$f" "$wr/$f"
            owned+=("$wr/$f")
            [ "$f" != tune-overrides.json ] || sudo rm -f "$wr/tune-overrides-pre.json" 2>/dev/null || true
            restored="$restored $f"
        fi
    done

    log "Restored: $restored"
    case " $restored " in
    *" tune-overrides.json "*)
        warn "Tuning is CPU-specific — only reuse it between identical CPUs; on different hardware, re-tune ('sudo $0 tune')."
        ;;
    esac
    log "Next: 'sudo $0 setup' to build + apply (or 'sudo $0 apply' if XMRig is already built)."
    WORKER_ROOT="$wr" _reown_worker "${owned[@]}"
}
