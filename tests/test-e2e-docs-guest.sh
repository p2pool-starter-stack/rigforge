#!/usr/bin/env bash
# shellcheck disable=SC2016
set -uo pipefail
STANDALONE_586=0
if [ -z "${ROOT:-}" ]; then
    STANDALONE_586=1
    ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
    SANDBOX="$(mktemp -d)"
    trap 'rm -rf "$SANDBOX"' EXIT
    PASS=0
    FAIL=0
    ok() {
        PASS=$((PASS + 1))
        printf '  PASS %s\n' "$1"
    }
    bad() {
        FAIL=$((FAIL + 1))
        printf '  FAIL %s: %s\n' "$1" "$2" >&2
    }
    assert_rc() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "expected $3, got $2"; fi; }
    assert_contains() { case "$2" in *"$3"*) ok "$1" ;; *) bad "$1" "missing $3" ;; esac }
fi

echo "== unit: docs replay guest verification (#586) =="
T586="$(mktemp -d "$SANDBOX/docs-guest.XXXXXX")"
mkdir -p "$T586/bin" "$T586/clone/data/worker/xmrig/build" "$T586/state" "$T586/grub.d"
POOL_HOST="pool-$PPID"
POOL_ADDRESS="address-$PPID"
POOL_PORT="$((20000 + PPID % 10000))"
API_PORT="$((POOL_PORT + 1))"
API_BIND="bind-$PPID"
LOOPBACK_ADDRESS="loop-$PPID"

printf 'boot-before\n' >"$T586/boot-id"
printf 'root=fixture quiet\n' >"$T586/cmdline"
printf 'flags avx2 fixture\n' >"$T586/cpuinfo"
printf 'ID=ubuntu\n' >"$T586/os-release"
printf '0\n' >"$T586/hugepages-2m"
printf 'GRUB_CMDLINE_LINUX_DEFAULT="quiet"\n' >"$T586/grub"
printf 'generated grub fixture\n' >"$T586/grub.cfg"
printf 'fstab fixture\n' >"$T586/fstab"
printf 'limits fixture\n' >"$T586/limits"
printf 'modules fixture\n' >"$T586/modules"
: >"$T586/nft-present"
rm "$T586/nft-present"

jq -n --arg url "$POOL_HOST:$POOL_PORT" '{HOME_DIR:"DYNAMIC_HOME",pools:[{url:$url}]}' >"$T586/clone/config.json"
cat >"$T586/nft-chain.json" <<NFTCHAIN
{"nftables":[{"rule":{"family":"inet","table":"rigforge","chain":"api","expr":[{"match":{"left":{"payload":{"protocol":"tcp","field":"dport"}},"right":@PORT@}},{"counter":{"packets":@DROPPED@}},{"drop":null}]}}]}
NFTCHAIN
jq -n --arg url "$POOL_HOST:$POOL_PORT" --arg host "$API_BIND" --argjson port "$API_PORT" '{pools:[{url:$url,enabled:true}],"donate-level":0,"donate-over-proxy":0,http:{host:$host,port:$port,restricted:true,"access-token":null}}' >"$T586/clone/data/worker/xmrig/build/config.json"

printf '%s\n' '#!/usr/bin/env bash' 'case "$1" in -s) echo Linux ;; -m) echo x86_64 ;; esac' >"$T586/bin/uname"
printf '%s\n' '#!/usr/bin/env bash' 'if [ "$1" = -p ]; then echo systemd; fi' >"$T586/bin/ps"
printf '%s\n' '#!/usr/bin/env bash' \
    'case "$1" in' \
    'is-system-running) exit 0 ;;' \
    'list-unit-files|list-units) [ "${FAKE_SYSTEMCTL_FAIL:-0}" = 1 ] && exit 2; [ -n "${FAKE_UNITS_LIST:-}" ] && printf "%b" "$FAKE_UNITS_LIST"; [ "${FAKE_UNITS:-}" = present ] && echo "xmrig.service enabled"; exit 0 ;;' \
    'is-enabled) [ "${FAKE_INSTALLED:-0}" = 1 ] ;;' \
    'is-active) [ "${FAKE_INSTALLED:-0}" = 1 ] && [ "${FAKE_INACTIVE:-0}" != 1 ] ;;' \
    'show) [ "${FAKE_SHOW_FAIL:-0}" = 1 ] && exit 1; if [ -n "${FAKE_XMRIG_SHOW:-}" ]; then printf "%b" "$FAKE_XMRIG_SHOW"; else printf "%s\n" "${FAKE_FRAGMENT:-/etc/systemd/system/xmrig.service}"; fi ;;' \
    'esac' >"$T586/bin/systemctl"
printf '%s\n' '#!/usr/bin/env bash' '[ "${FAKE_PROCESSES:-}" = present ] && echo "123 xmrig"; exit 0' >"$T586/bin/pgrep"
printf '%s\n' '#!/usr/bin/env bash' 'printf "%b" "${FAKE_JOURNAL:-}"' >"$T586/bin/journalctl"
printf '%s\n' '#!/usr/bin/env bash' 'case "$*" in *rev-parse*) printf "%s\n" "${FAKE_HEAD:-$(printf a%.0s {1..40})}" ;; *) exit 0 ;; esac' >"$T586/bin/git"
printf '%s\n' '#!/usr/bin/env bash' \
    '[ "${FAKE_SS_FAIL:-0}" = 1 ] && exit 2' \
    'case "$1" in' \
    '-Htnp) [ "${FAKE_PEER:-}" = present ] && printf "ESTAB 0 0 local %s:%s users:xmrig\n" "$FAKE_POOL_ADDRESS" "$FAKE_POOL_PORT" ;;' \
    '*) [ "${FAKE_LISTENER:-}" = present ] && printf "LISTEN 0 0 bind:%s users:xmrig\n" "$FAKE_API_PORT" ;;' \
    'esac' \
    'exit 0' >"$T586/bin/ss"
printf '%s\n' '#!/usr/bin/env bash' \
    '[ "${FAKE_NFT_MODE:-}" = fail ] && exit 2' \
    'if [ "$1" = -j ] && [ "$3" = chain ]; then dropped=0; [ -s "$FAKE_DROP_FILE" ] && dropped=$(cat "$FAKE_DROP_FILE"); sed "s/@PORT@/$FAKE_API_PORT/;s/@DROPPED@/$dropped/" "$FAKE_NFT_CHAIN_TEMPLATE"; exit 0; fi' \
    'if [ -f "$FAKE_NFT_FILE" ]; then printf '\''{"nftables":[{"table":{"family":"inet","name":"rigforge"}}]}\n'\''; else printf '\''{"nftables":[]}\n'\''; fi' >"$T586/bin/nft"
printf '%s\n' '#!/usr/bin/env bash' 'printf "%s STREAM fixture\n" "$FAKE_RESOLVED_ADDRESS"' >"$T586/bin/getent"
printf '%s\n' '#!/usr/bin/env bash' \
    'case "$1" in' \
    '-o) printf "1: lo inet %s/8 scope host lo\n" "$FAKE_LOOPBACK_ADDRESS"; exit 0 ;;' \
    'netns) [ "$2" = exec ] && shift 3 && exec "$@"; exit 0 ;;' \
    'link) [ "$2" = show ] && exit 1; exit 0 ;;' \
    '-n) exit 0 ;;' \
    'esac' \
    'exit 0' >"$T586/bin/ip"
