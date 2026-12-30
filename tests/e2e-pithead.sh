#!/usr/bin/env bash
# Worker ↔ stack contract gate (#114): a provisioned worker against a live Pithead stack.
#   E2E_DASH_URL                 opt-in: dashboard /api/state URL (self-signed HTTPS accepted)
#   E2E_DASH_AUTH                user:pass for the dashboard's basic auth
#   E2E_SHARE_TIMEOUT            seconds to wait for an accepted share (default 180)
#   E2E_API_IMPACT_TOLERANCE_PCT max hashrate loss under sister-API load (default 3)
#   E2E_API_LATENCY_S            responsiveness budget for /health under full load (default 15)

set -Eeuo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RIGFORGE="$HERE/rigforge.sh"
CFG="$HERE/config.json"
source "$HERE/tests/e2e-wait.sh"
source "$(dirname "${BASH_SOURCE[0]}")/e2e-pithead-control.sh" && source "$(dirname "${BASH_SOURCE[0]}")/e2e-pithead-tokens.sh" && source "$(dirname "${BASH_SOURCE[0]}")/e2e-pithead-allowlist.sh" && source "$(dirname "${BASH_SOURCE[0]}")/e2e-pithead-xmrig.sh" && source "$(dirname "${BASH_SOURCE[0]}")/e2e-pithead-dashboard.sh"
source "$(dirname "${BASH_SOURCE[0]}")/e2e-control-replay.sh" && source "$HERE/tests/e2e-summary-diagnostics.sh" && source "$HERE/tests/e2e-doctor-json.sh" && source "$HERE/tests/e2e-worker-proof.sh" && source "$(dirname "${BASH_SOURCE[0]}")/e2e-hammer.sh" && source "$HERE/tests/e2e-thread-profile.sh"
# bench-ci-fixture: pithead-control control-replay-thermal control-replay-pools
PASS=0 FAIL=0 E2E_EXIT_RC=0
ok() {
    [ "${E2E_PROOF_ACTIVE:-0}" != 1 ] || proof_assert pass
    PASS=$((PASS + 1))
    printf '  \033[1;32m✓\033[0m %s\n' "$1"
}
bad() {
    [ "${E2E_PROOF_ACTIVE:-0}" != 1 ] || proof_assert fail
    FAIL=$((FAIL + 1))
    printf '  \033[1;31m✗\033[0m %s\n' "$1" >&2
    return 1
}
skip() { proof_skip "$1" && printf '  \033[1;33m∙\033[0m SKIP: %s\n' "$1"; }
phase() { proof_phase "${FUNCNAME[1]}" && printf '\n\033[1m== e2e-pithead: %s ==\033[0m\n' "$1"; }
die() {
    printf '\033[31me2e-pithead: %s\033[0m\n' "$1" >&2
    exit 2
}

rig_lock() { # rig_lock <project> <suite> [shared]
    local mode=-x
    [ "${3:-}" = shared ] && mode=-s
    local lf="${RIG_LOCK_FILE:-/var/lock/rig-e2e.lock}"
    # Holder breadcrumb defaults BESIDE the lock, not under root-owned /run (a non-root box can't
    # write /run/rig-e2e.holder — the lock still holds, but the write errors with stderr noise). (#244)
    local hf="${RIG_LOCK_HOLDER:-$lf.holder}"
    # /run/lock is world-writable + sticky; refuse a symlinked lock/holder path so a planted symlink
    # can't redirect our root-side create/chmod/holder-write onto another file (defence for a
    # multi-tenant box; single-tenant rigs aren't exposed, but the guard is free).
    { [ -L "$lf" ] || [ -L "$hf" ]; } && {
        echo "rig_lock: lock/holder path is a symlink — refusing" >&2
        exit 1
    }
    # Open the lock READ-only (9<). A lock file first created by a NON-root flock (a manual reserve
    # after a reboot clears the /run/lock tmpfs) is owned by that user, and fs.protected_regular then
    # blocks even root's O_CREAT-*write* of it (a 9> open) with EACCES. A read-open is never guarded,
    # and flock -x/-s works fine on a read fd, so this sidesteps it without rm-ing a possibly-held
    # lock. Create it first if absent; keep it 0666 so a shared reader can still join. (#242)
    [ -e "$lf" ] || : >"$lf" 2>/dev/null || true
    chmod 666 "$lf" 2>/dev/null || true # best-effort world-writable; a read-open (9<) only needs o+r
    exec 9<"$lf"
    if ! flock -n $mode 9; then
        if [ "${RIG_LOCK_WAIT:-0}" = 1 ]; then
            echo "rig busy ($(cat "$hf" 2>/dev/null || echo unknown)) — waiting..." >&2
            flock $mode 9
        else
            echo "rig busy ($(cat "$hf" 2>/dev/null || echo unknown)). Retry with RIG_LOCK_WAIT=1 to queue." >&2
            exit 75 # EX_TEMPFAIL — callers can tell "busy, retry later" from a real failure
        fi
    fi
    local _line
    _line="$(printf '%s %s pid=%s started=%s' "$1" "$2" "$$" "$(date -u +%Y-%m-%dT%H:%M:%SZ)")"
    { printf '%s\n' "$_line" >"$hf" || printf '%s\n' "$_line" | sudo -n tee "$hf" >/dev/null; } 2>/dev/null || true
    # The trap fires at EXIT when the $hf local is out of scope, so re-derive the path from the
    # durable env/default; best-effort removal, may need sudo for a root-written marker. (#244/#249)
    trap 'rm -f "${RIG_LOCK_HOLDER:-${RIG_LOCK_FILE:-/var/lock/rig-e2e.lock}.holder}" 2>/dev/null || sudo -n rm -f "${RIG_LOCK_HOLDER:-${RIG_LOCK_FILE:-/var/lock/rig-e2e.lock}.holder}" 2>/dev/null || true' EXIT
}

