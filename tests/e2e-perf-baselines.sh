#!/usr/bin/env bash
# shellcheck shell=bash
_perf_dir() {
    printf '%s' "${E2E_PERF_BASELINE_DIR:-/var/lib/rigforge-perf-baselines}"
}

_perf_migrate_legacy() {
    local d h f src dst rev p
    d="$(_perf_dir)" h="$(hostname)"
    for f in "$h.json" "$h.history.jsonl"; do
        p="tests/perf-baselines/$f" src="$HERE/tests/perf-baselines/$f" dst="$d/$f"
        [ ! -e "$dst" ] || continue
        if [ -f "$src" ]; then
            if mkdir -p "$d" 2>/dev/null && cp -p "$src" "$dst" 2>/dev/null; then
                printf '  \033[1;33m∙\033[0m saved %s to %s (a later checkout of another tag would replace or delete it)\n' "$src" "$dst"
            else
                printf '  \033[1;33m∙\033[0m could not save %s to %s; copy it out of the checkout before upgrading\n' "$src" "$d" >&2
            fi
            continue
        fi
        rev=$(git -C "$HERE" -c safe.directory="$HERE" log -1 --format=%H -- "$p" 2>/dev/null) || rev=""
        [ -n "$rev" ] || continue
        if mkdir -p "$d" 2>/dev/null && { git -C "$HERE" -c safe.directory="$HERE" show "$rev:$p" || git -C "$HERE" -c safe.directory="$HERE" show "$rev^:$p"; } >"$dst.tmp" 2>/dev/null && mv "$dst.tmp" "$dst"; then
            printf '  \033[1;33m∙\033[0m restored %s from git history (%s) to %s; an uncommitted re-recording discarded by the update is not recoverable\n' "$p" "${rev:0:12}" "$dst"
        else
            rm -f "$dst.tmp" 2>/dev/null
            printf '  \033[1;33m∙\033[0m could not restore %s from git history to %s\n' "$p" "$d" >&2
        fi
    done
}