printf '%s\n' '#!/usr/bin/env bash' \
    'for a in "$@"; do if [ "$a" = --config ]; then cfg=$(cat); case "$cfg" in' \
    '*/status*) printf "{\"status\":\"%s\",\"reason\":\"%s\"}" "${FAKE_CONTROL_STATUS:-$(cat "$FAKE_STATUS_FILE" 2>/dev/null || echo applied)}" "${FAKE_CONTROL_REASON:-miner did not return to a live hashrate; rolled back and live}"; exit 0 ;;' \
    '*/apply*) if grep -q 127.0.0.1:1 "$(printf "%s" "$cfg" | sed -n "s/^data = \"@\(.*\)\"$/\1/p")"; then echo rolled_back >"$FAKE_STATUS_FILE"; else echo applied >"$FAKE_STATUS_FILE"; grep -q "DONATION.:0" "$(printf "%s" "$cfg" | sed -n "s/^data = \"@\(.*\)\"$/\1/p")" && { echo 0 >"$FAKE_DONATE_FILE"; jq ".\"donate-level\" = 0 | .\"donate-over-proxy\" = 0" "$FAKE_GENERATED" >"$FAKE_GENERATED.tmp" && mv "$FAKE_GENERATED.tmp" "$FAKE_GENERATED"; }; fi ;;& ' \
    '*/apply*|*/upgrade*) printf "{\"status\":\"accepted\",\"change_id\":\"0123456789abcdef\"}"; exit 0 ;;' \
    'esac; exit 7; fi; done' \
    'case "$*" in' \
    '*--interface*169.254.241.2*) if [ "${FAKE_REFUSE_MODE:-drop}" = pass ]; then printf 200; exit 0; fi; if [ "${FAKE_REFUSE_MODE:-drop}" = drop ]; then n=0; [ -s "$FAKE_DROP_FILE" ] && n=$(cat "$FAKE_DROP_FILE"); n=$((n + 1)); printf "%s" "$n" >"$FAKE_DROP_FILE"; fi; exit 7 ;;' \
    '*--interface*169.254.241.3*) printf "%s" "${FAKE_ACCEPT_CODE:-200}"; exit 0 ;;' \
    '*-X?PUT*) [ "${FAKE_CURL_MODE:-}" = transport ] && exit 7; [ "${FAKE_CURL_MODE:-}" = write200 ] && { printf 200; exit 0; }; case "$*" in *Bearer*) printf 403 ;; *) [ "${FAKE_TOKEN_SET:-0}" = 1 ] && printf 401 || printf 403 ;; esac ;;' \
    '*) [ -n "${FAKE_API_JSON:-}" ] && { printf "%s" "$FAKE_API_JSON"; exit 0; }; n=0; [ -f "$FAKE_CURL_COUNT" ] && n=$(cat "$FAKE_CURL_COUNT"); n=$((n + 1)); printf "%s" "$n" >"$FAKE_CURL_COUNT"; printf "{\"donate_level\":%s,\"hashrate\":{\"total\":[1]},\"connection\":{\"accepted\":%s,\"rejected\":0}}\n" "${FAKE_DONATE_LEVEL:-$(cat "$FAKE_DONATE_FILE" 2>/dev/null || echo 0)}" "$n" ;;' \
    'esac' >"$T586/bin/curl"
