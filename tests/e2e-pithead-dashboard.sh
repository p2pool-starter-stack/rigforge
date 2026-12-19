#!/usr/bin/env bash
# shellcheck shell=bash

dash_curl() {
    local raw rc=0 meta="" body=""
    raw=$(curl -kLfsS --max-time 10 ${E2E_DASH_AUTH:+-u "$E2E_DASH_AUTH"} -w '\n%{http_code} %{content_type} %{size_download}' "$E2E_DASH_URL" 2>/dev/null) || rc=$?
    case "$raw" in
    *$'\n'*)
        meta=${raw##*$'\n'}
        body=${raw%$'\n'*}
        ;;
    esac
    [ -z "${DASH_META_FILE:-}" ] || printf 'curl_rc=%s read=%s\n' "$rc" "$meta" >"$DASH_META_FILE"
    printf '%s' "$body"
}

dash_shape() {
    jq -r '
        def nm: if type == "string" then (.[0:64] | gsub("[^ -~]"; "?") | tojson) else "<" + type + ">" end;
        def st: if . == "online" or . == "offline" then . else "<" + type + ">" end;
        "  diag: shape: top=" + type
        + (if type == "object" then " workers_type=" + (.workers | type) else "" end)
        + (if type == "object" and (.workers | type) == "array" then " workers_count=" + (.workers | length | tostring) else "" end),
        (if type == "object" and (.workers | type) == "array"
            then (.workers[0:20][] | "  diag: worker name=" + (if type == "object" then (.name | nm) else "<" + type + ">" end)
                + " status=" + (if type == "object" then (.status | st) else "<n/a>" end))
            else empty end)' 2>/dev/null || printf '  diag: shape: not JSON\n'
}

dash_diag() {
    local meta="curl_rc=n/a read=n/a"
    [ -z "${DASH_META_FILE:-}" ] || [ ! -s "$DASH_META_FILE" ] || meta=$(tr -cd '[:print:]' <"$DASH_META_FILE" | cut -c1-160)
    printf '  diag: last dashboard read: %s (read = http_code content_type bytes)\n' "$meta"
    if [ -z "${DASH_BODY_FILE:-}" ] || [ ! -s "$DASH_BODY_FILE" ]; then
        printf '  diag: shape: empty body\n'
        return 0
    fi
    cat "$DASH_BODY_FILE"
}

dash_report() {
    dash_diag
    rm -f "$DASH_META_FILE" "$DASH_BODY_FILE"
}

dash_worker_state() {
    local state body
    body=$(dash_curl)
    [ -z "${DASH_BODY_FILE:-}" ] || if [ -n "$body" ]; then printf '%s' "$body" | dash_shape >"$DASH_BODY_FILE"; else : >"$DASH_BODY_FILE"; fi
    state=$(printf '%s' "$body" | jq -r --arg me "$1" '
        if type == "object" and (.workers | type) == "array"
            and all(.workers[]; type == "object" and (.name | type) == "string" and ((.status == "online") or (.status == "offline")))
        then (if any(.workers[]; .name == $me and .status == "online") then "online"
            elif any(.workers[]; .name == $me and .status == "offline") then "offline" else "absent" end)
        else "invalid" end' 2>/dev/null) || true
    printf '%s' "${state:-invalid}"
}

phase_dashboard() {
    phase "dashboard — workers-alive shows this rig; a stopped rig becomes offline"
    if [ -z "${E2E_DASH_URL:-}" ]; then
        skip "E2E_DASH_URL not set — dashboard phases skipped (agree fixtures with pithead#209)"
        return 0
    fi
    [ -n "${PITHEAD_URL:-}" ] || die "dashboard phase needs PITHEAD_URL to point the miner at the stack"
    DASH_META_FILE=$(mktemp) && DASH_BODY_FILE=$(mktemp) || die "dashboard phase: cannot create diagnostics files"
    export DASH_META_FILE DASH_BODY_FILE
    printf '%s' "$PITHEAD_URL" | set_cfg '.pools[0].url = $url' soft --rawfile url /dev/stdin || die "dashboard phase: cannot point the miner at the stack"
    local me state waited=0 on_to="${E2E_DASH_ONLINE_TIMEOUT:-120}" to="${E2E_DROPOFF_TIMEOUT:-600}"
    me=$(hostname)
    while :; do
        state=$(dash_worker_state "$me")
        { [ "$state" = online ] || [ "$waited" -ge "$on_to" ]; } && break
        sleep 15
        waited=$((waited + 15))
    done
    case "$state" in
    online) ok "worker '$me' online in the dashboard payload after ${waited}s" ;;
    invalid)
        dash_report
        bad "dashboard returned no valid workers array"
        return 0
        ;;
    *)
        dash_report
        bad "worker '$me' not online in the dashboard payload within ${on_to}s"
        skip "offline check skipped: the worker was never online, so its later state proves nothing"
        return 0
        ;;
    esac
    "$RIGFORGE" stop >/dev/null 2>&1
    waited=0
    while [ "$waited" -lt "$to" ]; do
        [ "$(dash_worker_state "$me")" = offline ] && break
        sleep 15
        waited=$((waited + 15))
    done
    if [ "$waited" -lt "$to" ]; then
        rm -f "$DASH_META_FILE" "$DASH_BODY_FILE"
        ok "stopped worker became offline within ${waited}s"
    else
        dash_report
        bad "worker did not become offline in a valid workers array during the ${to}s window"
    fi
    "$RIGFORGE" start >/dev/null 2>&1
}
