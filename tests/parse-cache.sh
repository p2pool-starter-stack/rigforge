#!/usr/bin/env bash
# shellcheck disable=SC1090,SC2034

_PC_DIR=""
if [ -n "${SANDBOX:-}" ] && [ -d "${SANDBOX:-}" ]; then
    _PC_DIR="$SANDBOX/parse-cache"
    mkdir -p "$_PC_DIR" 2>/dev/null || _PC_DIR=""
fi

_PC_OUT=''

_pc_enabled() {
    [ -n "$_PC_DIR" ] && [ "${RIGFORGE_PARSE_CACHE:-1}" = 1 ]
}

_pc_bump() {
    [ -n "$_PC_DIR" ] && printf 'e' >>"$_PC_DIR/$1"
    return 0
}

pc_summary() {
    local _pc_f _pc_n
    [ -n "$_PC_DIR" ] || return 0
    printf 'parse-cache:'
    for _pc_f in calls hits parses; do
        _pc_n=0
        if [ -f "$_PC_DIR/$_pc_f" ]; then
            _pc_n=$(wc -c <"$_PC_DIR/$_pc_f")
        fi
        printf ' %s=%s' "$_pc_f" "$((_pc_n + 0))"
    done
    printf '\n'
}

_pc_hash() { sha256sum 2>/dev/null || shasum -a 256 2>/dev/null || cksum; }

_pc_slurp() {
    local _pc_slurp_v
    if [ -n "$2" ] && [ -f "$2" ]; then
        IFS= read -r -d '' _pc_slurp_v <"$2" || :
    else
        _pc_slurp_v=''
    fi
    printf -v "$1" '%s' "$_pc_slurp_v"
}

_pc_hash_field() {
    printf '%s\0%s\0' "$1" "${#_pc_g}"
    printf '%s\0' "$_pc_g"
}

_pc_stream_inputs() {
    local _pc_f _pc_g
    _pc_slurp _pc_g "$SCRIPT"
    _pc_hash_field "$SCRIPT"
    for _pc_f in "${1}"/* "${STUBS}"/* "${MEMINFO:-}" "${CPUINFO:-}" "${RIGFORGE_APPLIANCE_MARKER:-}"; do
        [ -f "$_pc_f" ] || continue
        _pc_slurp _pc_g "$_pc_f"
        _pc_hash_field "$_pc_f"
    done
    local _pc_l
    while IFS= read -r _pc_l; do
        case "$_pc_l" in
        _=*) continue ;;
        esac
        printf '%s\n' "$_pc_l"
    done <<<"$(env)"
    printf '\0'
}

_pc_key() {
    local _pc_e _pc_cfgt
    { [ -f "${SCRIPT:-}" ] && [ -f "$4" ] && [ -d "${STUBS:-}" ]; } || return 1
    _pc_slurp _pc_cfgt "$4"
    _pc_e=$(
        {
            printf '%s\0%s\0%s\0%s\0%s\0' "$2" "$3" "$SCRIPT" "$5" "$STUBS"
            _pc_stream_inputs "${SCRIPT%/*}/util"
            printf '%s\0' "$_pc_cfgt"
        } | _pc_hash
    ) || return 1
    _pc_e="${_pc_e%% *}"
    [ -n "$_pc_e" ] || return 1
    printf -v "$1" '%s' "$_pc_e"
}

_pc_run_cached() {
    _pc_bump calls
    _PC_OUT=''
    local _pc_k='' _pc_e='' _pc_rc=0
    if _pc_enabled && _pc_key _pc_k "$1" "$2" "$3" "$4"; then
        _pc_e="$_PC_DIR/$_pc_k"
        if [ -f "$_pc_e" ]; then
            _pc_bump hits
            _pc_slurp _PC_OUT "$_pc_e"
            return 0
        fi
    fi
    _pc_bump parses
    _PC_OUT="$("$5" "$3" "$4" "$2")" || _pc_rc=$?
    if [ "$_pc_rc" = 0 ] && [ -n "$_pc_e" ]; then
        printf '%s' "$_PC_OUT" >"$_pc_e"
    fi
    return "$_pc_rc"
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

_pc_ats_run() {
    (source "$SCRIPT" && CONFIG_JSON="$1" SCRIPT_DIR="$2" && set +e && parse_config 2>&1)
}

_pc_pf_run() {
    (source "$SCRIPT" && CONFIG_JSON="$1" SCRIPT_DIR="$2" && set +e && PATH="$STUBS:$PATH" parse_config 2>&1)
}

parse_and_print() {
    _pc_run_cached print "$3" "$1" "$2" _pc_print_run
    printf '%s' "$_PC_OUT"
}

parse_rc() {
    local _pc_rc=0
    _pc_run_cached rc '' "$1" "$2" _pc_rc_run || _pc_rc=$?
    return "$_pc_rc"
}

ats_fails() {
    local _pc_rc=0
    _pc_run_cached ats '' "$1" "$ROOT" _pc_ats_run || _pc_rc=$?
    printf '%s' "$_PC_OUT"
    return "$_pc_rc"
}

parse_fails() {
    local _pc_rc=0
    _pc_run_cached pf '' "$1" "$ROOT" _pc_pf_run || _pc_rc=$?
    printf '%s' "$_PC_OUT"
    return "$_pc_rc"
}