require_preflight() {
    [ "$(uname -s)" = "Linux" ] || die "Linux-only (this host is $(uname -s)) — run on a real rig."
    [ "$(id -u)" -eq 0 ] || die "must run as root (service control / apply): sudo bash tests/e2e-pithead.sh $*"
    [ -x "$RIGFORGE" ] || die "$RIGFORGE not found or not executable."
    [ -n "${PITHEAD_URL:-}" ] || die "PITHEAD_URL is required (the stack's stratum host:port, e.g. stack-host:3333)."
    [ -f "$CFG" ] || die "no $CFG — run setup first (this gate needs a provisioned worker)."
    WLOG="$(find "$HERE" -path '*worker*' -name xmrig.log 2>/dev/null | head -1)"
    GEN_CFG="$(find "$HERE" -path '*worker*/xmrig/build/config.json' 2>/dev/null | head -1)"
    [ -n "$GEN_CFG" ] || die "no generated worker config found — run setup first."
}

# shellcheck disable=SC2034
SAVED_CFG="" SAVED_XMRIG_ACTIVE=0 HAMMER_PIDS=""
_restore_xmrig() {
    local active=0
    if [ "$SAVED_XMRIG_ACTIVE" = 1 ]; then
        systemctl is-active --quiet xmrig 2>/dev/null || "$RIGFORGE" start >/dev/null 2>&1 || true
    else
        systemctl is-active --quiet xmrig 2>/dev/null && "$RIGFORGE" stop >/dev/null 2>&1 || true
    fi
    systemctl is-active --quiet xmrig 2>/dev/null && active=1 || true
    [ "$active" = "$SAVED_XMRIG_ACTIVE" ]
}
_cleanup() {
    local cleanup_ok=1 threads_ok=1
    refresh_profile_finish || cleanup_ok=0
    if [ -n "${THREAD_PROFILE_SAVED:-}" ]; then thread_profile_restore || threads_ok=0; fi
    hammer_stop
    rm -f "${DASH_META_FILE:-}" "${DASH_BODY_FILE:-}"
    if [ -n "$SAVED_CFG" ] && [ -f "$SAVED_CFG" ] && cp "$SAVED_CFG" "$CFG" &&
        [ "$threads_ok" = 1 ] && "$RIGFORGE" apply >/dev/null 2>&1 && cmp -s "$SAVED_CFG" "$CFG"; then
        :
    else
        echo "e2e-pithead: WARNING: config restoration failed; snapshot retained at ${SAVED_CFG:-<missing>}" >&2
        cleanup_ok=0
    fi
    _restore_xmrig || {
        echo "e2e-pithead: WARNING: xmrig runtime restoration failed" >&2
        cleanup_ok=0
    }
    [ "$cleanup_ok" != 1 ] || rm -f "$SAVED_CFG" || cleanup_ok=0
    [ "${REPLAY_LOCK:-0}" = 1 ] || rm -f "${RIG_LOCK_HOLDER:-${RIG_LOCK_FILE:-/var/lock/rig-e2e.lock}.holder}" || true
    [ "${E2E_PROOF_ACTIVE:-0}" != 1 ] || proof_cleanup "$cleanup_ok"
    [ "$cleanup_ok" = 1 ]
}
snapshot_config() {
    SAVED_CFG="$(mktemp)"
    cp "$CFG" "$SAVED_CFG"
    systemctl is-active --quiet xmrig 2>/dev/null && SAVED_XMRIG_ACTIVE=1 || SAVED_XMRIG_ACTIVE=0
    trap 'E2E_EXIT_RC=$?; trap - EXIT; _cleanup || [ "$E2E_EXIT_RC" -ne 0 ] || E2E_EXIT_RC=1; if [ "${E2E_PROOF_ACTIVE:-0}" = 1 ]; then proof_finish "$E2E_EXIT_RC" || [ "$E2E_EXIT_RC" -ne 0 ] || E2E_EXIT_RC=1; fi; exit "$E2E_EXIT_RC"' EXIT
}

