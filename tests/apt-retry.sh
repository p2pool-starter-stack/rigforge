#!/usr/bin/env bash
APT_RETRY_TRIES=${APT_RETRY_TRIES:-3}
APT_RETRY_BACKOFF=${APT_RETRY_BACKOFF:-5}
APT_GET=${APT_GET:-apt-get}

apt_retry() {
    local try=1 out rc
    while :; do
        set +e
        out=$("$APT_GET" "$@" 2>&1)
        rc=$?
        set -e
        if [ "$rc" -eq 0 ]; then
            return 0
        fi
        if [ "$rc" -ne 100 ] || ! grep -q 'Failed to fetch' <<<"$out" || [ "$try" -ge "$APT_RETRY_TRIES" ]; then
            printf '%s\n' "$out" >&2
            return "$rc"
        fi
        echo "apt fetch failed (attempt $try of $APT_RETRY_TRIES), refreshing the index and retrying" >&2
        sleep "$((APT_RETRY_BACKOFF * try))"
        "$APT_GET" update -qq >/dev/null 2>&1 || true
        try=$((try + 1))
    done
}