printf '%s\n' '#!/usr/bin/env bash' ':' >"$T586/bin/sleep"
printf '%s\n' '#!/usr/bin/env bash' 'exit "${FAKE_TIMEOUT_RC:-0}"' >"$T586/bin/timeout"
chmod +x "$T586/bin"/*

assert_eq_586() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "expected [$3], got [$2]"; fi; }

guest586() {
    env PATH="$T586/bin:$PATH" \
        E2E_BOOT_ID_FILE="$T586/boot-id" E2E_CMDLINE_FILE="$T586/cmdline" \
        E2E_CPUINFO_FILE="$T586/cpuinfo" E2E_OS_RELEASE_FILE="$T586/os-release" E2E_HUGEPAGES_2M_FILE="$T586/hugepages-2m" \
        E2E_GRUB_DEFAULT_FILE="$T586/grub" E2E_GRUB_CONFIG_FILE="$T586/grub.cfg" \
        E2E_GRUB_DROPIN_DIR="$T586/grub.d" E2E_FSTAB_FILE="$T586/fstab" E2E_LIMITS_FILE="$T586/limits" \
        E2E_MODULES_FILE="$T586/modules" E2E_MSR_LOAD_FILE="$T586/msr-load" \
        E2E_SHARE_TIMEOUT=1 E2E_SHARE_INTERVAL=1 E2E_ACTIVE_TIMEOUT=1 FAKE_NFT_FILE="$T586/nft-present" \
        FAKE_POOL_ADDRESS="$POOL_ADDRESS" FAKE_RESOLVED_ADDRESS="$POOL_ADDRESS" FAKE_POOL_PORT="$POOL_PORT" FAKE_API_PORT="$API_PORT" \
        FAKE_LOOPBACK_ADDRESS="$LOOPBACK_ADDRESS" FAKE_CURL_COUNT="$T586/curl-count" FAKE_STATUS_FILE="$T586/ctl-status" FAKE_DONATE_FILE="$T586/donate" FAKE_GENERATED="$T586/clone/data/worker/xmrig/build/config.json" \
        FAKE_DROP_FILE="$T586/drop-count" FAKE_NFT_CHAIN_TEMPLATE="$T586/nft-chain.json" E2E_CONTROL_STATE_DIR="$T586/ctrlstate" \
        E2E_SYSTEMD_SYSTEM_DIR="$T586/units" E2E_SYSTEMD_RUNTIME_DIR="$T586/no-runtime-units" "$@" \
        bash "$ROOT/tests/e2e-docs-guest.sh" "${CASE_PHASE:?}" "$T586/clone" "$T586/state"
}

CASE_PHASE=baseline guest586
assert_rc "guest verifier captures a fresh AVX2 systemd baseline" "$?" 0
CASE_PHASE=dry-run-check guest586
assert_rc "guest verifier proves dry-run left stable system state unchanged" "$?" 0
printf 'boot-installed\n' >"$T586/boot-id"
: >"$T586/nft-present"
: >"$T586/curl-count"
peer_err="$(CASE_PHASE=installed guest586 FAKE_INSTALLED=1 FAKE_PEER=present FAKE_POOL_ADDRESS="other-$PPID" 2>&1)"
peer_rc=$?
assert_rc "guest verifier rejects a same-port peer at another address" "$peer_rc" 1
assert_contains "peer negative control names the unexpected endpoint" "$peer_err" "xmrig has an unexpected peer"
GENERATED_FIXTURE="$T586/clone/data/worker/xmrig/build/config.json"
cp "$GENERATED_FIXTURE" "$T586/generated-config.saved"
jq --arg url "generated-$PPID:$POOL_PORT" '.pools[0].url = $url' "$GENERATED_FIXTURE" >"$T586/generated-config.changed"
mv "$T586/generated-config.changed" "$GENERATED_FIXTURE"
: >"$T586/curl-count"
pool_config_err="$(CASE_PHASE=installed guest586 FAKE_INSTALLED=1 FAKE_PEER=present 2>&1)"
pool_config_rc=$?
assert_rc "guest verifier rejects a generated pool that differs from prepared config" "$pool_config_rc" 1
assert_contains "generated pool mismatch is explicit" "$pool_config_err" "generated pool differs from prepared config"
mv "$T586/generated-config.saved" "$GENERATED_FIXTURE"
nft_install_err="$(CASE_PHASE=installed guest586 FAKE_INSTALLED=1 FAKE_PEER=present FAKE_NFT_MODE=fail 2>&1)"
nft_install_rc=$?
assert_rc "installed verification fails closed on nft inventory errors" "$nft_install_rc" 1
assert_contains "installed nft inventory error is explicit" "$nft_install_err" "nft inventory failed"
for curl_mode in transport write200; do
    : >"$T586/curl-count"
    api_err="$(CASE_PHASE=installed guest586 FAKE_INSTALLED=1 FAKE_PEER=present FAKE_CURL_MODE="$curl_mode" 2>&1)"
    api_rc=$?
    assert_rc "guest verifier rejects API write probe mode $curl_mode" "$api_rc" 1
    assert_contains "API write failure mode $curl_mode is explicit" "$api_err" "base API write probe"
done
: >"$T586/curl-count"
stdout_only="$(CASE_PHASE=installed guest586 FAKE_INSTALLED=1 FAKE_PEER=present FAKE_NFT_MODE=fail 2>/dev/null)"
assert_contains "check failures reach stdout so the guest agent returns them" "$stdout_only" "e2e-docs-guest: nft inventory failed"
rm -f "$T586/state/installed-boot-id"
inactive_out="$(CASE_PHASE=installed guest586 FAKE_INSTALLED=1 FAKE_INACTIVE=1 FAKE_PEER=present \
    FAKE_XMRIG_SHOW='ActiveState=failed\nSubState=failed\nResult=exit-code\nExecMainCode=1\nExecMainStatus=3\nNRestarts=0\nFragmentPath=/secret/path\nEnvironment=TOKEN=hunter2\n' \
    FAKE_JOURNAL='xmrig: unable to allocate memory\nxmrig: connect error: refused\nmain process exited, code=exited, status=3/FAILURE\ntoken=hunter2\nmain process exited, code=exited, status=3/FAILURE\nxmrig: permission denied\nControl process exited, status=203/EXEC\nnet use pool\nnew job\nnew job\n' 2>/dev/null)"
inactive_rc=$?
assert_rc "an inactive xmrig after reboot fails the installed check" "$inactive_rc" 1
assert_eq_586 "autostart failure prints exactly the seven diagnostic lines" "$(grep -c '^e2e-docs-guest: ' <<<"$inactive_out")" 7
assert_eq_586 "autostart failure reports the API as unavailable before the live config is read" "$(grep '^e2e-docs-guest: xmrig api' <<<"$inactive_out")" "e2e-docs-guest: xmrig api unavailable"
assert_eq_586 "autostart failure reports the classified progress counts" "$(grep '^e2e-docs-guest: xmrig progress' <<<"$inactive_out")" "e2e-docs-guest: xmrig progress dns=0 tmo=0 route=0 auth=0 tls=0 pool=1 job=2 acc=0 tnet=1 tcpu=0 trx=0 tmin=0"
assert_eq_586 "autostart failure reports the xmrig log tail" "$(grep '^e2e-docs-guest: xmrig log tail' <<<"$inactive_out")" "e2e-docs-guest: xmrig log tail: net use pool"
assert_eq_586 "autostart failure reports the xmrig log head" "$(grep '^e2e-docs-guest: xmrig log head' <<<"$inactive_out")" "e2e-docs-guest: xmrig log head: net use pool"
assert_eq_586 "autostart failure reports exactly the fixed-schema unit state" "$(grep '^e2e-docs-guest: xmrig state' <<<"$inactive_out")" "e2e-docs-guest: xmrig state ActiveState=failed SubState=failed Result=exit-code ExecMainCode=1 ExecMainStatus=3 NRestarts=0"
assert_eq_586 "autostart failure reports exactly the classified journal counts" "$(grep '^e2e-docs-guest: xmrig journal' <<<"$inactive_out")" "e2e-docs-guest: xmrig journal lines=10 st=3/FAILURE:2 st=203/EXEC:1 mem=1 sig=0 conn=1 cfg=0 huge=0 msr=0 exit=3 perm=1 bind=0 nofile=0 rx=0 err=1 fail=0"
case "$inactive_out" in *hunter2* | */secret/path*) bad "autostart diagnostics never echo journal text or unlisted properties" "leaked" ;; *) ok "autostart diagnostics never echo journal text or unlisted properties" ;; esac
assert_contains "autostart failure still names the failed assertion" "$inactive_out" "e2e-docs-guest: xmrig did not autostart within 1s"
value_32="$(printf 'a%.0s' {1..32})"
capped_out="$(CASE_PHASE=installed guest586 FAKE_INSTALLED=1 FAKE_INACTIVE=1 FAKE_PEER=present \
    FAKE_XMRIG_SHOW="Result=$value_32\nSubState=${value_32}a\nActiveState=\nExecMainCode=a=b\n" 2>/dev/null)"
