#!/usr/bin/env bash
echo "[systemctl] $*" >>"${CALL_LOG:-/dev/null}"
[ "$1" = disable ] || exit 0
shift
units=()
now=no
for a in "$@"; do
    case "$a" in
    --now) now=yes ;;
    -*) ;;
    *) units+=("$a") ;;
    esac
done
for u in "${units[@]}"; do
    case "$u" in
    *.*) f="$u" ;;
    *) f="$u.service" ;;
    esac
    if [ ! -f "$SYSTEMD_DIR/$f" ]; then
        echo "Failed to disable unit: Unit file $f does not exist." >&2
        exit 1
    fi
done
for u in "${units[@]}"; do
    echo "[disabled] $u" >>"${CALL_LOG:-/dev/null}"
    [ "$now" = no ] || echo "[stopped] $u" >>"${CALL_LOG:-/dev/null}"
done