set_cfg() { # <jq program> [soft] [jq options...] -- soft: return 1 instead of dying when the edit or the apply fails (#514)
    local tmp err stage=edit
    tmp="$(mktemp)"
    if jq "${@:3}" "$1" "$CFG" >"$tmp" && [ -s "$tmp" ] && mv "$tmp" "$CFG" && stage=apply && err=$("$RIGFORGE" apply 2>&1 >/dev/null); then return 0; fi
    rm -f "$tmp"
    [ -n "${err:-}" ] && echo "set_cfg: $stage failed: $err" >&2
    [ "${2:-}" = soft ] && return 1
    die "set_cfg: $stage failed${err:+: $err}"
}

api8080() { # [curl args...] -> body (empty on failure); token-aware like rigforge's own reader
    local tok auth=()
    tok=$(jq -r '.ACCESS_TOKEN // empty' "$CFG" 2>/dev/null || true)
    [ -n "$tok" ] && auth=(-H "Authorization: Bearer $tok")
    curl -fsS --max-time 5 "${auth[@]}" "$@" 2>/dev/null || true
}

live_hashrate() { # 10s-window hashrate from the worker API, empty if none
    api8080 http://127.0.0.1:8080/2/summary | jq -r '.hashrate.total[0] // empty' 2>/dev/null || true
}

api8081() { # [curl args...] -> body (empty on failure); token-aware like api8080 — the phases must
    # work standalone against an operator config that keeps its own ACCESS_TOKEN
    local tok auth=()
    tok=$(jq -r '.ACCESS_TOKEN // empty' "$CFG" 2>/dev/null || true)
    [ -n "$tok" ] && auth=(-H "Authorization: Bearer $tok")
    curl -fsS --max-time 20 "${auth[@]}" "$@" 2>/dev/null || true
}

wait_for_job() { # <timeout_s> -> 0 when the log shows a stratum job
    local waited=0
    while [ "$waited" -lt "$1" ]; do
        grep -q 'new job from' "$WLOG" 2>/dev/null && return 0
        sleep 3
        waited=$((waited + 3))
    done
    return 1
}

phase_connect() {
    phase "connect — worker mines against the live stack ($PITHEAD_URL)"
    [ "${1:-}" = preserve-pools ] || set_cfg ".pools[0].url = \"$PITHEAD_URL\""
    systemctl is-active --quiet xmrig || "$RIGFORGE" start >/dev/null 2>&1
    [ -n "$WLOG" ] || WLOG="$(find "$HERE" -path '*worker*' -name xmrig.log 2>/dev/null | head -1)"
    if [ -z "$WLOG" ]; then
        _connect_bad "could not find the worker's xmrig.log"
        return 0
    fi
    : >"$WLOG" || true # truncate so every assertion below is about THIS stack, not an old pool
    "$RIGFORGE" restart >/dev/null 2>&1
    if wait_for_job 60; then
        ok "connected — stratum job from $(grep -oE 'new job from [^ ]+' "$WLOG" | tail -1 | awk '{print $NF}')"
    else
        _connect_bad "no stratum job from $PITHEAD_URL within 60s — is the stack up and reachable?"
    fi
    local share_to="${E2E_SHARE_TIMEOUT:-180}" waited=0
    while [ "$waited" -lt "$share_to" ] && ! grep -q 'accepted (' "$WLOG" 2>/dev/null; do
        sleep 5
        waited=$((waited + 5))
    done
    if grep -q 'accepted (' "$WLOG" 2>/dev/null; then
        ok "share accepted by the stack ($(grep -c 'accepted (' "$WLOG") so far)"
    else
        _connect_bad "no accepted share within ${share_to}s"
    fi
    e2e_doctor_json
    if [ -n "$GEN_CFG" ] && jq -e '.colors == false and .["print-time"] == 60 and .["health-print-time"] == 60' "$GEN_CFG" >/dev/null 2>&1; then
        ok "generated config carries colors false and the 60 s report cadence (#530)"
    else
        bad "generated config lacks colors false / print-time 60 / health-print-time 60 (#530)"
    fi
    if [ -s "$WLOG" ] && ! grep -q $'\033' "$WLOG"; then ok "xmrig.log written by the live miner carries no ANSI escapes (#530)"; else bad "xmrig.log is empty or carries ANSI escapes after XMRig ran the rendered config (#530)"; fi
    # Discovery contract: the dashboard identifies workers by the stratum `user` label.
    local user
    user=$(jq -r '.pools[0].user' "$GEN_CFG" 2>/dev/null || true)
    # jq -r prints the literal string "null" for a missing key — that's non-empty, so a bare
    # `-n` check can't catch a dropped stratum user label. Reject it explicitly.
    if [ -n "$user" ] && [ "$user" != null ]; then
        ok "stratum user label set ('$user') — what the dashboard discovers by"
    else
        bad "generated config has no pools[0].user"
    fi
}