assert_eq_586 "unit values are kept to 32 safe characters and masked otherwise" "$(grep '^e2e-docs-guest: xmrig state' <<<"$capped_out")" "e2e-docs-guest: xmrig state Result=$value_32 SubState=? ActiveState=? ExecMainCode=?"
empty_out="$(CASE_PHASE=installed guest586 FAKE_INSTALLED=1 FAKE_INACTIVE=1 FAKE_PEER=present FAKE_SHOW_FAIL=1 2>/dev/null)"
assert_eq_586 "a failing systemctl show is reported as unavailable" "$(grep '^e2e-docs-guest: xmrig state' <<<"$empty_out")" "e2e-docs-guest: xmrig state unavailable"
assert_eq_586 "a journal without exit tokens raises no spurious trap line" "$(grep -c 'command failed at line' <<<"$empty_out" || true)" 0
assert_eq_586 "an empty journal reports zero progress" "$(grep '^e2e-docs-guest: xmrig progress' <<<"$empty_out")" "e2e-docs-guest: xmrig progress dns=0 tmo=0 route=0 auth=0 tls=0 pool=0 job=0 acc=0 tnet=0 tcpu=0 trx=0 tmin=0"
assert_eq_586 "an empty journal has an empty log tail" "$(grep '^e2e-docs-guest: xmrig log tail' <<<"$empty_out")" "e2e-docs-guest: xmrig log tail: "
assert_eq_586 "an empty journal has an empty log head" "$(grep '^e2e-docs-guest: xmrig log head' <<<"$empty_out")" "e2e-docs-guest: xmrig log head: "
assert_eq_586 "an empty journal counts zero lines" "$(grep '^e2e-docs-guest: xmrig journal' <<<"$empty_out")" "e2e-docs-guest: xmrig journal lines=0 mem=0 sig=0 conn=0 cfg=0 huge=0 msr=0 exit=0 perm=0 bind=0 nofile=0 rx=0 err=0 fail=0"
rm -f "$T586/state/installed-boot-id"
for probe in "0 tcp-ok" "124 tcp-timeout" "1 tcp-refused"; do
    peer_state="$(CASE_PHASE=installed guest586 FAKE_INSTALLED=1 FAKE_RESOLVED_ADDRESS=10.0.0.9 FAKE_TIMEOUT_RC="${probe%% *}" \
        FAKE_XMRIG_SHOW='ActiveState=active\nSubState=running\n' 2>/dev/null)"
    assert_eq_586 "a missing pool peer reports the guest TCP probe ${probe#* }" "$(grep '^e2e-docs-guest: xmrig state' <<<"$peer_state")" "e2e-docs-guest: xmrig state ActiveState=active SubState=running pool=${probe#* }"
    assert_contains "a missing pool peer still names the failed assertion (${probe#* })" "$peer_state" "e2e-docs-guest: xmrig has no established pool peer within 1s"
done
api_state="$(CASE_PHASE=installed guest586 FAKE_INSTALLED=1 FAKE_RESOLVED_ADDRESS=10.0.0.9 \
    FAKE_API_JSON='{"connection":{"uptime":5,"failures":3,"error_log":["connect error: connection refused","read error: Connection reset","socket timed out","bad token x.y.z.w"]}}' 2>/dev/null)"
assert_eq_586 "the API connection counters are classified without echoing log text" "$(grep '^e2e-docs-guest: xmrig api' <<<"$api_state")" "e2e-docs-guest: xmrig api uptime=5 failures=3 elog=4 refused=1 tmo=1 unreach=0 dns=0 tls=0 auth=0 closed=1"
case "$api_state" in *"x.y.z.w"*) bad "API error text is never echoed" "leaked" ;; *) ok "API error text is never echoed" ;; esac
api_state="$(CASE_PHASE=installed guest586 FAKE_INSTALLED=1 FAKE_RESOLVED_ADDRESS=10.0.0.9 FAKE_API_JSON='not json' 2>/dev/null)"
assert_eq_586 "an unreadable API summary is reported as unavailable" "$(grep '^e2e-docs-guest: xmrig api' <<<"$api_state")" "e2e-docs-guest: xmrig api unavailable"
peer_state="$(CASE_PHASE=installed guest586 FAKE_INSTALLED=1 FAKE_XMRIG_SHOW='ActiveState=active\n' 2>/dev/null)"
assert_eq_586 "a missing pool peer prints exactly state, journal, api, progress, log head, log tail and the assertion" "$(grep -c '^e2e-docs-guest: ' <<<"$peer_state")" 7
assert_eq_586 "an unresolvable pool address is never probed" "$(grep '^e2e-docs-guest: xmrig state' <<<"$peer_state")" "e2e-docs-guest: xmrig state ActiveState=active pool=tcp-none"
case "$peer_state" in *"$POOL_ADDRESS"*) bad "pool probe never echoes the address" "leaked" ;; *) ok "pool probe never echoes the address" ;; esac
tail_out="$(CASE_PHASE=installed guest586 FAKE_INSTALLED=1 FAKE_RESOLVED_ADDRESS=10.0.0.9 \
    FAKE_JOURNAL='[2026-12-06 03:34:11.123]  net      use pool 10.77.0.1:3333 algo rx/0\n[2026-12-06 03:34:12.000]  net      connect error: Connection refused (docs-replay secret-pass-77)\n[2026-12-06 03:34:13.000]  randomx  init dataset algo rx/0 (4 threads) seed abcdef\n[2026-12-06 03:34:14.000]  cpu      READY threads 4/4 (4) huge pages 0% 0/4 memory 8192 KB\n[2026-12-06 03:34:15.000]  net      user alice token hunter2\nsystemd: Started xmrig\n' 2>/dev/null)"
assert_eq_586 "the xmrig log tail keeps only vocabulary words from the last four xmrig lines" "$(grep '^e2e-docs-guest: xmrig log tail' <<<"$tail_out")" "e2e-docs-guest: xmrig log tail: net connect error connection refused / randomx init dataset algo _ / cpu ready threads _ huge pages _ mem / net _"
assert_eq_586 "the xmrig log head keeps the first four xmrig lines" "$(grep '^e2e-docs-guest: xmrig log head' <<<"$tail_out")" "e2e-docs-guest: xmrig log head: net use pool _ algo _ / net connect error connection refused / randomx init dataset algo _ / cpu ready threads _ huge pages _ mem"
sym_out="$(CASE_PHASE=installed guest586 FAKE_INSTALLED=1 FAKE_RESOLVED_ADDRESS=10.0.0.9 \
    FAKE_JOURNAL='[2026-12-06 03:34:11.123]  net      [10.77.0.1:3333] 0.1\n[2026-12-06 03:34:12.123]  net\n' 2>/dev/null)"
