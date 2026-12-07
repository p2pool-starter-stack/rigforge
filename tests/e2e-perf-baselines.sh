#!/usr/bin/env bash
# shellcheck shell=bash
_perf_dir() {
    printf '%s' "${E2E_PERF_BASELINE_DIR:-/var/lib/rigforge-perf-baselines}"
}

_perf_migrate_legacy() {
    local d h f src dst
    d="$(_perf_dir)" h="$(hostname)"
    for f in "$h.json" "$h.history.jsonl"; do
        src="$HERE/tests/perf-baselines/$f" dst="$d/$f"
        [ -f "$src" ] && [ ! -e "$dst" ] || continue
        if mkdir -p "$d" 2>/dev/null && cp -p "$src" "$dst" 2>/dev/null; then
            printf '  \033[1;33m∙\033[0m saved %s to %s (a later checkout of another tag would replace or delete it)\n' "$src" "$dst"
        else
            printf '  \033[1;33m∙\033[0m could not save %s to %s; copy it out of the checkout before upgrading\n' "$src" "$d" >&2
        fi
    done
}