phase_worker_api() {
    phase "worker-api — the :8080 contract (open read-only by default; Bearer when ACCESS_TOKEN set)"
    set_cfg '.control_upgrade = "disabled" | .control = "disabled" | .ACCESS_TOKEN = ""'
    wait_for 30 1 _http_answers http://127.0.0.1:8080/2/summary || true
    local body code
    body=$(curl -fsS --max-time 5 http://127.0.0.1:8080/2/summary 2>/dev/null || true)
    if [ -n "$body" ] && printf '%s' "$body" | jq -e '.hashrate' >/dev/null 2>&1; then
        ok "open posture: /2/summary readable with no token"
    else
        bad "open posture: /2/summary not readable without a token"
    fi
    if [ "$(jq -r '.http.host' "$GEN_CFG" 2>/dev/null)" = "0.0.0.0" ]; then
        ok "API bound to 0.0.0.0 (reachable from the stack host)"
    else
        bad "API not bound to 0.0.0.0 — the dashboard can't reach it"
    fi
    # restricted:true — control endpoints refuse. The refusal code varies by xmrig version; != 200 is the contract.
    code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 -X PUT http://127.0.0.1:8080/1/config 2>/dev/null || true)
    if [ -n "$code" ] && [ "$code" != 200 ]; then
        ok "restricted: PUT /1/config refused ($code)"
    else
        bad "restricted NOT enforced: PUT /1/config answered $code"
    fi
    set_cfg '.ACCESS_TOKEN = "tok-114"'
    wait_for 30 1 _http_answers http://127.0.0.1:8080/2/summary || true
    code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 http://127.0.0.1:8080/2/summary 2>/dev/null || true)
    if [ "$code" = 401 ]; then
        ok "custom token: unauthed read -> 401"
    else
        bad "custom token: unauthed read answered $code (want 401)"
    fi
    body=$(curl -fsS --max-time 5 -H "Authorization: Bearer tok-114" http://127.0.0.1:8080/2/summary 2>/dev/null || true)
    if printf '%s' "$body" | jq -e '.hashrate' >/dev/null 2>&1; then
        ok "custom token: matching Bearer -> 200"
    else
        bad "custom token: matching Bearer failed"
    fi
    set_cfg '.ACCESS_TOKEN = ""' && _xmrig_overlay_rows
}

_api8081_active() { api8081 --max-time "${1:-5}" http://127.0.0.1:8081/health | jq -es 'length == 1 and .[0].service_active == true'; }

phase_api_impact() {
    phase "api-impact — the sister API must not shave hashrate (#99 perf guard)"
    set_cfg '.api = "enabled"'
    if ! wait_for 40 3 _api8081_active; then
        bad "sister API did not come up on :8081 — cannot measure impact"
        return 0
    fi
    ok "sister API serving on :8081"
    # Let the 10s hashrate window warm up, then sample a baseline.
    local waited=0 hr
    while [ "$waited" -lt 90 ]; do
        hr=$(live_hashrate)
        if [ -n "$hr" ] && awk -v h="$hr" 'BEGIN{exit !(h > 0)}'; then break; fi
        sleep 3
        waited=$((waited + 3))
    done
    if [ -z "$hr" ] || ! awk -v h="$hr" 'BEGIN{exit !(h > 0)}'; then
        bad "no live hashrate to baseline against"
        return 0
    fi
    sample_mean() {
        local label=$1 n=$2 iv=$3 v vals=""
        for _ in $(seq 1 "$n"); do
            v=$(live_hashrate)
            [ -n "$v" ] && vals="$vals $v"
            sleep "$iv"
        done
        printf '    samples %s:%s\n' "$label" "$vals" >&2
        # shellcheck disable=SC2086
        printf '%s\n' $vals | awk '{s += $1; n++} END {if (n > 0) printf "%.1f", s / n}'
    }
    local base loaded tol="${E2E_API_IMPACT_TOLERANCE_PCT:-3}" pairs="${E2E_API_IMPACT_PAIRS:-3}" i pair_list=() median served
    local htok hauth=()
    htok=$(jq -r '.ACCESS_TOKEN // empty' "$CFG" 2>/dev/null || true)
    [ -n "$htok" ] && hauth=(-H "Authorization: Bearer $htok")
    for i in $(seq 1 "$pairs"); do
        base=$(sample_mean "pair $i base" 3 5)
        for _ in 1 2 3 4; do
            hammer_start curl -fsS --max-time 300 "${hauth[@]}" "http://127.0.0.1:8081/2/summary?[1-10000]"
        done
        sleep 10
        loaded=$(sample_mean "pair $i loaded" 3 5)
        served=$(api8081 http://127.0.0.1:8081/2/summary | jq -rs 'if length == 1 then .[0] | type else "nothing" end' 2>/dev/null || true)
        hammer_stop
        if [ "$served" != object ]; then
            bad "sister API did not serve /2/summary during load window $i, so nothing was measured"
            return 0
        fi
        if [ -z "$base" ] || [ -z "$loaded" ]; then
            bad "could not sample hashrate around load window $i (base='$base' loaded='$loaded')"
            return 0
        fi
        printf '    pair %s: %s -> %s H/s\n' "$i" "$base" "$loaded"
        pair_list+=("$base:$loaded")
        sleep 10
    done
    if median=$(api_impact_median_pct "$tol" "${pair_list[@]}"); then
        ok "hashrate under API hammering within ${tol}% of baseline (median of ${pairs} interleaved pairs: ${median}% of baseline; ${pair_list[*]})"
    else
        bad "sister API load shaved hashrate beyond ${tol}%: median of ${pairs} interleaved pairs is ${median}% of baseline (${pair_list[*]})"
    fi
    local t0 t1 elapsed answered=0 budget="${E2E_API_LATENCY_S:-15}"
    t0=$(date +%s)
    ! _api8081_active "$budget" >/dev/null 2>&1 || answered=1
    t1=$(date +%s)
    elapsed=$((t1 - t0))
    if [ "$answered" = 0 ]; then
        bad "sister API gave no valid /health answer within ${budget}s under load"
    elif [ "$elapsed" -lt "$budget" ]; then
        ok "sister API answers /health in ${elapsed}s under full mining load (budget ${budget}s)"
    else
        bad "sister API too slow under load: /health took >=${budget}s — handler starved (check Nice / MaxConnections)"
    fi
    set_cfg '.api = "disabled"'
}

phase_network() {
    phase "network — nothing listens or leaks beyond what the config defines"
    local port="${PITHEAD_URL##*:}" remotes bad_remote=0 r xl k1 k2 sweep waited=0 settle polls=0
    # Wait up to 45s, then require the pool to be XMRig's only established TCP peer.
    remotes=$(ss -Htnp 2>/dev/null | awk '$1 == "ESTAB" && /xmrig/ {print $5}' | sort -u)
    while [ -z "$remotes" ] && [ "$waited" -lt 45 ]; do
        sleep 5
        waited=$((waited + 5))
        remotes=$(ss -Htnp 2>/dev/null | awk '$1 == "ESTAB" && /xmrig/ {print $5}' | sort -u)
    done
    if [ -n "$remotes" ]; then
        for r in $remotes; do
            case "$r" in
            *:"$port") ;;
            *)
                bad_remote=1
                bad "unexpected xmrig peer: $r"
                ;;
            esac
        done
        [ "$bad_remote" = 0 ] && ok "outbound: xmrig's only TCP peers are the pool (:$port)"
    else
        bad "no established xmrig connections found to inspect"
    fi
    set_cfg '.control = "enabled" | .ACCESS_TOKEN = "tok-507" | .api_allow_from = "127.0.0.1/32"'
    wait_for 30 1 _port_listening 8081 || true
    ss -Htln 2>/dev/null | grep -q ':8081 ' && ok ":8081 listening from control alone, api never set (#507)" || bad ":8081 not listening though control implies api (#507)"
    set_cfg '.api = "enabled"'
    sleep 3
    phase_api_allowlist_row
    if ss -Htln 2>/dev/null | grep -q ':8081 '; then
        ok ":8081 listening while api enabled"
    else
        bad ":8081 not listening while api enabled"
    fi
    xl=$(ss -Htlnp 2>/dev/null | awk '/xmrig/ {print $4}' | grep -v ':8080$' | sort -u || true)
    if [ -z "$xl" ]; then
        ok "miner listens on :8080 only"
    else
        bad "miner has unexpected listeners: $xl"
    fi
    settle=$SECONDS
    while :; do
        k2=$(api8081 --max-time 5 http://127.0.0.1:8081/2/summary)
        polls=$((polls + 1))
        printf '%s' "$k2" | jq -e '.rigforge.xmrig_api != "unreachable"' >/dev/null 2>&1 && break
        [ $((SECONDS - settle)) -ge 30 ] && break
        sleep 2
    done
    printf 'summary-settle: polls=%s elapsed_s=%s\n' "$polls" "$((SECONDS - settle))"
    k1=$(api8080 http://127.0.0.1:8080/2/summary | jq -cS 'keys' 2>/dev/null || true)
    printf '%s\n' "${k1:-null}" "${k2:-null}" | summary_contract_diagnostics
    if [ -n "$k1" ] && printf '%s' "$k2" | jq -e '(.rigforge | type) == "object" and (.generated_at | type) == "string" and (.generated_at as $g | [try ($g | fromdateiso8601 | strftime("%Y-%m-%dT%H:%M:%SZ")) catch empty] == [$g])' >/dev/null 2>&1 &&
        [ "$k1" = "$(printf '%s' "$k2" | jq -cS 'del(.rigforge, .generated_at) | keys' 2>/dev/null || true)" ]; then
        ok "wire superset: sister /2/summary = xmrig's keys + rigforge + generated_at"
    else
        bad "sister summary lacks valid metadata or its XMRig key superset differs"
    fi
    if printf '%s' "$k2" | jq -e '.rigforge.config_meta.revision | test("^[0-9a-f]{16}$")' >/dev/null 2>&1 &&
        [ "$(stat -c %a "$HERE/.rigforge-revision-key" 2>/dev/null)" = 600 ] && ! printf '%s' "$k2" | grep -qF "$(cat "$HERE/.rigforge-revision-key" 2>/dev/null)"; then
        ok "feed revision is keyed: 16-hex, key file 0600 and never served (#629)"
    else
        bad "feed revision is not a keyed 16-hex digest, or the key is missing, readable or served (#629)"
    fi
    set_cfg '.ACCESS_TOKEN = "tok-net1" | .pools[0].pass = "pass-net1"'
    sleep 3
    sweep=$(
        for p in 8080 8081; do
            for path in /1/summary /2/summary /health /tune /nope; do
                curl -is --max-time 8 -H "Authorization: Bearer tok-net1" "http://127.0.0.1:$p$path" 2>/dev/null || true
                curl -is --max-time 8 "http://127.0.0.1:$p$path" 2>/dev/null || true
            done
        done
    )
    case "$sweep" in
    *tok-net1*) bad "leak: ACCESS_TOKEN appears in a response" ;;
    *) ok "leak sweep: ACCESS_TOKEN never appears in any response (both ports, all routes + errors)" ;;
    esac
    case "$sweep" in
    *pass-net1*) bad "leak: the stratum pass appears in a response" ;;
    *) ok "leak sweep: pools[].pass never appears in any response" ;;
    esac
    set_cfg '.api = "disabled" | .control_upgrade = "disabled" | .control = "disabled" | .ACCESS_TOKEN = "" | .pools[0].pass = "x"'
    sleep 3
    if ss -Htln 2>/dev/null | grep -q ':8081 '; then
        bad ":8081 still listening after api disabled"
    else
        ok ":8081 closed when api disabled"
    fi
}