assert_eq_586 "an xmrig line whose first word after the tag is not a word is still reported" "$(grep '^e2e-docs-guest: xmrig log head' <<<"$sym_out")" "e2e-docs-guest: xmrig log head: net _ / net"
case "$tail_out" in *10.77.0.1* | *secret-pass* | *alice* | *hunter2* | *abcdef*) bad "the xmrig log tail never echoes addresses, users or values" "leaked" ;; *) ok "the xmrig log tail never echoes addresses, users or values" ;; esac
mkdir "$T586/state/installed-boot-id"
abort_out="$(CASE_PHASE=installed guest586 FAKE_INSTALLED=1 FAKE_PEER=present 2>/dev/null)"
abort_rc=$?
rmdir "$T586/state/installed-boot-id"
assert_rc "an unexpected command failure aborts the verifier" "$abort_rc" 1
assert_contains "an unexpected abort names its line on stdout" "$abort_out" "e2e-docs-guest: command failed at line "
: >"$T586/curl-count"
CASE_PHASE=installed guest586 FAKE_INSTALLED=1 FAKE_PEER=present
assert_rc "guest verifier proves reboot autostart, pool, shares, API and nft state" "$?" 0
: >"$T586/curl-count"
HEAD40="$(printf 'a%.0s' {1..40})"
hp_run() {
    CASE_PHASE=reapplied guest586 FAKE_INSTALLED=1 FAKE_PEER=present E2E_EXPECTED_HEAD="$HEAD40" 2>&1
}
same_boot="$(hp_run)"
assert_contains "reapplied fails when the guest did not reboot after the candidate setup" "$same_boot" "e2e-docs-guest: guest did not reboot after the candidate setup"
printf 'boot-reapplied\n' >"$T586/boot-id"
bad_head="$(CASE_PHASE=reapplied guest586 FAKE_INSTALLED=1 FAKE_PEER=present E2E_EXPECTED_HEAD="$(printf 'b%.0s' {1..40})" 2>&1)"
assert_contains "reapplied fails when the checkout is not at the candidate commit" "$bad_head" "e2e-docs-guest: checkout is not at the candidate commit"
: >"$T586/curl-count"
hp_out="$(hp_run)"
assert_contains "reapplied fails when GRUB defaults carry no HugePages reservation" "$hp_out" "e2e-docs-guest: GRUB defaults carry no HugePages reservation"
assert_eq_586 "the HugePages marker reports the defaults shape, no drop-ins, no flags and the live shape" "$(grep '^e2e-docs-guest: hugepages' <<<"$hp_out")" "e2e-docs-guest: hugepages grub defaults cmdline: quiet
e2e-docs-guest: hugepages config flagged=0 total=0 live cmdline: root quiet"
printf 'GRUB_CMDLINE_LINUX_DEFAULT="quiet hugepagesz=2M hugepages=1168 secret=hunter2"\n' >"$T586/grub"
hp_out="$(hp_run)"
assert_contains "reapplied fails when the generated GRUB config carries no HugePages reservation" "$hp_out" "e2e-docs-guest: generated GRUB config carries no HugePages reservation"
mkdir -p "$T586/grub.d" && : >"$T586/grub.d/50-cloudimg-settings.cfg"
printf '%s\n' "linux /boot/vmlinuz root=UUID=abc ro hugepagesz=2M hugepages=1168" >"$T586/grub.cfg"
hp_out="$(hp_run)"
assert_contains "reapplied fails when the booted command line carries no HugePages reservation" "$hp_out" "e2e-docs-guest: the booted kernel command line carries no HugePages reservation"
assert_eq_586 "the HugePages marker lists drop-in names and masks values" "$(grep '^e2e-docs-guest: hugepages' <<<"$hp_out")" "e2e-docs-guest: hugepages grub defaults cmdline: quiet hugepagesz=N hugepages=N _
e2e-docs-guest: hugepages grub drop-in 50-cloudimg-settings.cfg
e2e-docs-guest: hugepages config flagged=1 total=0 live cmdline: root quiet"
case "$hp_out" in *hunter2* | *abc*) bad "the HugePages marker never echoes values" "leaked" ;; *) ok "the HugePages marker never echoes values" ;; esac
printf 'root=fixture quiet hugepagesz=2M hugepages=1168\n' >"$T586/cmdline"
hp_out="$(hp_run)"
assert_contains "reapplied fails when no 2 MiB HugePages are reserved" "$hp_out" "e2e-docs-guest: no 2 MiB HugePages are reserved after the candidate setup reboot"
printf '1168\n' >"$T586/hugepages-2m"
: >"$T586/curl-count"
CASE_PHASE=reapplied guest586 FAKE_INSTALLED=1 FAKE_PEER=present E2E_EXPECTED_HEAD="$HEAD40"
assert_rc "guest verifier proves the candidate setup re-run: mining, API, nft and the HugePages reservation after a reboot" "$?" 0
printf 'GRUB_CMDLINE_LINUX_DEFAULT="quiet"\n' >"$T586/grub"
printf 'generated grub fixture\n' >"$T586/grub.cfg"
printf 'root=fixture quiet\n' >"$T586/cmdline"
printf '0\n' >"$T586/hugepages-2m"
rm -rf "$T586/grub.d" && mkdir -p "$T586/grub.d"
printf 'boot-removed\n' >"$T586/boot-id"
rm "$T586/nft-present"
CASE_PHASE=removed guest586
assert_rc "guest verifier proves rebooted uninstall cleanup" "$?" 0
cp "$T586/grub.cfg" "$T586/grub.cfg.saved"
printf '%s\n' "linux /boot/vmlinuz-6.8 root=UUID=abc-123 ro console=tty1 hugepagesz=2M hugepages=1168 default_hugepagesz=2M secret=hunter2" "menuentry 'Ubuntu secret-title' {" >"$T586/grub.cfg"
grub_out="$(CASE_PHASE=removed guest586 2>/dev/null)"
grub_rc=$?
mv "$T586/grub.cfg.saved" "$T586/grub.cfg"
assert_rc "a changed generated GRUB config fails the removed check" "$grub_rc" 1
assert_eq_586 "a GRUB config difference reports counts and masked line shapes only" "$(grep '^e2e-docs-guest: grub config' <<<"$grub_out")" "e2e-docs-guest: grub config diff removed=1 added=2 flagged=1
e2e-docs-guest: grub config line < _
e2e-docs-guest: grub config line > linux _ root=UUID ro console hugepagesz=N hugepages=N default_hugepagesz=N _
e2e-docs-guest: grub config line > menuentry _"
assert_contains "a managed kernel flag in the generated GRUB config names the failed assertion" "$grub_out" "e2e-docs-guest: generated GRUB config still has managed kernel flags"
case "$grub_out" in *hunter2* | *abc-123* | *secret-title*) bad "GRUB diff markers never echo values or titles" "leaked" ;; *) ok "GRUB diff markers never echo values or titles" ;; esac
printf '%s\n' "linux /boot/vmlinuz-6.8 root=UUID=abc-123 ro msr.allow_writes=on" >"$T586/grub.cfg"
CASE_PHASE=removed guest586 >/dev/null 2>&1
assert_rc "a managed msr.allow_writes flag in the generated GRUB config fails the removed check" "$?" 1
printf '%s\n' "linux /boot/vmlinuz-6.8 root=UUID=abc-123 ro console=tty1 quiet" "menuentry 'Ubuntu regenerated' {" >"$T586/grub.cfg"
printf 'root=UUID=regenerated quiet\n' >"$T586/cmdline"
CASE_PHASE=removed guest586 >/dev/null 2>&1
assert_rc "a regenerated GRUB config and command line without managed flags pass the removed check and are snapshotted" "$?" 0
: >"$T586/nft-present"
removed_err="$(CASE_PHASE=removed guest586 2>&1)"
removed_rc=$?
assert_rc "guest verifier fails when uninstall leaves the nft table" "$removed_rc" 1
assert_contains "leftover nft negative control names the residue" "$removed_err" "inet rigforge nft table remains"
rm "$T586/nft-present"
units_out="$(CASE_PHASE=removed guest586 FAKE_UNITS_LIST='rigforge-api@.service enabled enabled\nrigforge-control.service loaded inactive dead RigForge secret description\nrigforge-$(touch-x).service loaded active running\nxmrig-very-long-name-that-is-not-a-real-unit-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.service static -\n' FAKE_XMRIG_SHOW='/etc/systemd/system/rigforge-x.service\n' 2>/dev/null)"
assert_eq_586 "a surviving unit prints at most three validated markers" "$(grep '^e2e-docs-guest: remaining unit' <<<"$units_out")" "e2e-docs-guest: remaining unit ? loaded active path=none
e2e-docs-guest: remaining unit rigforge-api@.service enabled enabled path=/etc/systemd/system/rigforge-x.service
e2e-docs-guest: remaining unit rigforge-control.service loaded inactive path=/etc/systemd/system/rigforge-x.service"
assert_eq_586 "no surviving paths prints no path markers" "$(grep -c '^e2e-docs-guest: remaining path' <<<"$units_out" || true)" 0
mkdir -p "$T586/units/multi-user.target.wants" "$T586/units/odd dir"
ln -s /nonexistent/rigforge-api.service "$T586/units/multi-user.target.wants/rigforge-api.service"
: >"$T586/units/rigforge-leftover.timer"
paths_out="$(CASE_PHASE=removed guest586 FAKE_UNITS_LIST='rigforge-api.service not-found inactive\n' 2>/dev/null)"
assert_eq_586 "surviving paths are reported with their type and dangling state" "$(grep '^e2e-docs-guest: remaining path' <<<"$paths_out" | sed "s|$T586|T|")" "e2e-docs-guest: remaining path ff T/units/rigforge-leftover.timer
e2e-docs-guest: remaining path lN T/units/multi-user.target.wants/rigforge-api.service"
assert_eq_586 "the surviving-path scan raises no stray trap line" "$(grep -c 'command failed at line' <<<"$paths_out" || true)" 0
rm -rf "$T586/units"
assert_contains "surviving units still name the failed assertion" "$units_out" "e2e-docs-guest: RigForge systemd units remain"
case "$units_out" in *secret* | *touch-x*) bad "remaining unit markers never echo descriptions or odd names" "leaked" ;; *) ok "remaining unit markers never echo descriptions or odd names" ;; esac
for failure in "FAKE_NFT_MODE=fail:nft" "FAKE_SS_FAIL=1:socket" "FAKE_SYSTEMCTL_FAIL=1:unit"; do
    setting="${failure%%:*}"
    label="${failure##*:}"
    command_name="${setting%%=*}"
    command_value="${setting#*=}"
    probe_err="$(CASE_PHASE=removed guest586 "$command_name=$command_value" 2>&1)"
    probe_rc=$?
    assert_rc "guest verifier fails closed on $label inventory errors" "$probe_rc" 1
    assert_contains "$label inventory error is explicit" "$probe_err" "inventory failed"
