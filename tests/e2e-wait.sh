# shellcheck shell=bash
wait_for() {
    local deadline="$1" interval="$2" started=$SECONDS left
    shift 2
    while :; do
        if "$@" >/dev/null 2>&1; then
            printf '  wait_for: ready after %ss: %s\n' "$((SECONDS - started))" "$*"
            return 0
        fi
        left=$((deadline - (SECONDS - started)))
        if [ "$left" -le 0 ]; then
            printf '  wait_for: not ready after %ss: %s\n' "$((SECONDS - started))" "$*"
            return 1
        fi
        [ "$interval" -le "$left" ] || interval=$left
        sleep "$interval"
    done
}
_port_listening() { ss -Htln 2>/dev/null | grep -q ":$1 "; }
wait_change_terminal() {
    local started=$SECONDS body_file
    body_file="${TMPDIR:-/tmp}/rigforge-change-status.$$.$RANDOM"
    st=''
    waited=0
    while [ "$waited" -lt "$4" ]; do
        _control_curl "$1" -fsS --max-time 5 "http://127.0.0.1:$2/status?change_id=$3" >"$body_file" 2>/dev/null || : >"$body_file"
        st=$(jq -r '.status // empty' "$body_file" 2>/dev/null || true)
        case "$st" in applied | rejected | rolled_back | failed) break ;; esac
        sleep 5
        waited=$((SECONDS - started))
    done
    rm -f "$body_file"
    waited=$((SECONDS - started))
}
_http_answers() {
    local got
    got=$(curl -s -o /dev/null -w '%{http_code}' --max-time 2 "$@" 2>/dev/null || true)
    [ -n "$got" ] && [ "$got" != 000 ]
}
