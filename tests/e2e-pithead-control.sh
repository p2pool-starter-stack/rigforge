# shellcheck shell=bash
source "$(dirname "${BASH_SOURCE[0]}")/e2e-wait.sh"
source "$(dirname "${BASH_SOURCE[0]}")/e2e-refresh-window.sh"
source "$(dirname "${BASH_SOURCE[0]}")/e2e-pithead-tokens.sh"

_control_curl() {
    local token="$1"
    shift
    printf 'header = %s\n' "$(printf 'Authorization: Bearer %s' "$token" | jq -Rs .)" | curl -q --noproxy '*' --config - "$@"
}

_control_startup_diagnostics() {
    local unit active log_file marker
    for unit in rigforge-api rigforge-control; do
        active=$(systemctl show "$unit.service" -p ActiveState --value 2>/dev/null) || active=unknown
        case "$active" in active | inactive | activating | deactivating | failed | reloading) ;; *) active=unknown ;; esac
        printf 'receiver-startup: unit=%s active=%s\n' "$unit" "$active" >&2
    done
    log_file=$(mktemp) || return 0
    if journalctl -u rigforge-control.service -n 80 --no-pager >"$log_file" 2>/dev/null; then
        for marker in 'Permission denied' 'Failed to load credential' 'Address already in use' 'ModuleNotFoundError' 'No such file or directory' 'SyntaxError' 'Failed at step CREDENTIALS' 'Traceback'; do
            if grep -Fq "$marker" "$log_file"; then printf 'receiver-startup: %s\n' "$marker" >&2; fi
        done
    fi
    rm -f "$log_file"
}

phase_control() {
    phase "control — writable control path DONATION apply round trip (#344/#509)"
    local tok cur new port api_port resp code cid st waited=0 body max_temp target_temp
    tok=$(head -c 32 /dev/urandom | xxd -p -c 256)
    cur=$(jq -r '.DONATION // 0' "$CFG")
    new=$(((cur + 1) % 101))
    max_temp=$(jq -r 'if .max_temp_c == null or .max_temp_c == "" then 100 else .max_temp_c end' "$CFG")
    [ "$max_temp" -le 100 ] || max_temp=100
    [ "$max_temp" -gt 40 ] || bad "cannot lower the existing thermal cutoff safely"
    target_temp=$((max_temp - 1))
    printf '%s' "$tok" | set_cfg '.api="enabled" | .control="enabled" | .ACCESS_TOKEN=$token | .api_allow_from="127.0.0.1/32" | .watchdog="enabled" | .max_temp_c=$max_temp' soft \
        --rawfile token /dev/stdin --argjson max_temp "$max_temp" || bad "could not enable the control path"
    port=$(jq -r '.control_port // 8082' "$CFG")
    api_port=$(jq -r '.api_port // 8081' "$CFG")
    _access_tokens_ready control "$port" setup || {
        _control_startup_diagnostics
        return 1
    }
    resp="$(mktemp)"
    code=$(_control_curl "$tok" -s -o "$resp" -w '%{http_code}' --max-time 10 \
        -H "Content-Type: application/json" -d "{\"DONATION\": $new}" "http://127.0.0.1:$port/apply" 2>/dev/null || true)
    cid=$(jq -r '.change_id // empty' "$resp" 2>/dev/null || true)
    rm -f "$resp"
    if [ "$code" = 202 ] && [ -n "$cid" ]; then
        ok "POST /apply accepted (change_id=$cid)"
    else
        _control_startup_diagnostics
        bad "POST /apply returned HTTP '$code' (expected 202)"
    fi
    wait_change_terminal "$tok" "$port" "$cid" 300
    [ "$st" = applied ] &&
        ok "DONATION $cur -> $new reached 'applied' within ${waited}s (#344/#509)" ||
        bad "DONATION change $cid did not reach 'applied' within 300s (last status: ${st:-unreachable})"
    [ "$(jq -r '.DONATION' "$CFG")" = "$new" ] &&
        ok "config.json carries DONATION=$new (control-apply persisted it)" ||
        bad "config.json DONATION is '$(jq -r '.DONATION' "$CFG")', expected $new"
    control_restart_leg "$tok" "$port"
    tor_donation_refusal "$tok" "$port"
    control_update_check_leg "$tok" "$port"
    appliance_pool_refusal "$tok" "$port"
    refresh_profile_start || bad "could not instrument timer-driven refreshes"
    sleep 20
    local before feed_temp feed_stamp started observed=0
    before=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    resp="$(mktemp)" || bad "could not allocate the thermal response file"
    code=$(_control_curl "$tok" -s -o "$resp" -w '%{http_code}' --max-time 10 \
        -H "Content-Type: application/json" -d "{\"max_temp_c\":$target_temp}" "http://127.0.0.1:$port/apply" 2>/dev/null || true)
    cid=$(jq -r '.change_id // empty' "$resp" 2>/dev/null || true)
    rm -f "$resp"
    [ "$code" = 202 ] && [ -n "$cid" ] || bad "max_temp_c apply was not accepted (HTTP $code)"
    started=$SECONDS
    while [ "$((SECONDS - started))" -lt 300 ]; do
        refresh_profile_state || bad "miner or refresh-state observation failed"
        body=$(_control_curl "$tok" -fsS --max-time 5 "http://127.0.0.1:$port/status?change_id=$cid" 2>/dev/null) || body=''
        st=$(printf '%s' "$body" | jq -r '.status // empty' 2>/dev/null || true)
        body=$(_control_curl "$tok" -fsS --max-time 5 "http://127.0.0.1:$api_port/1/summary" 2>/dev/null) || body=''
        feed_temp=$(printf '%s' "$body" | jq -r '.rigforge.watchdog.max_temp_c // empty' 2>/dev/null || true)
        feed_stamp=$(printf '%s' "$body" | jq -r '.generated_at // empty' 2>/dev/null || true)
        printf 'refresh-window: elapsed_s=%s status=%s max_temp_c=%s generated_at=%s\n' "$((SECONDS - started))" "${st:-unknown}" "${feed_temp:-missing}" "${feed_stamp:-missing}"
        if [ "$((SECONDS - started))" -lt 90 ] && [ "$st" = applied ] && [ "$feed_temp" = "$target_temp" ] && [[ "$feed_stamp" > "$before" ]] && [ "$observed" = 0 ]; then
            observed=$((SECONDS - started + 1))
        fi
        sleep 5
    done
    refresh_profile_finish || bad "timer profiling or restoration failed"
    waited=$((observed - 1))
    [ "$observed" -gt 0 ] &&
        ok "applied max_temp_c reaches a new direct sister-API summary within ${waited}s (#540)" ||
        bad "max_temp_c feed stale after 90s (status=${st:-unknown}, temp=${feed_temp:-missing}, generated_at=${feed_stamp:-missing})"
    control_release_leg "$tok" "$port" "$api_port"
}