phase_stratum_auth() {
    phase "stratum-auth — right pass mines, wrong pass is rejected (#113, stack phase 1)"
    if [ -z "${E2E_STRATUM_PASS:-}" ]; then
        [ "${1:-}" != required ] || die "stratum-auth: missing E2E_STRATUM_PASS"
        skip "E2E_STRATUM_PASS not set (stack auth off, or secret not provided) — phases skipped"
        return 0
    fi
    if [ -z "$WLOG" ]; then
        bad "no worker xmrig.log found — run the connect phase (or setup) first"
        return 0
    fi
    printf '%s\0%s' "$PITHEAD_URL" "$E2E_STRATUM_PASS" | set_cfg '($fixture | split("\u0000")) as $f | .pools = [(.pools[0] | {user}) + {url: $f[0], pass: $f[1]}]' soft --rawfile fixture /dev/stdin 2>/dev/null || die "stratum-auth: fixture setup failed"
    : >"$WLOG" || true
    "$RIGFORGE" restart >/dev/null 2>&1
    if wait_for_job 60; then
        ok "right pass: worker mines"
    else
        bad "right pass: no stratum job within 60s"
    fi
    set_cfg '.pools[0].pass = "wrong-114"' soft 2>/dev/null || die "stratum-auth: wrong-password setup failed"
    : >"$WLOG" || true
    "$RIGFORGE" restart >/dev/null 2>&1
    local waited=0
    while [ "$waited" -lt 60 ] && ! grep -qi 'permission denied\|login error' "$WLOG" 2>/dev/null; do
        sleep 3
        waited=$((waited + 3))
    done
    if grep -qi 'permission denied\|login error' "$WLOG" 2>/dev/null; then
        ok "wrong pass: rejected by the proxy"
    else
        _connect_bad "wrong pass: no rejection within 60s"
    fi
    if grep -q 'new job from' "$WLOG" 2>/dev/null; then
        bad "wrong pass: worker still received jobs (auth not enforced?)"
    else
        ok "wrong pass: no jobs delivered"
    fi
    printf '%s' "$E2E_STRATUM_PASS" | set_cfg '.pools[0].pass = $password' soft --rawfile password /dev/stdin 2>/dev/null || die "stratum-auth: recovery setup failed"
    : >"$WLOG" || true
    "$RIGFORGE" restart >/dev/null 2>&1
    if wait_for_job 60; then
        ok "rotation runbook: re-pasting the right pass recovers the worker"
    else
        bad "rotation runbook: worker did not recover after restoring the pass"
    fi
}

