#!/usr/bin/env bash
# shellcheck disable=SC1090,SC2034
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
SANDBOX="$WORK/sandbox"
mkdir -p "$SANDBOX"
SCRIPT="$ROOT/rigforge.sh"
STUBS="$SANDBOX/stubs"
export RIGFORGE_CONTROL_LOCK="$SANDBOX/control.lock" RIGFORGE_REVISION_KEY="$SANDBOX/revision-key"
RIGFORGE_CONTROL_PROCESSING="$SANDBOX/control-processing" RIGFORGE_CONTROL_UPGRADE_STATE="$SANDBOX/upgrade-state"
mkdir -m 700 "$RIGFORGE_CONTROL_PROCESSING" "$RIGFORGE_CONTROL_UPGRADE_STATE"
export RIGFORGE_CONTROL_PROCESSING RIGFORGE_CONTROL_UPGRADE_STATE

PASS=0
FAIL=0
ok() {
    PASS=$((PASS + 1))
    printf '  ok   %s\n' "$1"
}
bad() {
    FAIL=$((FAIL + 1))
    printf '  FAIL %s: %s\n' "$1" "$2"
}
assert_eq() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "expected [$3], got [$2]"; fi; }
assert_rc() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "expected rc $3, got [$2]"; fi; }

summary() {
    printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
    [ "$FAIL" -eq 0 ]
}

awk '/^make_stubs\(\) \{/{p=1} p{print} p&&/^\}$/{exit}' "$ROOT/tests/run.sh" >"$WORK/stubs.sh"
if [ ! -s "$WORK/stubs.sh" ]; then
    bad "stub factory extracted from run.sh" "make_stubs block not found"
    summary
    exit 1
fi
ok "stub factory extracted from run.sh"
. "$WORK/stubs.sh"
make_stubs "$STUBS"
source "$ROOT/tests/parse-cache.sh"
PCDIR="$_PC_DIR"
pcn() {
    if [ -f "$PCDIR/$1" ]; then
        wc -c <"$PCDIR/$1"
    else
        printf '0'
    fi
}
delta() { printf '%s' "$(($(pcn "$1") - $2))"; }

mkcfg() {
    printf '%s\n' "$2" >"$WORK/$1.json"
    printf '%s' "$WORK/$1.json"
}
POOL='"pools": [{"url": "h:3333"}]'

printf '== cache is inert: disabled mode parses every call ==\n'
c="$(mkcfg inert "{ $POOL }")"
calls0="$(pcn calls)"
parses0="$(pcn parses)"
hits0="$(pcn hits)"
RIGFORGE_PARSE_CACHE=0 parse_and_print "$c" "$ROOT" POOLS_JSON >/dev/null
RIGFORGE_PARSE_CACHE=0 parse_and_print "$c" "$ROOT" POOLS_JSON >/dev/null
assert_eq "two calls" "$(delta calls "$calls0")" "2"
assert_eq "two parses without the cache" "$(delta parses "$parses0")" "2"
assert_eq "no hits without the cache" "$(delta hits "$hits0")" "0"

printf '== reuse: independent reads of one immutable fixture parse once ==\n'
c="$(mkcfg pool "{ $POOL }")"
v1="$(RIGFORGE_PARSE_CACHE=0 parse_and_print "$c" "$ROOT" POOLS_JSON)"
calls0="$(pcn calls)"
parses0="$(pcn parses)"
hits0="$(pcn hits)"
v2="$(parse_and_print "$c" "$ROOT" POOLS_JSON)"
v3="$(parse_and_print "$c" "$ROOT" POOLS_JSON)"
v4="$(parse_and_print "$c" "$ROOT" POOLS_JSON)"
assert_eq "cached read equals the uncached read" "$v3" "$v1"
assert_eq "second cached read equals the first" "$v4" "$v2"
assert_eq "the pool url survives" "$(printf '%s' "$v3" | jq -r '.[0].url')" "h:3333"
assert_eq "three cached calls" "$(delta calls "$calls0")" "3"
assert_eq "one parse served three reads" "$(delta parses "$parses0")" "1"
assert_eq "two hits" "$(delta hits "$hits0")" "2"
r1rc=0
parse_rc "$c" "$ROOT" || r1rc=$?
r2rc=0
parse_rc "$c" "$ROOT" || r2rc=$?
assert_rc "valid config rc 0" "$r1rc" "0"
assert_rc "cached valid rc still 0" "$r2rc" "0"
assert_eq "rc-only reads count as calls" "$(delta calls "$calls0")" "5"
assert_eq "second rc read was served" "$(delta hits "$hits0")" "3"