tor_donation_refusal() (
    local tok="$1" port="$2" tresp code cid st waited=0 before
    tresp=$(mktemp) || bad "could not allocate the donation-tor response file"
    trap 'rm -f "$tresp"' EXIT
    set_cfg '.DONATION = 0 | .tor_socks5 = "127.0.0.1:9050"' soft ||
        bad "could not put the rig into the tor-on DONATION-0 posture"
    before=$(sha256sum "$CFG")
    code=$(_control_curl "$tok" -s -o "$tresp" -w '%{http_code}' --max-time 10 \
        -H 'Content-Type: application/json' -d '{"DONATION":2}' "http://127.0.0.1:$port/apply" 2>/dev/null || true)
    [ "$code" = 400 ] &&
        jq -e '.error | contains("DONATION above 0 is refused while Tor is in effect")' "$tresp" >/dev/null &&
        [ "$before" = "$(sha256sum "$CFG")" ] ||
        bad "remote DONATION 2 was not refused while tor_socks5 is set (HTTP $code)"
    ok "remote DONATION above 0 refused at the receiver while tor_socks5 is set, config untouched (#696)"
    code=$(_control_curl "$tok" -s -o "$tresp" -w '%{http_code}' --max-time 10 \
        -H 'Content-Type: application/json' -d '{"DONATION":0}' "http://127.0.0.1:$port/apply" 2>/dev/null || true)
    cid=$(jq -r '.change_id // empty' "$tresp" 2>/dev/null || true)
    if [ "$code" = 202 ] && [[ "$cid" =~ ^[0-9a-f]{16}$ ]]; then
        ok "remote DONATION 0 accepted while tor_socks5 is set (#696)"
    else
        bad "remote DONATION 0 was not accepted while tor_socks5 is set (HTTP $code)"
    fi
    wait_change_terminal "$tok" "$port" "$cid" 300
    [ "$st" = applied ] && [ "$(jq -r '.DONATION' "$CFG")" = 0 ] ||
        bad "remote DONATION 0 did not reach 'applied' while tor_socks5 is set (last status: ${st:-unreachable})"
    ok "remote DONATION 0 applied through the control path while tor_socks5 is set (#696)"
)