done

printf '1.18.1\n' >"$T586/clone/VERSION"
mkdir -p "$T586/ctrlstate" "$T586/ctrlstate-empty" "$T586/clone/backups" "$T586/units" "$T586/units-persistent"
touch "$T586/ctrlstate/last" "$T586/clone/backups/rigforge-backup-20261117-000000.tar.gz" "$T586/units-persistent/xmrig-evil.service"

: >"$T586/drop-count"
CASE_PHASE=allowlist-refuse guest586
assert_rc "guest verifier refuses the non-loopback source and sees the drop counter rise" "$?" 0
not_refused="$(CASE_PHASE=allowlist-refuse guest586 FAKE_REFUSE_MODE=pass 2>&1)"
assert_rc "guest verifier fails when the second source is accepted" "$?" 1
assert_contains "accepted-source negative control is explicit" "$not_refused" "second source was not refused"
: >"$T586/drop-count"
norise="$(CASE_PHASE=allowlist-refuse guest586 FAKE_REFUSE_MODE=norise 2>&1)"
assert_rc "guest verifier fails when the drop counter is stalled" "$?" 1
assert_contains "stalled counter negative control is explicit" "$norise" "drop counter did not rise"
: >"$T586/drop-count"
CASE_PHASE=allowlist-refuse guest586
bad_accept="$(CASE_PHASE=allowlist-accept guest586 FAKE_ACCEPT_CODE=403 2>&1)"
assert_rc "guest verifier fails a refused allowed-source probe" "$?" 1
assert_contains "refused allowed-source negative control is explicit" "$bad_accept" "did not receive HTTP 200"
CASE_PHASE=allowlist-accept guest586
assert_rc "guest verifier accepts the allowed second source and keeps loopback" "$?" 0

tok_err="$(CASE_PHASE=control-apply guest586 FAKE_INSTALLED=1 2>&1)"
assert_rc "control apply refuses to run without the token" "$?" 1
assert_contains "missing token is explicit" "$tok_err" "control token is missing"
jq '."donate-level" = 1 | ."donate-over-proxy" = 1' "$GENERATED_FIXTURE" >"$T586/gen.tmp" && mv "$T586/gen.tmp" "$GENERATED_FIXTURE"
ctl_rej="$(CASE_PHASE=control-apply guest586 FAKE_INSTALLED=1 FAKE_DONATE_LEVEL=1 E2E_CONTROL_TOKEN=fixturetoken FAKE_CONTROL_STATUS=rejected 2>&1)"
assert_rc "control apply fails when the rig rejects the change" "$?" 1
assert_contains "rejected control status is explicit" "$ctl_rej" "ended 'rejected'"
CASE_PHASE=control-apply guest586 FAKE_INSTALLED=1 FAKE_DONATE_LEVEL=1 E2E_CONTROL_TOKEN=fixturetoken
assert_rc "guest verifier proves one applied control change" "$?" 0
jq '."donate-level" = 0 | ."donate-over-proxy" = 0' "$GENERATED_FIXTURE" >"$T586/gen.tmp" && mv "$T586/gen.tmp" "$GENERATED_FIXTURE"
jq '."donate-level" = 1 | ."donate-over-proxy" = 1' "$GENERATED_FIXTURE" >"$T586/gen.tmp" && mv "$T586/gen.tmp" "$GENERATED_FIXTURE"
applied_bad="$(CASE_PHASE=control-revert guest586 FAKE_INSTALLED=1 FAKE_DONATE_LEVEL=1 FAKE_CONTROL_STATUS=applied E2E_CONTROL_TOKEN=fixturetoken 2>&1)"
assert_contains "a dead-pool change that is applied instead of rolled back fails" "$applied_bad" "control apply ended 'applied' (expected rolled_back)"
cp "$T586/clone/config.json" "$T586/config.saved" && cp "$GENERATED_FIXTURE" "$T586/gen.saved"
jq '.pools[0].url = "127.0.0.1:1"' "$T586/config.saved" >"$T586/clone/config.json" && jq '.pools[0].url = "127.0.0.1:1"' "$T586/gen.saved" >"$GENERATED_FIXTURE"
dead_left="$(CASE_PHASE=control-revert guest586 FAKE_INSTALLED=1 FAKE_DONATE_LEVEL=1 E2E_CONTROL_TOKEN=fixturetoken 2>&1)"
assert_contains "a rollback that leaves the dead pool in config.json fails" "$dead_left" "rolled-back pool change is still in config.json"
mv "$T586/config.saved" "$T586/clone/config.json" && mv "$T586/gen.saved" "$GENERATED_FIXTURE"
echo 1 >"$T586/donate"
not_live="$(CASE_PHASE=control-revert guest586 FAKE_INSTALLED=1 FAKE_PEER=present FAKE_CONTROL_REASON="rollback re-apply also failed to restore liveness" E2E_CONTROL_TOKEN=fixturetoken 2>&1)"
assert_contains "a rollback that does not restore a live miner fails" "$not_live" "the rollback did not restore a live miner"
echo 1 >"$T586/donate" && rm -f "$T586/curl-count"
jq '."donate-level" = 1 | ."donate-over-proxy" = 1' "$GENERATED_FIXTURE" >"$T586/gen.tmp" && mv "$T586/gen.tmp" "$GENERATED_FIXTURE"
CASE_PHASE=control-revert guest586 FAKE_INSTALLED=1 FAKE_PEER=present E2E_CONTROL_TOKEN=fixturetoken
assert_rc "guest verifier proves a rolled-back dead-pool change, then restores donation zero" "$?" 0
rm -f "$T586/donate" "$T586/ctl-status"

