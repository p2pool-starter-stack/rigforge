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
    local f="$TMP/$1.json"
    printf '{ "pools": [{"url": "h:3333"}], %s }' "$2" >"$f"
    (
        source "$SCRIPT"
        CONFIG_JSON="$f" SCRIPT_DIR="$ROOT"
        set +e
        parse_config 2>&1
        echo "rc=$?"
    )
}
out="$(parse ok '"ACCESS_TOKENS": {"bench": "bench-tok-1"}, "ACCESS_TOKENS_UPDATE": ["bench", "ghost"], "ACCESS_TOKENS_RESTART": []')"
check "scope name lists parse (#955)" has "$out" "rc=0"
check "scope keys are known keys, so no unknown-key warning (#955)" no "$out" "ACCESS_TOKENS_"
out="$(parse absent '"DONATION": 0')"
check "absent scope keys are fine (#955)" has "$out" "rc=0"
out="$(parse str '"ACCESS_TOKENS_UPDATE": "bench"')"
check "ACCESS_TOKENS_UPDATE as a string is refused (#955)" has "$out" "ACCESS_TOKENS_UPDATE in $TMP/str.json must be a JSON array of ACCESS_TOKENS names"
out="$(parse num '"ACCESS_TOKENS_UPDATE": [1]')"
check "ACCESS_TOKENS_UPDATE with a non-string name is refused (#955)" has "$out" "must be a JSON array of ACCESS_TOKENS names"
check "a refused scope list does not parse (#955)" no "$out" "rc=0"
out="$(parse off '"ACCESS_TOKENS_UPDATE": false')"
check "ACCESS_TOKENS_UPDATE false is refused (#955)" has "$out" "must be a JSON array of ACCESS_TOKENS names"
out="$(parse nul '"ACCESS_TOKENS_UPDATE": null')"
check "ACCESS_TOKENS_UPDATE null is the same as absent (#955)" has "$out" "rc=0"
out="$(parse obj '"ACCESS_TOKENS_RESTART": {"bench": true}')"
check "ACCESS_TOKENS_RESTART as an object is refused (#955)" has "$out" "ACCESS_TOKENS_RESTART in $TMP/obj.json must be a JSON array"
exit "$FAILS"