control_update_check_leg() (
    local tok="$1" port="$2" base resp code cid st waited=0
    base="http://127.0.0.1:$port"
    resp=$(mktemp) || bad "could not allocate the update-check response file"
    trap 'rm -f "$resp"' EXIT
    code=$(_control_curl "$tok" -s -o "$resp" -w '%{http_code}' --max-time 10 \
        -H 'Content-Type: application/json' -d null "$base/update-check" 2>/dev/null || true)
    [ "$code" = 400 ] ||
        bad "POST /update-check with a null body returned HTTP '$code' (expected 400) (#700)"
    ok "POST /update-check refuses a null body with HTTP 400 (#700)"
    code=$(_control_curl "$tok" -s -o "$resp" -w '%{http_code}' --max-time 10 -X POST "$base/update-check" 2>/dev/null || true)
    cid=$(jq -r '.change_id // empty' "$resp" 2>/dev/null || true)
    [ "$code" = 202 ] && [[ "$cid" =~ ^[0-9a-f]{16}$ ]] ||
        bad "POST /update-check returned HTTP '$code' (expected 202) (#700)"
    code=$(_control_curl "$tok" -s -o "$resp" -w '%{http_code}' --max-time 10 \
        -H 'Content-Type: application/json' -d '{"coordinator_version":"0.0.1"}' "$base/update" 2>/dev/null || true)
    [ "$code" = 409 ] && jq -e '.error == "an update check is already in flight"' "$resp" >/dev/null 2>&1 ||
        bad "POST /update while a check was in flight returned HTTP '$code' (expected 409) (#700)"
    ok "POST /update-check accepted (change_id=$cid) and POST /update refused with HTTP 409 while it was in flight (#700)"
    wait_change_terminal "$tok" "$port" "$cid" 300
    _control_curl "$tok" -s -o "$resp" --max-time 10 "$base/update/status" 2>/dev/null || : >"$resp"
    jq -e --arg c "$cid" --arg st "$st" '.change_id == $c and .status == $st and (
        .reason == "the RigForge release listing could not be read through tor_socks5 (no direct fallback); nothing was changed" or
        (.update_check.kind == "standalone" and .update_check.os == null and (.update_check.rigforge.available | type) == "string"))' "$resp" >/dev/null 2>&1 ||
        bad "update check $cid ended '${st:-unreachable}' without a standalone answer or the tor_socks5 refusal on GET /update/status (#700)"
    ok "update check $cid ended '$st' within ${waited}s through the path unit and root oneshot, and GET /update/status serves it (#700)"
    wait_for 60 1 test ! -e /var/lib/rigforge-control/active-update-check ||
        bad "the in-flight marker of update check $cid outlived its run (#700)"
    code=$(_control_curl "$tok" -s -o "$resp" -w '%{http_code}' --max-time 10 \
        -H 'Content-Type: application/json' -d '{"coordinator_version":"0.0.1"}' "$base/update" 2>/dev/null || true)
    cid=$(jq -r '.change_id // empty' "$resp" 2>/dev/null || true)
    [ "$code" = 202 ] && [[ "$cid" =~ ^[0-9a-f]{16}$ ]] ||
        bad "POST /update after the check returned HTTP '$code' (expected 202) (#700)"
    wait_change_terminal "$tok" "$port" "$cid" 300
    [ "$st" = rejected ] ||
        bad "update $cid ended '${st:-unreachable}' on an install that is not an appliance image (expected rejected) (#700)"
    ok "POST /update is accepted again after the check, and the root applier rejects it on an install that is not an appliance image (#700)"
)