printf '== the key is fixture content, not the file name ==\n'
ckjson="{ $POOL, \"uid\": \"pc-ck\" }"
ck1="$(mkcfg ck1 "$ckjson")"
ck2="$(mkcfg ck2 "$ckjson")"
parses0="$(pcn parses)"
hits0="$(pcn hits)"
w1="$(parse_and_print "$ck1" "$ROOT" POOLS_JSON)"
w2="$(parse_and_print "$ck2" "$ROOT" POOLS_JSON)"
assert_eq "identical bytes under a new name reuse the parse" "$(delta hits "$hits0")" "1"
assert_eq "one parse served both names" "$(delta parses "$parses0")" "1"
assert_eq "the reused read matches the fresh one" "$w2" "$w1"

printf '== negative cases are never served from the cache ==\n'
cbad="$(mkcfg bad '{"pools": [{"url":"noport"}]}')"
calls0="$(pcn calls)"
parses0="$(pcn parses)"
hits0="$(pcn hits)"
rcbad=0
parse_rc "$cbad" "$ROOT" || rcbad=$?
assert_rc "invalid url rejected, first read" "$rcbad" "1"
rcbad=0
parse_rc "$cbad" "$ROOT" || rcbad=$?
assert_rc "invalid url rejected, second read" "$rcbad" "1"
assert_eq "both invalid reads parsed" "$(delta parses "$parses0")" "2"
assert_eq "invalid reads never hit" "$(delta hits "$hits0")" "0"
o1="$(parse_fails "$cbad")"
o2="$(parse_fails "$cbad")"
case "$o1" in *port*) ok "rejection text survives the capture" ;; *) bad "rejection text survives the capture" "got [$o1]" ;; esac
assert_eq "parse_fails output is stable across reads" "$o2" "$o1"
assert_eq "both failing parse_fails reads parsed" "$(delta parses "$parses0")" "4"
assert_eq "failing parse_fails reads never hit" "$(delta hits "$hits0")" "0"

printf '== a poisoned fixture still fails with the cache on (negative control) ==\n'
poison="$(mkcfg poison "{ $POOL }")"
rcp=0
parse_rc "$poison" "$ROOT" || rcp=$?
assert_rc "fixture accepted before poisoning" "$rcp" "0"
printf '%s\n' '{"pools": [{"url":"bad host:3333"}]}' >"$poison"
rcp=0
parse_rc "$poison" "$ROOT" || rcp=$?
assert_rc "poisoned fixture rejected with the cache on" "$rcp" "1"
RIGFORGE_PARSE_CACHE=0 parse_rc "$poison" "$ROOT"
rcu=$?
assert_rc "poisoned fixture rejected without the cache" "$rcu" "1"

printf '== a mutated fixture forces a fresh parse ==\n'
c="$(mkcfg mutate "{ $POOL, \"uid\": \"pc-mut\" }")"
parses0="$(pcn parses)"
hits0="$(pcn hits)"
u1="$(parse_and_print "$c" "$ROOT" POOLS_JSON | jq -r '.[0].url')"
c="$(mkcfg mutate '{ "pools": [{"url":"g:4444"}] }')"
u2="$(parse_and_print "$c" "$ROOT" POOLS_JSON | jq -r '.[0].url')"
assert_eq "first read of the fixture" "$u1" "h:3333"
assert_eq "mutated fixture is reparsed, not served" "$u2" "g:4444"
assert_eq "mutation forced one fresh parse" "$(delta parses "$parses0")" "2"
assert_eq "mutation produced no hit" "$(delta hits "$hits0")" "0"

printf '== a mutated script or sourced util forces a fresh parse ==\n'
mkdir -p "$WORK/tree"
cp "$ROOT/rigforge.sh" "$WORK/tree/rigforge.sh"
cp -R "$ROOT/util" "$WORK/tree/util"
printf ': \n' >>"$WORK/tree/rigforge.sh"
SCRIPT="$WORK/tree/rigforge.sh"
parses0="$(pcn parses)"
a1="$(parse_and_print "$c" "$ROOT" POOLS_JSON)"
assert_eq "the fresh parse yields the pool fixture" "$(printf '%s' "$a1" | jq -r '.[0].url')" "g:4444"
assert_eq "script copy parsed once" "$(delta parses "$parses0")" "1"
printf ': \n' >>"$WORK/tree/rigforge.sh"
a2="$(parse_and_print "$c" "$ROOT" POOLS_JSON)"
assert_eq "script mutation forces a fresh parse" "$(delta parses "$parses0")" "2"
assert_eq "the no-op mutation keeps the same result" "$a2" "$a1"
printf ': \n' >>"$WORK/tree/util/randomx.sh"
a3="$(parse_and_print "$c" "$ROOT" POOLS_JSON)"
assert_eq "sourced util mutation forces a fresh parse" "$(delta parses "$parses0")" "3"
assert_eq "the util no-op keeps the same result" "$a3" "$a1"
SCRIPT="$ROOT/rigforge.sh"

