#!/usr/bin/env bash
# shellcheck disable=SC1090,SC2034

_PC_DIR=""
if [ -n "${SANDBOX:-}" ] && [ -d "${SANDBOX:-}" ]; then
    _PC_DIR="$SANDBOX/parse-cache"
    mkdir -p "$_PC_DIR" 2>/dev/null || _PC_DIR=""
fi

_pc_hash() { { sha256sum 2>/dev/null || shasum -a 256 2>/dev/null || cksum; } | cut -d' ' -f1; }

_pc_enabled() {
    [ -n "$_PC_DIR" ] && [ "${RIGFORGE_PARSE_CACHE:-1}" = 1 ]
}

_pc_bump() {
    local _pc_f _pc_n=0
    [ -d "$_PC_DIR" ] || return 0
    _pc_f="$_PC_DIR/$1"
    [ -f "$_pc_f" ] && _pc_n="$(cat "$_pc_f")"
    printf '%s' "$((_pc_n + 1))" >"$_pc_f"
    return 0
}

_pc_count() {
    [ -f "$_PC_DIR/$1" ] && cat "$_PC_DIR/$1" || printf '0'
}

_pc_note() {
    [ -d "$_PC_DIR" ] && _pc_bump calls
    if [ "${RIGFORGE_PARSE_CACHE_REPORT:-1}" = 1 ]; then
        printf 'parse-cache: calls=%s hits=%s parses=%s\n' \
            "$(_pc_count calls)" "$(_pc_count hits)" "$(_pc_count parses)" >&2
    fi
    return 0
}

_pc_key() {
    local _pc_cfg="$3" _pc_sdir="$4" _pc_util
    { [ -f "$_pc_cfg" ] && [ -f "${SCRIPT:-}" ]; } || return 1
    _pc_util="$(dirname "$SCRIPT")/util"
    {
        printf 'kind=%s\nvar=%s\ncfg=%s\ndir=%s\n' "$1" "$2" "$_pc_cfg" "$_pc_sdir"
        _pc_hash <"$_pc_cfg"
        {
            cat -- "$SCRIPT"
            [ -d "$_pc_util" ] && cat -- "$_pc_util"/*.sh
            [ -d "${STUBS:-}" ] && cat -- "$STUBS"/*
        } | _pc_hash
        env | grep -v -e '^_=' -e '^PWD=' -e '^OLDPWD=' -e '^SHLVL=' | _pc_hash
    } | _pc_hash
}

_pc_save() {
    _pc_enabled || return 0
    [ -n "${1:-}" ] || return 0
    printf '%s' "${2:-}" >"$1"
}

_pc_print_run() {
    (
        source "$SCRIPT"
        CONFIG_JSON="$1"
        SCRIPT_DIR="$2"
        local var="$3"
        set +eu
        PATH="$STUBS:$PATH" parse_config >/dev/null 2>&1
        printf '%s' "${!var}"
    )
}

_pc_rc_run() {
    (
        source "$SCRIPT"
        CONFIG_JSON="$1"
        SCRIPT_DIR="$2"
        set +e
        PATH="$STUBS:$PATH" parse_config >/dev/null 2>&1
    )
}

_pc_ats_run() { (source "$SCRIPT" && CONFIG_JSON="$1" SCRIPT_DIR="$ROOT" && set +e && parse_config 2>&1); }

_pc_pf_run() { (source "$SCRIPT" && CONFIG_JSON="$1" SCRIPT_DIR="$ROOT" && set +e && PATH="$STUBS:$PATH" parse_config 2>&1); }

parse_and_print() {
    local _pc_e='' _pc_k _pc_out _pc_rc=0
    _pc_note
    if _pc_enabled; then
        _pc_k="$(_pc_key print "$3" "$1" "$2")" && _pc_e="$_PC_DIR/$_pc_k"
        if [ -n "$_pc_e" ] && [ -f "$_pc_e" ]; then
            _pc_bump hits
            cat "$_pc_e"
            return 0
        fi
    fi
    _pc_bump parses
    _pc_out="$(_pc_print_run "$1" "$2" "$3")" || _pc_rc=$?
    if [ "$_pc_rc" = 0 ]; then
        _pc_save "$_pc_e" "$_pc_out"
    fi
    printf '%s' "$_pc_out"
}

parse_rc() {
    local _pc_e='' _pc_k _pc_rc=0
    _pc_note
    if _pc_enabled; then
        _pc_k="$(_pc_key rc '' "$1" "$2")" && _pc_e="$_PC_DIR/$_pc_k"
        if [ -n "$_pc_e" ] && [ -f "$_pc_e" ]; then
            _pc_bump hits
            return 0
        fi
    fi
    _pc_bump parses
    _pc_rc_run "$1" "$2" || _pc_rc=$?
    if [ "$_pc_rc" = 0 ]; then
        _pc_save "$_pc_e" ''
    fi
    return "$_pc_rc"
}

ats_fails() {
    local _pc_e='' _pc_k _pc_out _pc_rc=0
    _pc_note
    if _pc_enabled; then
        _pc_k="$(_pc_key ats '' "$1" "$ROOT")" && _pc_e="$_PC_DIR/$_pc_k"
        if [ -n "$_pc_e" ] && [ -f "$_pc_e" ]; then
            _pc_bump hits
            cat "$_pc_e"
            return 0
        fi
    fi
    _pc_bump parses
    _pc_out="$(_pc_ats_run "$1")" || _pc_rc=$?
    if [ "$_pc_rc" = 0 ]; then
        _pc_save "$_pc_e" "$_pc_out"
    fi
    printf '%s' "$_pc_out"
    return "$_pc_rc"
}

parse_fails() {
    local _pc_e='' _pc_k _pc_out _pc_rc=0
    _pc_note
    if _pc_enabled; then
        _pc_k="$(_pc_key pf '' "$1" "$ROOT")" && _pc_e="$_PC_DIR/$_pc_k"
        if [ -n "$_pc_e" ] && [ -f "$_pc_e" ]; then
            _pc_bump hits
            cat "$_pc_e"
            return 0
        fi
    fi
    _pc_bump parses
    _pc_out="$(_pc_pf_run "$1")" || _pc_rc=$?
    if [ "$_pc_rc" = 0 ]; then
        _pc_save "$_pc_e" "$_pc_out"
    fi
    printf '%s' "$_pc_out"
    return "$_pc_rc"
}