appliance_pool_refusal() (
    local tok="$1" port="$2" dropin response request code cid body st waited=0 before
    dropin="${E2E_APPLIANCE_POLICY_DROPIN:-/run/systemd/system/rigforge-control-apply.service.d/583-pool-policy.conf}"
    [ ! -e "$dropin" ] || bad "appliance policy test override already exists"
    mkdir -p "$(dirname "$dropin")" || bad "cannot create appliance policy override directory"
    request=$(mktemp) || bad "cannot allocate appliance policy request"
    response=$(mktemp) || bad "cannot allocate appliance policy response"
    trap 'rm -f "$dropin" "$request" "$response"; systemctl daemon-reload' EXIT
    printf '[Service]\nEnvironment=RIGFORGE_APPLIANCE=1\n' >"$dropin" || bad "cannot write appliance policy override"
    systemctl daemon-reload || bad "cannot load appliance policy override"
    before=$(sha256sum "$CFG")
    jq -c '{pools:.pools,watchdog_interval_min:6}' "$CFG" >"$request" || bad "cannot prepare appliance policy request"
    code=$(_control_curl "$tok" -s -o "$response" -w '%{http_code}' --max-time 10 \
        -H 'Content-Type: application/json' --data-binary "@$request" "http://127.0.0.1:$port/apply" 2>/dev/null || true)
    cid=$(jq -r '.change_id // empty' "$response" 2>/dev/null || true)
    rm -f "$response"
    [ "$code" = 202 ] && [[ "$cid" =~ ^[0-9a-f]{16}$ ]] || bad "appliance pool request was not staged"
    while [ "$waited" -lt 30 ]; do
        body=$(_control_curl "$tok" -fsS --max-time 3 "http://127.0.0.1:$port/status?change_id=$cid" 2>/dev/null) || body=''
        st=$(printf '%s' "$body" | jq -r '.status // empty' 2>/dev/null || true)
        case "$st" in applied | rejected | rolled_back | failed) break ;; esac
        sleep 1
        waited=$((waited + 1))
    done
    [ "$st" = rejected ] && printf '%s' "$body" | jq -e '.reason | contains("appliance-pools-read-only") and contains("rig.json")' >/dev/null &&
        [ "$before" = "$(sha256sum "$CFG")" ] &&
        ok "appliance pool edit rejected with ownership reason and config unchanged (#583)" ||
        bad "appliance pool edit did not reject atomically with ownership reason"
)

control_restart_leg() (
    local tok="$1" port="$2" resp code cid st waited=0 before after
    resp=$(mktemp) || bad "could not allocate the restart response file"
    trap 'rm -f "$resp"' EXIT
    before=$(systemctl show xmrig.service -p ActiveEnterTimestampMonotonic --value 2>/dev/null) || before=""
    [[ "$before" =~ ^[0-9]+$ ]] || bad "could not read the miner's start time before POST /restart (got '$before') (#874)"
    code=$(_control_curl "$tok" -s -o "$resp" -w '%{http_code}' --max-time 10 -X POST "http://127.0.0.1:$port/restart" 2>/dev/null || true)
    cid=$(jq -r '.change_id // empty' "$resp" 2>/dev/null || true)
    if [ "$code" = 202 ] && [[ "$cid" =~ ^[0-9a-f]{16}$ ]]; then
        ok "POST /restart accepted (change_id=$cid) (#874)"
    else
        bad "POST /restart returned HTTP '$code' (expected 202) (#874)"
    fi
    code=$(_control_curl "$tok" -s -o "$resp" -w '%{http_code}' --max-time 10 -X POST "http://127.0.0.1:$port/restart" 2>/dev/null || true)
    case "$code" in
    409 | 429) ok "an immediate second POST /restart is refused with HTTP $code, not queued (#874)" ;;
    *) bad "an immediate second POST /restart returned HTTP '$code' (expected 409 or 429) (#874)" ;;
    esac
    while [ "$waited" -lt 300 ]; do
        st=$(_control_curl "$tok" -fsS --max-time 5 "http://127.0.0.1:$port/status?change_id=$cid" 2>/dev/null |
            jq -r '.status // empty' 2>/dev/null) || st=''
        case "$st" in applied | rejected | failed) break ;; esac
        sleep 5
        waited=$((waited + 5))
    done
    [ "$st" = applied ] &&
        ok "restart $cid reached 'applied' within ${waited}s through the path unit and root oneshot (#874)" ||
        bad "restart $cid did not reach 'applied' within 300s (last status: ${st:-unreachable}) (#874)"
    after=$(systemctl show xmrig.service -p ActiveEnterTimestampMonotonic --value 2>/dev/null) || after=""
    [[ "$before" =~ ^[0-9]+$ ]] && [[ "$after" =~ ^[0-9]+$ ]] && [ "$after" -gt "$before" ] && systemctl is-active --quiet xmrig.service &&
        ok "the miner service was really restarted and is active (#874)" ||
        bad "the miner service start time is not strictly newer after the restart (before=$before after=$after) (#874)"
)