source "$(dirname "${BASH_SOURCE[0]}")/e2e-donation.sh" && source "$(dirname "${BASH_SOURCE[0]}")/e2e-config-ownership.sh" && source "$(dirname "${BASH_SOURCE[0]}")/e2e-effective-payout.sh" && source "$(dirname "${BASH_SOURCE[0]}")/e2e-selftest.sh" && source "$(dirname "${BASH_SOURCE[0]}")/e2e-shared-host.sh"

summary() {
    printf '\ne2e-pithead: \033[1;32m%d ok\033[0m, ' "$PASS"
    if [ "$FAIL" -gt 0 ]; then
        printf '\033[1;31m%d failed\033[0m\n' "$FAIL"
        exit 1
    fi
    printf '0 failed\n'
}

phase_log_ring() {
    phase "log-ring — bounded, redacted ring fills and wraps on this rig (#691)"
    local ring="/run/rigforge-api/log-ring.jsonl" cap=1048576 i
    set_cfg '.logs = "enabled" | .log_ring_mb = 1' soft || { bad "log-ring: enable via config + apply"; return 0; }
    if ! wait_for 60 2 systemctl is-active --quiet rigforge-log-ring.service; then
        bad "log-ring: writer unit active within 60s of enabling logs"
        return 0
    fi
    ok "log-ring: rigforge-log-ring.service active"
    if ! wait_for 60 2 test -s "$ring"; then
        bad "log-ring: ring file fills within 60s"
        return 0
    fi
    ok "log-ring: ring file fills at $ring"
    if systemctl cat rigforge-log-ring.service 2>/dev/null | grep -q -- "--source journal"; then
        ok "log-ring: appliance journald source selected"
    elif [ -n "$WLOG" ] && [ -f "$WLOG" ]; then
        ok "log-ring: file source selected ($WLOG)"
    else
        bad "log-ring: neither journald nor a worker log found"
    fi
    if [ -s "$ring" ] && [ "$(stat -c %s "$ring" 2>/dev/null || echo 0)" -le $((cap + 8192)) ]; then
        ok "log-ring: ring stays within the 1 MiB cap"
    else
        bad "log-ring: ring exceeds the 1 MiB cap"
    fi
    if python3 -I - "$HERE/util/log-ring.py" "$ring" <<'PY' >/dev/null 2>&1; then
import runpy, sys
m = runpy.run_path(sys.argv[1])
entries, _, _ = m["read_ring"](sys.argv[2], 0)
seqs = [e["seq"] for e in entries]
assert seqs and seqs == sorted(seqs) and len(set(seqs)) == len(seqs)
PY
        ok "log-ring: entries are JSONL with strictly increasing seq"
    else
        bad "log-ring: ring entries are JSONL with strictly increasing seq"
    fi
    if [ -n "$WLOG" ] && [ -f "$WLOG" ] && systemctl cat rigforge-log-ring.service 2>/dev/null | grep -q -- "--source file"; then
        for i in $(seq 1 2500); do printf 'e2e fill line %s %s\n' "$i" "$(printf 'x%.0s' $(seq 1 600))" >>"$WLOG"; done
        if wait_for 90 2 python3 -I -c "import json,sys; d=json.load(open(sys.argv[1]+'.state.json')); sys.exit(0 if d['total'] >= 2500 else 1)" "$ring"; then
            local lost
            lost=$(python3 -I -c "import runpy,sys; m=runpy.run_path(sys.argv[1]); print(m['read_ring'](sys.argv[2], 0)[2])" "$HERE/util/log-ring.py" "$ring" 2>/dev/null || echo 0)
            if [ "${lost:-0}" -gt 0 ] && [ "$(stat -c %s "$ring" 2>/dev/null || echo 0)" -le $((cap + 8192)) ]; then
                ok "log-ring: wrap drops the oldest entries and reports $lost lost lines within the cap"
            else
                bad "log-ring: wrap reports lost lines within the cap (lost=${lost:-0})"
            fi
        else
            bad "log-ring: writer consumes the fed lines within 90s"
        fi
    fi
    set_cfg '.logs = "disabled"' soft || bad "log-ring: disable via config + apply"
    if ! systemctl is-enabled --quiet rigforge-log-ring.service 2>/dev/null && ! systemctl is-active --quiet rigforge-log-ring.service 2>/dev/null; then
        ok "log-ring: logs=disabled removes the writer"
    else
        bad "log-ring: logs=disabled removes the writer"
    fi
}

