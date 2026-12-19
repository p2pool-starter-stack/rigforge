#!/usr/bin/env bash
RX_AUTO_RC=""
RX_AUTO_THREADS=""

_rx_validate_cap() {
    [ -n "${THREADS_CAP:-}" ] || return 0
    [[ "$THREADS_CAP" =~ ^[0-9]{1,6}$ ]] && [ "$((10#$THREADS_CAP))" -ge 1 ] && printf '%s' "$((10#$THREADS_CAP))"
    return 0
}

_rx_object() {
    jq -cn --argjson n "$1" '{mode: 0, threads: $n, max_threads_cnt: $n, intensity: 1, affinity: -1}'
}

_rx_min_count() {
    local v best=""
    for v in "$@"; do
        case "$v" in '' | *[!0-9]*) continue ;; esac
        [ "$v" -ge 1 ] || continue
        [ -z "$best" ] || [ "$v" -lt "$best" ] && best="$v"
    done
    printf '%s' "$best"
}

_rx_probe_reap() {
    kill -9 "$1" 2>/dev/null || true
    wait "$1" 2>/dev/null || true
    rm -rf "$2"
}

_rx_expand_cpus() {
    local part lo hi i out=","
    local IFS=,
    for part in $1; do
        lo=${part%-*}
        hi=${part#*-}
        for ((i = 10#$lo; i <= 10#$hi; i++)); do out+="$i,"; done
    done
    printf '%s' "$out"
}

_rx_service_cpus() {
    local prop v cpu cur keep have="" seen=0
    command -v systemctl >/dev/null 2>&1 && command -v taskset >/dev/null 2>&1 || return 0
    for prop in EffectiveCPUs AllowedCPUs CPUAffinity; do
        v=$(systemctl show "${SERVICE_NAME:-xmrig}.service" -p "$prop" --value 2>/dev/null) || continue
        v=${v//[[:space:]]/,}
        while [[ $v == *,,* ]]; do v=${v//,,/,}; done
        v=${v#,}
        v=${v%,}
        [ -n "$v" ] || continue
        if ! [[ $v =~ ^[0-9]+(-[0-9]+)?(,[0-9]+(-[0-9]+)?)*$ ]] || ! taskset -c "$v" true 2>/dev/null; then
            warn "Ignoring $prop='$v' reported for ${SERVICE_NAME:-xmrig}.service: not a usable CPU list, so it is not used to pin the thread probe."
            continue
        fi
        cur=$(_rx_expand_cpus "$v")
        seen=$((seen + 1))
        if [ "$seen" -eq 1 ]; then
            have=$cur
            continue
        fi
        keep=","
        for cpu in ${cur//,/ }; do
            case "$have" in *",$cpu,"*) keep+="$cpu," ;; esac
        done
        have=$keep
    done
    have=${have#,}
    have=${have%,}
    if [ -z "$have" ] && [ "$seen" -gt 1 ]; then
        warn "No CPU is in every list systemd reports for ${SERVICE_NAME:-xmrig}.service; the thread probe stays unpinned."
    fi
    printf '%s' "$have"
}

_rx_probe_auto() {
    local bin sinkdir sink pid deadline arr="" oldtrap cpus commas pin=()
    bin="$WORKER_ROOT/xmrig/build/xmrig"
    case "$PWD" in "$WORKER_ROOT/xmrig/build" | "$WORKER_ROOT/xmrig.new/build") [ -f "$PWD/xmrig" ] && [ -x "$PWD/xmrig" ] && bin="$PWD/xmrig" ;; esac
    { [ "${OS_TYPE:-}" = Linux ] && [ -x "$bin" ] && command -v jq >/dev/null 2>&1; } || return 2
    sinkdir=$(mktemp -d) || return 1
    sink="$sinkdir/probe.json"
    jq '{autosave: true, http: {enabled: false},
         cpu: ({"huge-pages": false} + ((.cpu // {}) | with_entries(select(.key == "max-threads-hint" or .key == "asm")))),
         randomx: {"1gb-pages": false, wrmsr: false, rdmsr: false},
         pools: [{url: "127.0.0.1:1", user: "rigforge-profile"}]}' "$1" >"$sink" 2>/dev/null || {
        rm -rf "$sinkdir"
        return 1
    }
    chmod 600 "$sink"
    cpus=$(_rx_service_cpus)
    [ -z "$cpus" ] || pin=(taskset -c "$cpus")
    "${pin[@]+"${pin[@]}"}" "$bin" --config "$sink" </dev/null >"$sinkdir/out.log" 2>&1 &
    pid=$!
    oldtrap=$(trap -p INT TERM HUP)
    # shellcheck disable=SC2064
    trap "_rx_probe_reap $pid '$sinkdir'; exit 143" INT TERM HUP
    deadline=$((SECONDS + ${RX_PROBE_TIMEOUT:-10}))
    while [ "$SECONDS" -lt "$deadline" ]; do
        if jq -e '.cpu.rx | type == "array" and length >= 1' "$sink" >/dev/null 2>&1; then
            arr=$(jq -c '.cpu.rx' "$sink" 2>/dev/null)
            break
        fi
        kill -0 "$pid" 2>/dev/null || break
        sleep 0.2
    done
    _rx_probe_reap "$pid" "$sinkdir"
    trap - INT TERM HUP
    [ -z "$oldtrap" ] || eval "$oldtrap"
    [ -n "$arr" ] || return 1
    if [ -n "$cpus" ]; then
        commas=${cpus//[^,]/}
        arr=$(jq -c --argjson n "$((${#commas} + 1))" --argjson set "[$cpus]" '
            def aff: if type == "array" then (.[1] // -1) else . end;
            def unpin: if type == "array" then [.[0], -1] else -1 end;
            (map(select(aff as $a | $set | index($a) != null))) as $in
            | ($in + (map(select(aff as $a | $set | index($a) == null) | unpin))) | .[:$n]' <<<"$arr") || return 1
    fi
    printf '%s' "$arr"
}

_rx_ensure_auto() {
    [ -n "${RX_AUTO_THREADS:-}" ] && return 0
    [ -n "${RX_AUTO_RC:-}" ] && return "$RX_AUTO_RC"
    local arr rc=0 seen cache="${TUNE_TMP:+$TUNE_TMP/rxauto}"
    if [ -n "$cache" ] && [ -s "$cache" ]; then
        seen=$(<"$cache")
        if RX_AUTO_THREADS=$(jq -r 'length' <<<"$seen" 2>/dev/null) && [ "${RX_AUTO_THREADS:-0}" -ge 1 ]; then
            RX_AUTO_ARR="$seen" RX_AUTO_RC=0
        else
            RX_AUTO_THREADS="" RX_AUTO_RC=1
        fi
        return "$RX_AUTO_RC"
    fi
    arr=$(_rx_probe_auto "$1") || rc=$?
    if [ "$rc" = 0 ] && RX_AUTO_THREADS=$(jq -r 'length' <<<"$arr" 2>/dev/null) && [ "${RX_AUTO_THREADS:-0}" -ge 1 ]; then
        RX_AUTO_ARR="$arr" RX_AUTO_RC=0
    else
        RX_AUTO_THREADS="" RX_AUTO_RC=$((rc == 2 ? 2 : 1))
    fi
    [ -z "$cache" ] || printf '%s' "${RX_AUTO_ARR:-none}" >"$cache"
    return "$RX_AUTO_RC"
}

_rx_request_count() {
    jq -r 'if (.cpu.rx | type) == "number" and .cpu.rx >= 1 then .cpu.rx
           elif (.cpu.rx | type) == "array" and (.cpu.rx | length) >= 1 then (.cpu.rx | length)
           elif (.cpu.rx | type) == "object" and (.cpu.rx.threads | type) == "number" and .cpu.rx.threads >= 1 then .cpu.rx.threads
           else empty end' "$1" 2>/dev/null
}

_rx_clamp_rx_object() {
    local cfg="$1" req="$2" cap="$3" eff="$4" mx out
    [ -n "$eff" ] || return 0
    if [ -n "$req" ]; then
        [ "$eff" -lt "$req" ] || return 0
        out=$(jq --argjson n "$eff" '.cpu.rx = (.cpu.rx | .threads = $n | .max_threads_cnt = $n)' "$cfg" 2>/dev/null) || return 1
        printf '%s\n' "$out" >"$cfg"
        return
    fi
    mx=$(jq -r '.cpu.rx.max_threads_cnt | if type == "number" then . else "" end' "$cfg" 2>/dev/null)
    { [ -n "$cap" ] || { [ -n "$mx" ] && [ "$mx" != 0 ] && [ "$mx" -gt "$eff" ]; }; } || return 0
    out=$(jq --argjson n "$eff" '.cpu.rx = (.cpu.rx | .max_threads_cnt = (if (.max_threads_cnt | type) == "number" and .max_threads_cnt >= 1 and .max_threads_cnt < $n then .max_threads_cnt else $n end))' "$cfg" 2>/dev/null) || return 1
    printf '%s\n' "$out" >"$cfg"
}

_rx_cut_array() {
    local out
    [ -n "$2" ] || return 0
    out=$(jq --argjson n "$2" 'if (.cpu.rx | type) == "array" and (.cpu.rx | length) > $n then .cpu.rx |= .[:$n] else . end' "$1" 2>/dev/null) || return 1
    printf '%s\n' "$out" >"$1"
}

_rx_finalize_cpu_rx() {
    local cfg="$1" rx req="" auto="" cap="" eff out rc
    rx=$(jq -c '.cpu.rx' "$cfg" 2>/dev/null) || return 1
    if [ -n "${THREADS_CAP:-}" ] && [ -z "$(_rx_validate_cap)" ]; then
        warn "THREADS_CAP='${THREADS_CAP}' is not a valid positive integer — ignoring it (thread cap NOT applied)."
    fi
    cap=$(_rx_validate_cap)
    [ "$rx" = false ] && return 0
    req=$(_rx_request_count "$cfg")
    if [ -n "$cap" ] || [ -n "$req" ]; then
        _rx_ensure_auto "$cfg" && rc=0 || rc=$?
        if [ "$rc" = 0 ]; then
            auto="$RX_AUTO_THREADS"
        elif [ "$rc" = 1 ]; then
            warn "Could not observe XMRig's auto thread profile; the thread count is applied without the auto-selection ceiling."
        fi
    fi
    eff=$(_rx_min_count "$auto" "$cap" "$req")
    if [ "${rx:0:1}" = "{" ] && [ "$rx" != "{}" ]; then
        _rx_clamp_rx_object "$cfg" "$req" "$cap" "$eff"
        return
    fi
    if [ "${rx:0:1}" = "[" ]; then
        _rx_cut_array "$cfg" "$eff"
        return
    fi
    if [ -z "$eff" ]; then
        out=$(jq '.cpu.rx = {}' "$cfg" 2>/dev/null) || return 1
        printf '%s\n' "$out" >"$cfg"
        return
    fi
    if [ -n "$auto" ] && [ "$eff" -ge "$auto" ]; then
        out=$(jq --argjson a "${RX_AUTO_ARR:-[]}" --argjson n "$auto" '.cpu.rx = (if ($a | length) == $n then $a else [range($n) | -1] end)' "$cfg" 2>/dev/null)
    else
        out=$(jq --argjson n "$eff" '.cpu.rx = {mode: 0, threads: $n, max_threads_cnt: $n, intensity: 1, affinity: -1}' "$cfg" 2>/dev/null)
    fi
    [ -n "$out" ] || return 1
    printf '%s\n' "$out" >"$cfg"
}

_rx_clamp_candidate() {
    local out="$1" eff req cap rx
    if [ "$3" = "-1" ]; then
        jq '.cpu.rx = {}' "$out" >"$out.rx$$" && cat "$out.rx$$" >"$out" && rm -f "$out.rx$$" || return 1
        _rx_finalize_cpu_rx "$out"
        return
    fi
    eff=$(_rx_request_count "$out")
    [ -z "$eff" ] && return 0
    req="$eff"
    _rx_ensure_auto "$2" || true
    cap=$(_rx_validate_cap)
    eff=$(_rx_min_count "$eff" "$cap" "${RX_AUTO_THREADS:-}")
    rx=$(jq -c '.cpu.rx' "$out" 2>/dev/null) || return 1
    if [ "${rx:0:1}" = "[" ]; then
        _rx_cut_array "$out" "$eff"
        return
    fi
    if [ "${rx:0:1}" = "{" ] && [ "$rx" != "{}" ]; then
        [ "$eff" -lt "$req" ] || return 0
        jq --argjson n "$eff" '.cpu.rx = (.cpu.rx | .threads = $n | .max_threads_cnt = $n)' "$out" >"$out.rx$$" &&
            cat "$out.rx$$" >"$out" && rm -f "$out.rx$$"
        return
    fi
    jq --argjson n "$eff" '.cpu.rx = {mode: 0, threads: $n, max_threads_cnt: $n, intensity: 1, affinity: -1}' "$out" >"$out.rx$$" &&
        cat "$out.rx$$" >"$out" && rm -f "$out.rx$$"
}