CASE_PHASE=upgrade-leg guest586 FAKE_INSTALLED=1 E2E_CONTROL_TOKEN=t E2E_UPGRADE_LEG=noop FAKE_CONTROL_STATUS=failed
assert_rc "noop leg fails on a failed status" "$?" 1
CASE_PHASE=upgrade-leg guest586 FAKE_INSTALLED=1 E2E_CONTROL_TOKEN=t E2E_UPGRADE_LEG=noop FAKE_CONTROL_STATUS=noop
assert_rc "remote-upgrade noop leg reaches noop with the checkout intact" "$?" 0
CASE_PHASE=upgrade-leg guest586 FAKE_INSTALLED=1 E2E_CONTROL_TOKEN=t E2E_UPGRADE_LEG=refused FAKE_CONTROL_STATUS=rolled_back
assert_rc "refused upgrade leg rolls back and leaves the throttle stamp" "$?" 0
no_stamp="$(CASE_PHASE=upgrade-leg guest586 FAKE_INSTALLED=1 E2E_CONTROL_TOKEN=t E2E_UPGRADE_LEG=refused FAKE_CONTROL_STATUS=rolled_back E2E_CONTROL_STATE_DIR="$T586/ctrlstate-empty" 2>&1)"
assert_rc "refused leg fails without a throttle stamp" "$?" 1
assert_contains "missing throttle stamp is explicit" "$no_stamp" "no throttle stamp"

HEAD_586="$(printf 'a%.0s' {1..40})"
forward586() {
    : >"$T586/ctrlstate/upgrade-last"
    CASE_PHASE=upgrade-leg guest586 FAKE_INSTALLED=1 E2E_CONTROL_TOKEN=t E2E_UPGRADE_LEG=forward E2E_EXPECTED_HEAD="$HEAD_586" "$@" 2>&1
}
rm -f "$T586/state/upgrade-tag"
no_mirror="$(forward586 FAKE_CONTROL_STATUS=applied)"
assert_contains "forward leg refuses to run without the mirror" "$no_mirror" "local mirror state is missing"
echo v1.19.1000 >"$T586/state/upgrade-tag"
forward586 FAKE_CONTROL_STATUS=applied >/dev/null
assert_rc "forward leg proves an applied remote upgrade onto the candidate" "$?" 0
assert_rc "forward leg clears the throttle stamp the refused leg left" "$([ -e "$T586/ctrlstate/upgrade-last" ] && echo 1 || echo 0)" 0
rolled="$(forward586 FAKE_CONTROL_STATUS=rolled_back)"
assert_rc "forward leg fails a rolled-back upgrade" "$?" 1
assert_contains "rolled-back forward leg is explicit" "$rolled" "ended 'rolled_back'"
off_head="$(forward586 FAKE_CONTROL_STATUS=applied FAKE_HEAD="$(printf 'b%.0s' {1..40})")"
assert_rc "forward leg fails when the upgrade lands elsewhere" "$?" 1
assert_contains "forward leg head mismatch is explicit" "$off_head" "did not land on the candidate commit"
rm -f "$T586/state/upgrade-tag"

M586="$T586/mirror"
git586() { git -c user.name=fixture -c user.email=fixture@localhost -c init.defaultBranch=main "$@"; }
git586 init --quiet "$M586/origin"
echo 1.19.0 >"$M586/origin/VERSION"
git586 -C "$M586/origin" add VERSION
git586 -C "$M586/origin" commit --quiet -m release
git586 clone --quiet "$M586/origin" "$M586/clone"
git586 -C "$M586/origin" checkout --quiet -b candidate
git586 -C "$M586/origin" commit --quiet --allow-empty -m candidate
cand586="$(git -C "$M586/origin" rev-parse HEAD)"
git -C "$M586/clone" fetch --quiet origin "$cand586"
git -C "$M586/clone" merge-base --is-ancestor "$cand586" origin/main
assert_rc "the candidate is not on origin/main before the mirror" "$?" 1
mirror586() {
    E2E_EXPECTED_HEAD="$cand586" bash "$ROOT/tests/e2e-docs-guest.sh" "$1" "$M586/clone" "$M586/state" 2>&1
}
mirror586 mirror-setup >/dev/null
assert_rc "mirror setup runs against real git" "$?" 0
git -C "$M586/clone" fetch --quiet --tags origin
assert_eq_586 "the mirror tags the candidate one patch series above the installed release" "$(git -C "$M586/clone" rev-parse -q --verify 'refs/tags/v1.19.1000^{commit}')" "$cand586"
git -C "$M586/clone" merge-base --is-ancestor "$cand586" origin/main
assert_rc "the tagged candidate passes the product's origin/main ancestry guard" "$?" 0
mirror586 mirror-restore >/dev/null
assert_rc "mirror restore runs against real git" "$?" 0
assert_eq_586 "origin is restored" "$(git -C "$M586/clone" remote get-url origin)" "$M586/origin"
git -C "$M586/clone" merge-base --is-ancestor "$cand586" origin/main
assert_rc "restored origin/main no longer holds the candidate" "$?" 1
assert_eq_586 "the synthetic tag and mirror are removed" "$(git -C "$M586/clone" tag -l)$([ -e "$M586/state/upgrade-mirror.git" ] && echo mirror)" ""
again="$(E2E_EXPECTED_HEAD=nothex bash "$ROOT/tests/e2e-docs-guest.sh" mirror-setup "$M586/clone" "$M586/state" 2>&1)"
assert_contains "mirror setup refuses a missing candidate" "$again" "expected candidate commit is missing"

