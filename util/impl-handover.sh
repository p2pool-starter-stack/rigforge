#!/usr/bin/env bash
# shellcheck shell=bash

_IMPL_NATIVE_VERBS="version --version -v help -h --help completion backup restore support-bundle"

_impl_select() {
    local root="${BASH_SOURCE[0]%/util/impl-handover.sh}" impl="${RIGFORGE_IMPL:-}" marker line=
    local shown=
    _IMPL_ROOT="$root"
    _IMPL_FROM="the environment"
    _IMPL_CHOICE=bash
    _IMPL_BIN=""
    marker="$root/.rigforge-impl"
    if [ -z "$impl" ] && { [ -e "$marker" ] || [ -L "$marker" ]; }; then
        _IMPL_FROM="the marker file $marker"
        if [ -L "$marker" ] || [ ! -f "$marker" ]; then
            error "RIGFORGE_IMPL is selected by $_IMPL_FROM, which is empty or unreadable. Fix or delete the marker, or run with RIGFORGE_IMPL=bash."
        fi
        IFS= read -r -n 4096 line 2>/dev/null <"$marker" || true
        impl="${line%"${line##*[![:space:]]}"}"
        [ -n "$impl" ] || error "RIGFORGE_IMPL is selected by $_IMPL_FROM, which is empty or unreadable. Fix or delete the marker, or run with RIGFORGE_IMPL=bash."
    fi
    shown="${impl//\\/?}"
    shown="${shown//[[:cntrl:]]/?}"
    case "$impl" in
    "" | bash) return 0 ;;
    rust) ;;
    *) error "Unknown RIGFORGE_IMPL value '$shown' (set by $_IMPL_FROM). Use 'bash' or 'rust'; to leave this selection run with RIGFORGE_IMPL=bash." ;;
    esac
    _IMPL_BIN="${RIGFORGE_BIN:-$root/bin/rigforge-rs}"
    [ "${_IMPL_BIN#*/}" != "$_IMPL_BIN" ] || _IMPL_BIN="./$_IMPL_BIN"
    if [ ! -f "$_IMPL_BIN" ] || [ ! -x "$_IMPL_BIN" ]; then
        error "RIGFORGE_IMPL=rust is selected by $_IMPL_FROM, but the binary $_IMPL_BIN is missing or not executable. Install it, or run with RIGFORGE_IMPL=bash."
    fi
    _IMPL_CHOICE=rust
}

_impl_handover() {
    local verb="${1:-setup}" v native=0
    for v in $_IMPL_NATIVE_VERBS; do
        if [ "$v" = "$verb" ]; then native=1; fi
    done
    if [ "$native" = 0 ]; then return 0; fi
    _impl_select
    [ "$_IMPL_CHOICE" = rust ] || return 0
    export RIGFORGE_HOME="${SCRIPT_DIR:-$_IMPL_ROOT}"
    export RIGFORGE_SCRIPT="${BASH_SOURCE[1]:-$_IMPL_ROOT/rigforge.sh}"
    export XMRIG_VERSION XMRIG_COMMIT RIGFORGE_APPLIANCE MIN_CLOCK_PCT
    trap - ERR
    shopt -s execfail
    set +e
    exec -a "$0" "$_IMPL_BIN" "$@"
    error "RIGFORGE_IMPL=rust is selected by $_IMPL_FROM, but the binary $_IMPL_BIN cannot be executed. Install a binary built for this machine, or run with RIGFORGE_IMPL=bash."
}
