#!/usr/bin/env bash
set -euo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
INV="$ROOT/tests/suite-inventory.py"
TREE="$WORK/tree"
fail() {
    printf 'FAIL: %s\n' "$1" >&2
    exit 1
}

mkdir -p "$TREE/tests" "$TREE/docs/dev"
cat >"$TREE/Makefile" <<'MAKEFILE'
test-suite:
	bash tests/run.sh
	bash tests/test-a.sh
	bash tests/test-suite-inventory.sh
MAKEFILE
cat >"$TREE/tests/run.sh" <<'RUNSH'
echo "== first section =="
source "$ROOT/tests/frag-headed.sh"
ok "parent after headed return"
echo "== linux $HOST_OS deployment =="
source "$ROOT/tests/frag-bare.sh"
ok "parent after bare return"
bash "$ROOT/tests/test-chained.sh" "$SCRIPT"
RUNSH
cat >"$TREE/tests/frag-headed.sh" <<'FRAG'
echo "== headed fragment =="
touch "$FRAG_SENTINEL"
assert_eq "headed one" a a
assert_eq "headed two" a a
FRAG
cat >"$TREE/tests/frag-bare.sh" <<'FRAG'
touch "$FRAG_SENTINEL"
assert_eq "bare fragment check $n" a a
FRAG
cat >"$TREE/tests/test-a.sh" <<'SUITE'
printf '  ok   one\n  ok   two\n'
SUITE
cat >"$TREE/tests/test-chained.sh" <<'SUITE'
printf 'chained: 2 passed\n'
SUITE
cat >"$TREE/tests/test-suite-inventory.sh" <<'SUITE'
[ -s "$SUITE_INVENTORY_FILE" ] || exit 1
printf 'selftest: 5 passed\n'
SUITE
printf 'OLD\n' >"$TREE/docs/dev/suite-inventory.tsv"
tick=$'\033[1;32m✓\033[0m'
{
    printf '2026-01-01T00:00:00.1Z preamble line\n'
    printf '2026-01-01T00:00:00.2Z == first section ==\n'
    printf '2026-01-01T00:00:00.3Z   %s headed one\n' "$tick"
    printf '2026-01-01T00:00:00.4Z   %s headed two\n' "$tick"
    printf '2026-01-01T00:00:00.5Z   %s parent after headed return\n' "$tick"
    printf '2026-01-01T00:00:00.6Z == linux Debian deployment ==\n'
    printf '2026-01-01T00:00:00.7Z   %s bare fragment check 1\n' "$tick"
    printf '2026-01-01T00:00:00.8Z   %s bare fragment check 2\n' "$tick"
    printf '2026-01-01T00:00:00.9Z   %s parent after bare return\n' "$tick"
    printf '2026-01-01T00:00:01.0Z rigforge tests: \033[1;32m5 passed\033[0m, 0 failed\n'
    printf '2026-01-01T00:00:01.1Z   %s a later suite tick\n' "$tick"
} >"$WORK/stream.txt"

generate() {
    env -u SUITE_INVENTORY_FILE FRAG_SENTINEL="$WORK/sentinel" SUITE_INVENTORY_ROOT="$TREE" python3 -I -B "$INV" --generate "$1" 2>&1
}

before=$(cksum <"$TREE/docs/dev/suite-inventory.tsv")
rc=0
generate "$WORK/missing.txt" >"$WORK/out" || rc=$?
[ "$rc" -ne 0 ] || fail "a missing suite output was accepted"
[ "$(cksum <"$TREE/docs/dev/suite-inventory.tsv")" = "$before" ] || fail "a missing suite output changed the inventory"
printf 'unfinished\n' >"$WORK/unfinished.txt"
rc=0
generate "$WORK/unfinished.txt" >"$WORK/out" || rc=$?
[ "$rc" -ne 0 ] || fail "an unfinished suite output was accepted"
[ "$(cksum <"$TREE/docs/dev/suite-inventory.tsv")" = "$before" ] || fail "an unfinished suite output changed the inventory"
printf 'PASS: a failed regeneration leaves the committed bytes alone\n'

generate "$WORK/stream.txt" >"$WORK/out" || fail "regeneration failed: $(cat "$WORK/out")"
[ ! -e "$WORK/sentinel" ] || fail "regeneration launched a sourced fragment on its own"
printf 'PASS: regeneration never launches a sourced fragment by itself\n'
for leftover in "$TREE"/docs/dev/.suite-inventory-*; do
    [ ! -e "$leftover" ] || fail "regeneration left a temporary file"
done

row() { awk -F'\t' -v k="$1" -v u="$2" '$1 == k && $2 == u { print $5 "/" $6 }' "$TREE/docs/dev/suite-inventory.tsv"; }
want() { [ "$(row "$1" "$2")" = "$3" ] || fail "$1 $2: expected $3, got [$(row "$1" "$2")]"; }
want section 'first section' 1/-
want sourced tests/frag-headed.sh 2/-
want section 'linux $HOST_OS deployment' 1/-
want sourced tests/frag-bare.sh 2/-
want chained tests/test-chained.sh -/2
want make tests/test-a.sh -/2
want make tests/test-suite-inventory.sh -/5
printf 'PASS: every unit carries its own count, across a source return, an expanded header, indented ok lines and a log prefix\n'

printf 'suite inventory generation selftest: all checks passed\n'
