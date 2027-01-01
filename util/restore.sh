#!/usr/bin/env bash

_restore_validate() {
    (CONFIG_JSON="$1" && parse_config) >/dev/null 2>&1
}

_restore_put() {
    local dir="$2" out="$2/$3" near="$2" real as=()
    while [ ! -e "$near" ]; do near=$(dirname "$near"); done
    real=$(cd -P "$near" 2>/dev/null && pwd -P) || return 1
    if _rg_keeps_root "$near" "$real"; then
        [ "$(id -u)" = 0 ] || as=(sudo)
    elif [ "$(id -u)" = 0 ] && [ "$REAL_USER" != root ]; then
        as=(sudo -u "$REAL_USER")
    fi
    ${as[@]+"${as[@]}"} mkdir -p "$dir" || return 1
    local tmp
    tmp=$(${as[@]+"${as[@]}"} mktemp -u "$dir/.rigforge-restore.XXXXXX") || return 1
    if ! ${as[@]+"${as[@]}"} sh -c 'umask 022 && set -C && cat >"$1"' sh "$tmp" <"$1"; then
        ${as[@]+"${as[@]}"} rm -f "$tmp" || true
        return 1
    fi
    if [ -d "$out" ] && [ ! -L "$out" ]; then
        ${as[@]+"${as[@]}"} rm -f "$tmp" || true
        return 1
    fi
    if ! { ${as[@]+"${as[@]}"} mv -fT "$tmp" "$out" 2>/dev/null || ${as[@]+"${as[@]}"} mv -fh "$tmp" "$out"; }; then
        ${as[@]+"${as[@]}"} rm -f "$tmp" || true
        return 1
    fi
    [ "$3" != tune-overrides.json ] || ${as[@]+"${as[@]}"} rm -f "$dir/tune-overrides-pre.json" || return 1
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
    local restored="config.json" f
    [ "$(id -u)" -ne 0 ] || WORKER_ROOT="$wr" _rg_claim_worker || ! WORKER_ROOT="$wr" _rg_worker_kept >/dev/null || error "Could not keep $wr root-owned; the tuning was not restored."
    for f in tune-overrides.json rigforge-tune.json rigforge-bios.json; do
        if [ -f "$1/$f" ]; then
            _restore_put "$1/$f" "$wr" "$f" || error "Could not write $wr/$f; config.json is restored, the tuning is not."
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
    WORKER_ROOT="$wr" _reown_worker "$CONFIG_JSON"
}
