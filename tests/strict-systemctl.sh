#!/usr/bin/env bash
echo "[systemctl] $*" >>"${CALL_LOG:-/dev/null}"
[ "$1" = disable ] || exit 0
shift
units=()
for a in "$@"; do case "$a" in -*) ;; *) units+=("$a") ;; esac; done
for u in "${units[@]}"; do
    case "$u" in *.*) f="$u" ;; *) f="$u.service" ;; esac
    [ -f "$SYSTEMD_DIR/$f" ] || {
        echo "Failed to disable unit: Unit file $f does not exist." >&2; exit 1
    }
done
for u in "${units[@]}"; do echo "[disabled] $u" >>"${CALL_LOG:-/dev/null}"; done