: >"$T586/curl-count"
: >"$T586/nft-present"
bad_head="$(CASE_PHASE=upgraded guest586 FAKE_INSTALLED=1 FAKE_PEER=present E2E_EXPECTED_HEAD="$(printf 'b%.0s' {1..40})" 2>&1)"
assert_rc "upgraded verifier fails when the checkout is not the candidate" "$?" 1
assert_contains "candidate mismatch is explicit" "$bad_head" "not at the candidate commit"
CASE_PHASE=upgraded guest586 FAKE_INSTALLED=1 FAKE_PEER=present E2E_EXPECTED_HEAD="$(printf 'a%.0s' {1..40})"
assert_rc "upgraded verifier proves the candidate commit keeps shares landing at donation zero" "$?" 0
CASE_PHASE=upgraded guest586 FAKE_INSTALLED=1 FAKE_PEER=present FAKE_TOKEN_SET=1 E2E_CONTROL_TOKEN=fixturetoken E2E_EXPECTED_HEAD="$(printf 'a%.0s' {1..40})"
assert_rc "upgraded verifier proves the base-API write stays refused with the control token" "$?" 0
token401="$(CASE_PHASE=upgraded guest586 FAKE_INSTALLED=1 FAKE_PEER=present FAKE_TOKEN_SET=1 E2E_EXPECTED_HEAD="$(printf 'a%.0s' {1..40})" 2>&1)"
assert_rc "upgraded verifier fails when the bearer-less write probe is required" "$?" 1
assert_contains "tokenized 401 is explicit" "$token401" "did not return HTTP 403 (got 401)"

digest="$({ sha256sum "$T586/clone/config.json" || shasum -a 256 "$T586/clone/config.json"; } 2>/dev/null | awk '{print $1}')"
CASE_PHASE=restored guest586 E2E_RESTORED_CONFIG_SHA256="$digest"
assert_rc "restored verifier proves the backup round-trip digest" "$?" 0
stale="$(CASE_PHASE=restored guest586 E2E_RESTORED_CONFIG_SHA256="$(printf '0%.0s' {1..64})" 2>&1)"
assert_rc "restored verifier fails a digest mismatch" "$?" 1
assert_contains "digest mismatch is explicit" "$stale" "differs from the backup"
mv "$T586/clone/backups/rigforge-backup-20261117-000000.tar.gz" "$T586/archive.hold"
missing="$(CASE_PHASE=restored guest586 E2E_RESTORED_CONFIG_SHA256="$digest" 2>&1)"
assert_rc "restored verifier fails without the archive" "$?" 1
assert_contains "missing archive is explicit" "$missing" "backup archive is missing"
mv "$T586/archive.hold" "$T586/clone/backups/rigforge-backup-20261117-000000.tar.gz"

frag_err="$(CASE_PHASE=appliance guest586 FAKE_INSTALLED=1 2>&1)"
assert_rc "appliance verifier fails on a persistent unit fragment" "$?" 1
assert_contains "persistent fragment is explicit" "$frag_err" "not a runtime unit"
app() { CASE_PHASE=appliance guest586 FAKE_INSTALLED=1 FAKE_FRAGMENT=/run/systemd/system/xmrig.service "$@"; }
printf '0\n' >"$T586/hugepages-2m"
nohp="$(app FAKE_PEER=present 2>&1)"
assert_rc "appliance verifier fails without runtime HugePages" "$?" 1
assert_contains "missing HugePages are explicit" "$nohp" "appliance mode reserved no HugePages"
printf '1168\n' >"$T586/hugepages-2m"
nopeer="$(app 2>&1)"
assert_rc "appliance verifier fails when the miner has no pool peer" "$?" 1
assert_contains "a missing appliance pool peer is explicit" "$nopeer" "no established pool peer"
mkdir -p "$T586/units-wants/multi-user.target.wants" && ln -s /run/systemd/system/xmrig.service "$T586/units-wants/multi-user.target.wants/xmrig.service"
wants="$(app FAKE_PEER=present E2E_SYSTEMD_SYSTEM_DIR="$T586/units-wants" 2>&1)"
assert_contains "persistent enablement of a runtime unit is caught" "$wants" "wrote persistent units"
planted="$(CASE_PHASE=appliance guest586 FAKE_INSTALLED=1 FAKE_FRAGMENT=/run/systemd/system/xmrig.service E2E_SYSTEMD_SYSTEM_DIR="$T586/units-persistent" 2>&1)"
assert_rc "appliance verifier fails when a persistent unit exists" "$?" 1
assert_contains "planted persistent unit is explicit" "$planted" "wrote persistent units"
cp "$T586/grub.cfg" "$T586/grub.cfg.regenerated"
printf 'changed after uninstall\n' >"$T586/grub.cfg"
grub_app="$(CASE_PHASE=appliance guest586 FAKE_INSTALLED=1 FAKE_FRAGMENT=/run/systemd/system/xmrig.service 2>&1)"
assert_rc "appliance verifier fails when the generated GRUB config changes" "$?" 1
assert_contains "a changed GRUB config under appliance mode is explicit" "$grub_app" "appliance mode changed the generated GRUB config"
mv "$T586/grub.cfg.regenerated" "$T586/grub.cfg"
cp "$T586/cmdline" "$T586/cmdline.regenerated"
printf 'root=UUID=regenerated quiet changed\n' >"$T586/cmdline"
cmd_app="$(CASE_PHASE=appliance guest586 FAKE_INSTALLED=1 FAKE_FRAGMENT=/run/systemd/system/xmrig.service 2>&1)"
assert_rc "appliance verifier fails when the kernel command line changes" "$?" 1
assert_contains "a changed kernel command line under appliance mode is explicit" "$cmd_app" "appliance mode changed the kernel command line"
mv "$T586/cmdline.regenerated" "$T586/cmdline"
mv "$T586/state/grub-config-removed" "$T586/state/grub-config-removed.saved"
snap_app="$(CASE_PHASE=appliance guest586 FAKE_INSTALLED=1 FAKE_FRAGMENT=/run/systemd/system/xmrig.service 2>&1)"
assert_rc "appliance verifier fails without the post-uninstall snapshot" "$?" 1
assert_contains "a missing post-uninstall snapshot is explicit" "$snap_app" "the post-uninstall snapshot is missing"
mv "$T586/state/grub-config-removed.saved" "$T586/state/grub-config-removed"
rm -f "$T586/curl-count"
app FAKE_PEER=present
assert_rc "appliance verifier proves runtime-only units, mining and the baseline files intact" "$?" 0
rm -f "$T586/nft-present"
CASE_PHASE=appliance-removed guest586 E2E_SYSTEMD_SYSTEM_DIR="$T586/units-none"
assert_rc "appliance uninstall check passes on a clean guest" "$?" 0
for left in "FAKE_PROCESSES=present:processes" "FAKE_LISTENER=present:listeners" "E2E_SYSTEMD_SYSTEM_DIR=$T586/units-wants:unit files or links"; do
    out="$(CASE_PHASE=appliance-removed guest586 E2E_SYSTEMD_SYSTEM_DIR="$T586/units-none" "${left%%:*}" 2>&1)"
    assert_contains "appliance uninstall check names leftover ${left##*:}" "$out" "appliance uninstall left RigForge ${left##*:}"
done
: >"$T586/nft-present"
out="$(CASE_PHASE=appliance-removed guest586 E2E_SYSTEMD_SYSTEM_DIR="$T586/units-none" 2>&1)"
assert_contains "appliance uninstall check names a leftover nft table" "$out" "appliance uninstall left the inet rigforge nft table"
rm "$T586/nft-present"

if [ "$STANDALONE_586" = 1 ]; then
    printf 'docs guest tests: %s passed, %s failed\n' "$PASS" "$FAIL"
    [ "$FAIL" = 0 ]
fi
