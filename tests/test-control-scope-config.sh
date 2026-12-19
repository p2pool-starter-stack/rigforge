#!/usr/bin/env bash
# shellcheck disable=SC1090,SC2034
set -uo pipefail
SCRIPT="$1" ROOT="$2" TMP="$3"
FAILS=0
check() {
    case "$3" in
    *"$4"*) [ "$2" = has ] && echo "ok: $1" || {
        echo "FAIL: $1 [$3]"
        FAILS=1
    } ;;
    *) [ "$2" = has ] && {
        echo "FAIL: $1 [$3]"
        FAILS=1
    } || echo "ok: $1" ;;
    esac
}
parse() {
    local f="$TMP/$2.json"
    printf '{ "pools": [{"url": "h:3333"}], %s }' "$3" >"$f"
    (
        source "$SCRIPT"
        CONFIG_JSON="$f" SCRIPT_DIR="$ROOT"
        set +e
        if [ "$1" = write ]; then RIGFORGE_CONFIG_WRITE=1 parse_config 2>&1; else RIGFORGE_TOLERATE_DONATION_TOR=1 parse_config 2>&1; fi
        echo "rc=$? tokens=$ACCESS_TOKENS_JSON"
    )
}
out="$(parse write ok '"ACCESS_TOKENS": {"bench": "bench-tok-1", "two  words": "t-2"}, "ACCESS_TOKENS_UPDATE": ["bench", "ghost"], "ACCESS_TOKENS_RESTART": []')"
check "scope name lists parse on a config write (#955)" has "$out" "rc=0"
check "ACCESS_TOKENS is still read whole by the same jq call (#955)" has "$out" 'tokens={"bench":"bench-tok-1","two  words":"t-2"}'
check "scope keys are known keys, so no unknown-key warning (#955)" no "$out" "ACCESS_TOKENS_"
out="$(parse write absent '"DONATION": 0')"
check "absent scope keys are fine (#955)" has "$out" "rc=0 tokens={}"
out="$(parse write str '"ACCESS_TOKENS_UPDATE": "bench"')"
check "a config write refuses ACCESS_TOKENS_UPDATE as a string (#955)" has "$out" "ACCESS_TOKENS_UPDATE in $TMP/str.json must be a JSON array of ACCESS_TOKENS names"
check "a refused scope list does not parse on a write (#955)" no "$out" "rc=0"
out="$(parse write num '"ACCESS_TOKENS_UPDATE": [1]')"
check "a config write refuses a non-string name (#955)" has "$out" "must be a JSON array of ACCESS_TOKENS names"
out="$(parse write off '"ACCESS_TOKENS_UPDATE": false, "ACCESS_TOKENS_RESTART": false')"
check "a config write refuses false and names both keys (#955)" has "$out" "ACCESS_TOKENS_UPDATE,ACCESS_TOKENS_RESTART in $TMP/off.json must be a JSON array"
out="$(parse write nul '"ACCESS_TOKENS_UPDATE": null')"
check "ACCESS_TOKENS_UPDATE null is the same as absent (#955)" has "$out" "rc=0"
out="$(parse write obj '"ACCESS_TOKENS_RESTART": {"bench": true}')"
check "a config write refuses ACCESS_TOKENS_RESTART as an object (#955)" has "$out" "ACCESS_TOKENS_RESTART in $TMP/obj.json must be a JSON array"
out="$(parse run legacy '"ACCESS_TOKENS": {"bench": "bench-tok-1"}, "ACCESS_TOKENS_RESTART": false')"
check "a deployed false grant still parses on the msr-apply start path (#955)" has "$out" "rc=0"
check "the start path warns that the grant is held by no named token (#955)" has "$out" "ACCESS_TOKENS_RESTART in $TMP/legacy.json is not a JSON array of ACCESS_TOKENS names, so no named token holds that grant"
body="$(sed -n '/^msr_apply() {/,/^}/p' "$SCRIPT")"
check "msr_apply parses with the tolerant call the start-path case uses (#955)" has "$body" "RIGFORGE_TOLERATE_DONATION_TOR=1 parse_config >/dev/null"
check "msr_apply never asks for the strict config-write check (#955)" no "$body" "RIGFORGE_CONFIG_WRITE"
check "msr-apply is dispatched without the strict check (#955)" has "$(grep -n 'msr-apply) msr_apply ;;' "$SCRIPT")" "msr-apply) msr_apply ;;"
check "setup asks for the strict check (#955)" has "$(cat "$SCRIPT")" 'RIGFORGE_CONFIG_WRITE=1 main "$@"'
check "apply asks for the strict check (#955)" has "$(cat "$SCRIPT")" 'RIGFORGE_CONFIG_WRITE=1 apply "$@"'
exit "$FAILS"
