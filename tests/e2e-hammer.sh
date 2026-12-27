#!/usr/bin/env bash

hammer_start() {
    [ "$#" -gt 0 ] || return 2
    local had_m=0
    case $- in *m*) had_m=1 ;; esac
    set -m
    (
        exec 9<&-
        while :; do
            "$@" >/dev/null 2>&1 || true
        done
    ) &
    local pid=$!
    [ "$had_m" = 1 ] || set +m
    HAMMER_PIDS="${HAMMER_PIDS:+$HAMMER_PIDS }$pid"
}

hammer_stop() {
    local p
    for p in ${HAMMER_PIDS:-}; do
        kill -KILL -- "-$p" 2>/dev/null || kill -KILL "$p" 2>/dev/null || true
        wait "$p" 2>/dev/null || true
        kill -KILL -- "-$p" 2>/dev/null || true
    done
    HAMMER_PIDS=""
    return 0
}

api_impact_median_pct() {
    local tol=$1
    shift
    [ "$#" -gt 0 ] || return 2
    printf '%s\n' "$@" | awk -F: -v t="$tol" '
        NF == 2 && $1 > 0 { r[n++] = $2 / $1 * 100; next }
        { bad = 1 }
        END {
            if (!n || bad) { printf "invalid"; exit 2 }
            for (i = 1; i < n; i++) { v = r[i]; j = i - 1; while (j >= 0 && r[j] > v) { r[j + 1] = r[j]; j-- } r[j + 1] = v }
            m = (n % 2) ? r[(n - 1) / 2] : (r[n / 2 - 1] + r[n / 2]) / 2
            printf "%.2f", m
            exit !(m >= 100 - t)
        }'
}