printf '== the key covers the environment the parse sees ==\n'
parses0="$(pcn parses)"
hits0="$(pcn hits)"
export PCX_PROBE=1
e1="$(parse_and_print "$c" "$ROOT" POOLS_JSON)"
assert_eq "new environment variable forces a fresh parse" "$(delta parses "$parses0")" "1"
export PCX_PROBE=2
e2="$(parse_and_print "$c" "$ROOT" POOLS_JSON)"
assert_eq "changed environment value forces a fresh parse" "$(delta parses "$parses0")" "2"
export PCX_PROBE=1
e3="$(parse_and_print "$c" "$ROOT" POOLS_JSON)"
assert_eq "restored environment value was served" "$(delta hits "$hits0")" "1"
assert_eq "restored environment returns the same value" "$e3" "$e1"
unset PCX_PROBE
e4="$(parse_and_print "$c" "$ROOT" POOLS_JSON)"
assert_eq "cleared environment parses to the same value" "$(printf '%s' "$e4" | jq -r '.[0].url')" "g:4444"

printf '== a stored entry is authoritative, so the key is the whole defense ==\n'
cg="$(mkcfg guard "{ $POOL, \"uid\": \"pc-guard\" }")"
parses0="$(pcn parses)"
g1="$(parse_and_print "$cg" "$ROOT" POOLS_JSON)"
assert_eq "the guard fixture parsed once" "$(delta parses "$parses0")" "1"
_k=''
_pc_key _k print POOLS_JSON "$cg" "$ROOT"
printf 'POISONED' >"$PCDIR/$_k"
served="$(parse_and_print "$cg" "$ROOT" POOLS_JSON)"
assert_eq "a stored entry is served for a matching key" "$served" "POISONED"
printf '%s\n' '{ "pools": [{"url":"fresh:3333"}] }' >"$cg"
g2="$(parse_and_print "$cg" "$ROOT" POOLS_JSON)"
assert_eq "the poisoned entry cannot survive a fixture mutation" "$(printf '%s' "$g2" | jq -r '.[0].url')" "fresh:3333"
assert_eq "the mutation reparsed past the poisoned entry" "$(delta parses "$parses0")" "2"
assert_eq "after mutation the cached read matches the uncached read" "$(printf '%s' "$g2" | jq -r '.[0].url')" "$(RIGFORGE_PARSE_CACHE=0 parse_and_print "$cg" "$ROOT" POOLS_JSON | jq -r '.[0].url')"
unset _k

printf '== positive captured-output reads reuse too ==\n'
parses0="$(pcn parses)"
hits0="$(pcn hits)"
t1="$(ats_fails "$cg")"
t2="$(ats_fails "$cg")"
assert_eq "successful captured output is stable" "$t2" "$t1"
assert_eq "one parse served both captured reads" "$(delta parses "$parses0")" "1"
assert_eq "second captured read was served" "$(delta hits "$hits0")" "1"

printf '== the counters summarize without a re-parse ==\n'
calls0="$(pcn calls)"
pc_out="$(pc_summary)"
assert_eq "pc_summary adds no parse calls" "$(pcn calls)" "$calls0"
case "$pc_out" in
"parse-cache: calls="*"hits="*"parses="*) ok "pc_summary reports labeled counters" ;;
*) bad "pc_summary reports labeled counters" "got [$pc_out]" ;;
esac

printf '== the cache lives only in the run sandbox ==\n'
case "$PCDIR" in
"$SANDBOX"/parse-cache) ok "entries live under the run sandbox" ;;
*) bad "entries live under the run sandbox" "got [$PCDIR]" ;;
esac
if [ -n "$(find "$ROOT" -maxdepth 3 -type d -name 'parse-cache' 2>/dev/null)" ]; then
    bad "nothing parse-cache-related under the tree" "a parse-cache directory was found in $ROOT"
else
    ok "nothing parse-cache-related under the tree"
fi

summary
