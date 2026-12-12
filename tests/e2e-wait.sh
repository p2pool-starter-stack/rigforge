# shellcheck shell=bash
wait_for() { # <deadline_s> <interval_s> <command...>
    local deadline="$1" interval="$2" started=$SECONDS left
    shift 2
    while :; do
        "$@" >/dev/null 2>&1 && return 0
        left=$((deadline - (SECONDS - started)))
        [ "$left" -gt 0 ] || return 1
        [ "$interval" -le "$left" ] || interval=$left
        sleep "$interval"
    done
}
_port_listening() { ss -Htln 2>/dev/null | grep -q ":$1 "; }
_port_closed() { ! _port_listening "$1"; }
_http_code_is() { # <code> <curl args...>
    local want="$1" got
    shift
    got=$(curl -s -o /dev/null -w '%{http_code}' --max-time 2 "$@" 2>/dev/null || true)
    [ "$got" = "$want" ]
}
