#!/usr/bin/env bash
# shellcheck disable=SC2034

GRUB_DROPIN_NAME="99-rigforge.cfg"

_grub_managed_tokens() {
    local tok out=""
    set -f
    for tok in $1; do
        case "$tok" in
        hugepagesz=* | hugepages=* | default_hugepagesz=* | msr.allow_writes=*)
            [[ "$tok" =~ ^[A-Za-z0-9_.]+=[A-Za-z0-9_.]+$ ]] && out="${out:+$out }$tok"
            ;;
        esac
    done
    set +f
    printf '%s' "$out"
}

_grub_cfg_has_tokens() {
    awk -v want="$2" 'BEGIN { n = split(want, w, " ") }
        /^[[:space:]]*linux/ { found = 0; managed = 0; for (j = 1; j <= NF; j++) if ($j ~ /^(hugepagesz|hugepages|default_hugepagesz|msr\.allow_writes)=/) managed++; for (i = 1; i <= n; i++) { ok = 0; for (j = 1; j <= NF; j++) if ($j == w[i]) ok = 1; found += ok } if (found == n && managed == n) { hit = 1; exit } }
        END { exit hit ? 0 : 1 }' "$1"
}

_grub_dropin_body() {
    cat <<BODY
_rf=""
set -f
for _t in \$GRUB_CMDLINE_LINUX_DEFAULT; do
    case "\$_t" in
    hugepagesz=* | hugepages=* | default_hugepagesz=* | msr.allow_writes=*) ;;
    *) _rf="\${_rf:+\$_rf }\$_t" ;;
    esac
done
set +f
GRUB_CMDLINE_LINUX_DEFAULT="\${_rf:+\$_rf }$1"
unset _rf _t
BODY
}

grub_dropin_ensure() {
    local tokens dir="${GRUB_DROPIN_DIR:-/etc/default/grub.d}" cfg="${GRUB_CFG:-/boot/grub/grub.cfg}" file body
    tokens=$(_grub_managed_tokens "$1")
    [ -n "$tokens" ] || return 0
    if [ ! -r "$cfg" ]; then
        warn "Cannot read $cfg to verify the HugePages reservation; check it holds: $tokens"
        return 0
    fi
    file="$dir/$GRUB_DROPIN_NAME"
    body=$(_grub_dropin_body "$tokens")
    if _grub_cfg_has_tokens "$cfg" "$tokens" && { [ ! -e "$file" ] || [ "$(cat "$file")" = "$body" ]; }; then
        return 0
    fi
    if ! { sudo mkdir -p "$dir" && printf '%s\n' "$body" | sudo tee "$file" >/dev/null; }; then
        warn "Could not write $file: the HugePages reservation is not in effect in the generated GRUB config."
        return 1
    fi
    command -v update-grub >/dev/null && sudo update-grub || {
        warn "'update-grub' failed after writing $file; the HugePages reservation is not in effect yet."
        return 1
    }
    REBOOT_REQUIRED=true
    if _grub_cfg_has_tokens "$cfg" "$tokens"; then
        log "A GRUB drop-in overrode GRUB_CMDLINE_LINUX_DEFAULT; $file re-applies the HugePages parameters."
        return 0
    fi
    warn "The generated GRUB config still lacks '$tokens' after $file: the HugePages reservation is not in effect. Set the kernel parameters by hand."
    return 1
}