phase_refresh_baseline() {
    phase "refresh-baseline — measure one api-refresh tick and the status, doctor and apply verbs on a fixture (#704)"
    local out
    out="$(mktemp -d)/refresh-baseline.tsv"
    if bash "$HERE/tests/measure-refresh-baseline.sh" --reps 5 --warmup 1 --label control-arm --out "$out"; then
        ok "refresh baseline measured on this rig-class host"
    else
        bad "refresh baseline measured on this rig-class host" "measurement script failed"
    fi
    rm -rf "$(dirname "$out")"
}

proof_preflight "${1:-all}"
require_preflight "$@"
[ "${1:-all}" = all ] || declare -F "phase_${1//-/_}" >/dev/null || die "unknown phase '$1' (connect|worker-api|api-impact|network|network-sequence|stratum-auth|dashboard|dev-fee|config-ownership|effective-payout|control|control-replay-thermal|control-replay-pools|access-tokens|thread-profile|shared-host|refresh-baseline|log-ring|selftest|all)"
replay_lock "${1:-all}"

snapshot_config
proof_begin
case "${1:-all}" in
connect) phase_connect ;;
worker-api) phase_worker_api ;;
api-impact) phase_api_impact ;;
network) phase_network ;;
network-sequence) phase_network_sequence ;;
stratum-auth) phase_stratum_auth required ;;
dashboard) phase_dashboard ;;
dev-fee | selftest | effective-payout) "phase_${1//-/_}" ;;
config-ownership) phase_config_ownership ;;
control) phase_control ;;
control-replay-thermal | control-replay-pools) phase_control_replay "${1##*-}" ;;
access-tokens) phase_access_tokens ;;
shared-host) phase_shared_host ;;
thread-profile) phase_thread_profile ;;
refresh-baseline) phase_refresh_baseline ;;
log-ring) phase_log_ring ;;
all)
    for run_phase in phase_connect phase_worker_api phase_api_impact phase_network phase_stratum_auth phase_dashboard phase_dev_fee phase_control phase_access_tokens; do
        "$run_phase"
        [ "$FAIL" -eq 0 ] || break
    done
    ;;
*) die "unknown phase '$1' (connect|worker-api|api-impact|network|network-sequence|stratum-auth|dashboard|dev-fee|config-ownership|effective-payout|control|control-replay-thermal|control-replay-pools|access-tokens|thread-profile|shared-host|refresh-baseline|log-ring|selftest|all)" ;;
esac
_cleanup || bad "pre-test config/runtime restoration failed; snapshot retained at $SAVED_CFG"
trap - EXIT
[ "${E2E_PROOF_ACTIVE:-0}" != 1 ] || proof_finish "$FAIL" || bad "worker proof incomplete or invalid"
summary
