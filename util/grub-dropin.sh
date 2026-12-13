#!/usr/bin/env bash
# shellcheck disable=SC2034

GRUB_DROPIN_NAME="99-rigforge.cfg"
GRUB_DROPIN_MARKER="# RigForge managed: written by setup, safe to delete"
GRUB_STRIP_SED='s/(^|[[:blank:]])(hugepagesz|hugepages|default_hugepagesz|msr\.allow_writes)=[^[:blank:]]*//g; s/^[[:blank:]]+//'
GRUB_DROPIN_WROTE=false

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

_grub_cfg_default_tokens() {
    awk '/^[[:space:]]*menuentry[[:space:]]/ { inside = 1; next }
        inside && /^[[:space:]]*linux(16|efi)?[[:space:]]/ {
            out = ""
            for (j = 1; j <= NF; j++) if ($j ~ /^(hugepagesz|hugepages|default_hugepagesz|msr\.allow_writes)=/) out = out (out == "" ? "" : " ") $j
            print "L:" out
            exit
        }'
}

_grub_dropin_body() {
    local body
    body=$(
        cat <<'BODY'
@MARKER@
_rf=$(printf '%s' "$GRUB_CMDLINE_LINUX_DEFAULT" | sed -E '@STRIP@')
GRUB_CMDLINE_LINUX_DEFAULT="${_rf:+$_rf }@TOKENS@"
unset _rf
BODY
    )
    body="${body//@MARKER@/$GRUB_DROPIN_MARKER}"
    body="${body//@STRIP@/$GRUB_STRIP_SED}"
    printf '%s' "${body//@TOKENS@/$1}"
}

_grub_selected_is_first() {
    local sel
    sel=$(sed -n 's/^[[:blank:]]*\(export[[:blank:]]\{1,\}\)\{0,1\}GRUB_DEFAULT=//p' "$GRUB_DEFAULT" "$1"/*.cfg 2>/dev/null | tail -n1 | tr -d "\"' ")
    [ -z "$sel" ] || [ "$sel" = 0 ]
}

_grub_dropin_dir() {
    printf '%s' "${GRUB_DROPIN_DIR:-${GRUB_DEFAULT%/*}/grub.d}"
}

grub_dropin_remove() {
    local file
    file="$(_grub_dropin_dir)/$GRUB_DROPIN_NAME"
    sudo rm -f "$file.new"
    [ -f "$file" ] && [ ! -L "$file" ] && [ "$(head -n1 "$file" 2>/dev/null)" = "$GRUB_DROPIN_MARKER" ] || return 1
    sudo rm -f "$file" || return 1
    log "Removed RigForge's GRUB drop-in $file."
}

grub_dropin_ensure() {
    local tokens dir cfg file body entry
    GRUB_DROPIN_WROTE=false
    tokens=$(_grub_managed_tokens "$1")
    [ -n "$tokens" ] || return 0
    dir=$(_grub_dropin_dir)
    cfg="${GRUB_CFG:-}"
    if [ -z "$cfg" ]; then
        if [ "$GRUB_DEFAULT" = /etc/default/grub ]; then cfg=/boot/grub/grub.cfg; else cfg="${GRUB_DEFAULT%/*}/grub.cfg"; fi
    fi
    if ! sudo test -r "$cfg"; then
        warn "Cannot read $cfg to verify the HugePages reservation; check the default entry holds: $tokens"
        return 2
    fi
    if ! _grub_selected_is_first "$dir"; then
        warn "GRUB_DEFAULT (in $GRUB_DEFAULT or a $dir drop-in) does not select the first menu entry; cannot verify the HugePages reservation. Check the booted entry holds: $tokens"
        return 2
    fi
    entry=$(sudo cat "$cfg" | _grub_cfg_default_tokens)
    if [ -z "$entry" ]; then
        warn "No kernel entry found in $cfg; cannot verify the HugePages reservation. Check it holds: $tokens"
        return 2
    fi
    [ "$entry" != "L:$tokens" ] || return 0
    file="$dir/$GRUB_DROPIN_NAME"
    if [ -L "$file" ] || { [ -e "$file" ] && [ "$(head -n1 "$file" 2>/dev/null)" != "$GRUB_DROPIN_MARKER" ]; }; then
        warn "$file exists and is not RigForge's; left untouched. The HugePages reservation is not in effect in the default GRUB entry: $tokens"
        return 1
    fi
    body=$(_grub_dropin_body "$tokens")
    if ! { sudo mkdir -p "$dir" && sudo rm -f "$file.new" && printf '%s\n' "$body" | sudo tee "$file.new" >/dev/null && sudo mv -f "$file.new" "$file"; }; then
        warn "Could not write $file: the HugePages reservation is not in effect in the generated GRUB config."
        return 1
    fi
    GRUB_DROPIN_WROTE=true
    command -v update-grub >/dev/null && sudo update-grub || {
        warn "'update-grub' failed after writing $file; the HugePages reservation is not in effect yet."
        return 1
    }
    if [ "$(sudo cat "$cfg" | _grub_cfg_default_tokens)" = "L:$tokens" ]; then
        log "A GRUB drop-in overrode GRUB_CMDLINE_LINUX_DEFAULT; $file re-applies the HugePages parameters."
        return 0
    fi
    warn "The default GRUB entry in $cfg still lacks '$tokens' after $file: the HugePages reservation is not in effect. Set the kernel parameters by hand."
    return 1
}