control_release_leg() (
    local tok="$1" port="$2" api_port="$3" resp code new_tok tokfile read_tok cid rstat="" waited=0
    tokfile="$(dirname "$CFG")/released-token"
    resp=$(mktemp) || bad "could not allocate the release response file"
    trap 'rm -f "$resp" "$tokfile"' EXIT
    read_tok=$(printf '%s' "$tok" | python3 -c 'import hmac,sys; print(hmac.new(sys.stdin.buffer.read(), b"rigforge:api-read:v1", "sha256").hexdigest())')
    code=$(_control_curl "$read_tok" -s -o /dev/null -w '%{http_code}' --max-time 10 -X POST "http://127.0.0.1:$port/release" 2>/dev/null || true)
    [ "$code" = 401 ] && ok "POST /release refuses the derived read bearer with 401 (#681)" ||
        bad "POST /release with the derived read bearer returned HTTP '$code' (expected 401) (#681)"
    code=$(_control_curl "$tok" -s -o "$resp" -w '%{http_code}' --max-time 10 -X POST "http://127.0.0.1:$port/release" 2>/dev/null || true)
    cid=$(jq -r '.change_id // empty' "$resp" 2>/dev/null || true)
    [ "$code" = 202 ] && [[ "$cid" =~ ^[0-9a-f]{16}$ ]] &&
        ok "POST /release with the control token accepted (#681)" ||
        bad "POST /release returned HTTP '$code' (expected 202) (#681)"
    while [ "$waited" -lt 300 ]; do
        rstat=$(jq -r --arg c "$cid" 'select(.verb == "release" and .change_id == $c) | .status' /var/lib/rigforge-control/status.json 2>/dev/null || true)
        case "$rstat" in applied | failed | rejected) ! systemctl is-active --quiet rigforge-control-apply.service && break ;; esac
        sleep 5
        waited=$((waited + 5))
    done
    new_tok=$(jq -r '.ACCESS_TOKEN // empty' "$CFG" 2>/dev/null || true)
    [ "$rstat" = applied ] && [[ "$new_tok" =~ ^[0-9a-f]{64}$ ]] && [ "$(cat "$tokfile" 2>/dev/null)" = "$new_tok" ] &&
        [ "$(stat -c %a "$tokfile" 2>/dev/null)" = 600 ] &&
        [ "$(jq -r '[.control, .control_upgrade // "disabled", .api_allow_from] | join("|")' "$CFG")" = "disabled|disabled|" ] &&
        ok "the release re-keyed config.json within ${waited}s, wrote the token 0600 to released-token and cleared the pin (#681)" ||
        bad "the release did not re-key the rig within 300s (last status: ${rstat:-none}) (#681)"
    for _ in 1 2 3 4 5 6; do
        code=$(_control_curl "$new_tok" -s -o /dev/null -w '%{http_code}' --max-time 5 "http://127.0.0.1:$api_port/1/summary" 2>/dev/null || true)
        [ "$code" = 200 ] && break
        sleep 5
    done
    [ "$code" = 200 ] &&
        [ "$(_control_curl "$tok" -s -o /dev/null -w '%{http_code}' --max-time 5 "http://127.0.0.1:$api_port/1/summary" 2>/dev/null || true)" = 401 ] &&
        [ "$(_control_curl "$read_tok" -s -o /dev/null -w '%{http_code}' --max-time 5 "http://127.0.0.1:$api_port/1/summary" 2>/dev/null || true)" = 401 ] &&
        ok "after the release the old token and its derived read bearer get 401 on the sister API and the new token reads it (#681)" ||
        bad "the sister API did not switch to the released token (new token HTTP '$code') (#681)"
    systemctl is-active --quiet xmrig.service && _control_curl "$new_tok" -fsS --max-time 5 "http://127.0.0.1:8080/1/summary" 2>/dev/null | jq -e '.hashrate' >/dev/null 2>&1 &&
        case "$(_control_curl "$tok" -s -o /dev/null -w '%{http_code}' --max-time 5 "http://127.0.0.1:8080/1/summary" 2>/dev/null || true)" in 401 | 403) true ;; *) false ;; esac &&
        ok "the miner is active after the release, its own API serves the new token and refuses the old one with 401 or 403 (#681)" ||
        bad "the miner is not active, or :8080 does not serve the new token and refuse the old one with 401 or 403, after the release (#681)"
)
