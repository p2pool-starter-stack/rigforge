#!/usr/bin/env bash
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

fail=0
check() {
    if [ "$2" -eq 0 ]; then printf 'ok: %s\n' "$1"; else
        printf 'FAIL: %s\n' "$1" >&2
        fail=1
    fi
}

cat >"$WORK/fake-apt" <<'FAKE'
#!/usr/bin/env bash
dir=$(dirname "$0")
echo "$*" >>"$dir/calls"
if [ "$1" = update ]; then exit 0; fi
n=$(($(cat "$dir/installs" 2>/dev/null || echo 0) + 1))
echo "$n" >"$dir/installs"
case "$(cat "$dir/mode")" in
fetch-then-ok)
    if [ "$n" -lt 2 ]; then
        echo "E: Failed to fetch http://archive.invalid/pool/x.deb  404  Not Found" >&2
        exit 100
    fi
    ;;
fetch-always)
    echo "E: Failed to fetch http://archive.invalid/pool/x.deb  404  Not Found" >&2
    exit 100
    ;;
broken-dep)
    echo "E: Unable to correct problems, you have held broken packages." >&2
    exit 100
    ;;
fetch-exit-1)
    echo "E: Failed to fetch http://archive.invalid/pool/x.deb  404  Not Found" >&2
    exit 1
    ;;
script-fail)
    echo "dpkg: error processing package rigforge (--configure)" >&2
    exit 1
    ;;
esac
FAKE
chmod +x "$WORK/fake-apt"

run() {
    : >"$WORK/calls"
    rm -f "$WORK/installs"
    printf '%s\n' "$1" >"$WORK/mode"
    set +e
    (
        APT_GET="$WORK/fake-apt" APT_RETRY_BACKOFF=0 APT_RETRY_TRIES=3
        # shellcheck source=tests/apt-retry.sh
        . "$ROOT/tests/apt-retry.sh"
        apt_retry install -y pkg
    ) >"$WORK/out" 2>&1
    rc=$?
    set -e
    installs=$(cat "$WORK/installs" 2>/dev/null || echo 0)
    updates=$(grep -c '^update' "$WORK/calls" || true)
}

run ok
check "a clean install runs once" "$([ "$rc" -eq 0 ] && [ "$installs" -eq 1 ] && [ "$updates" -eq 0 ] && echo 0 || echo 1)"

run fetch-then-ok
check "a fetch failure refreshes the index and the retry succeeds" "$([ "$rc" -eq 0 ] && [ "$installs" -eq 2 ] && [ "$updates" -eq 1 ] && echo 0 || echo 1)"

run fetch-always
check "a persistent fetch failure stops after three tries with the apt error and exit 100" "$([ "$rc" -eq 100 ] && [ "$installs" -eq 3 ] && grep -q 'Failed to fetch' "$WORK/out" && echo 0 || echo 1)"

run broken-dep
check "exit 100 without a fetch failure is not retried" "$([ "$rc" -eq 100 ] && [ "$installs" -eq 1 ] && [ "$updates" -eq 0 ] && grep -q 'held broken packages' "$WORK/out" && echo 0 || echo 1)"

run fetch-exit-1
check "a fetch error text with an exit other than 100 is not retried" "$([ "$rc" -eq 1 ] && [ "$installs" -eq 1 ] && [ "$updates" -eq 0 ] && grep -q 'Failed to fetch' "$WORK/out" && echo 0 || echo 1)"

run script-fail
check "a maintainer script failure is not retried" "$([ "$rc" -eq 1 ] && [ "$installs" -eq 1 ] && [ "$updates" -eq 0 ] && grep -q 'error processing package' "$WORK/out" && echo 0 || echo 1)"

exit "$fail"
