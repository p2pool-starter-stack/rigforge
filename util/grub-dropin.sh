#!/usr/bin/env bash
# shellcheck disable=SC2034

GRUB_DROPIN_NAME="99-rigforge.cfg"
GRUB_DROPIN_MARKER="# RigForge managed: written by setup, safe to delete"
GRUB_STRIP_SED='s/(^|[[:blank:]])(hugepagesz|hugepages|default_hugepagesz|msr\.allow_writes)=[^[:blank:]]*//g; s/^[[:blank:]]+//'
GRUB_DROPIN_CREATED_DIR="# RigForge created this directory"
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

_grub_dropin_owned() {
    [ -f "$1" ] && [ ! -L "$1" ] && [ "$(head -n1 "$1" 2>/dev/null)" = "$GRUB_DROPIN_MARKER" ]
}

grub_dropin_remove() {
    local dir file made=false
    dir=$(_grub_dropin_dir)
    file="$dir/$GRUB_DROPIN_NAME"
    ! _grub_dropin_owned "$file.new" || sudo rm -f "$file.new"
    _grub_dropin_owned "$file" || return 1
    [ "$(tail -n1 "$file")" != "$GRUB_DROPIN_CREATED_DIR" ] || made=true
    sudo rm -f "$file" || {
        warn "Could not remove $file: the HugePages parameters stay in the GRUB config."
        return 1
    }
    [ "$made" = false ] || sudo rmdir "$dir" 2>/dev/null || true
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
    if [ ! -d "$dir" ] || { _grub_dropin_owned "$file" && [ "$(tail -n1 "$file")" = "$GRUB_DROPIN_CREATED_DIR" ]; }; then
        body="$body"$'\n'"$GRUB_DROPIN_CREATED_DIR"
    fi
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
