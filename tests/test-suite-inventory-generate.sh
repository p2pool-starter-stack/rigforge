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

mkdir -p "$TREE/tests" "$TREE/docs/dev" "$WORK/external"
cat >"$TREE/Makefile" <<'MAKEFILE'
test-suite:
	bash tests/run.sh
	bash tests/test-a.sh
	bash tests/test-slow.sh
	bash tests/test-suite-inventory.sh
MAKEFILE
cat >"$TREE/tests/run.sh" <<'RUNSH'
echo "== first section =="
source "$ROOT/tests/frag-headed.sh"
ok "parent after headed return"
echo "== linux $HOST_OS deployment =="
source "$ROOT/tests/frag-bare.sh"
ok "parent after bare return"
bash "$ROOT/tests/test-chained.sh" "$SCRIPT" "$ROOT/tests/feed.json"
echo "== third Bearer section =="
ok "third section check"
RUNSH
cat >"$TREE/tests/frag-headed.sh" <<'FRAG'
echo "== headed fragment =="
touch "$FRAG_SENTINEL"
assert_eq "headed one" a a
assert_eq "$label" a a
FRAG
cat >"$TREE/tests/frag-bare.sh" <<'FRAG'
touch "$FRAG_SENTINEL"
assert_eq "bare fragment check $n" a a
FRAG
printf '{}\n' >"$TREE/tests/feed.json"
cat >"$TREE/tests/test-a.sh" <<'SUITE'
printf 'written\n' >"${RIGFORGE_STATE:-$HOME}/config.json"
printf '  ok   one\n  ok   two\n'
SUITE
cat >"$TREE/tests/test-chained.sh" <<'SUITE'
[ -f "$2" ] || exit 1
printf 'written\n' >"${RIGFORGE_REVISION_KEY:-$PWD/revision-key}"
printf 'written\n' >"${RIGFORGE_STATE:-$HOME}/config.json"
printf '  ok   one\n  ok   two\nchained suite: PASS\n'
SUITE
cat >"$TREE/tests/test-slow.sh" <<'SUITE'
sleep 300 &
printf '%s %s\n' "$$" "$!" >"$FIXTURE_PIDFILE.tmp"
mv "$FIXTURE_PIDFILE.tmp" "$FIXTURE_PIDFILE"
sleep 60
SUITE
cat >"$TREE/tests/test-suite-inventory.sh" <<'SUITE'
[ -s "$SUITE_INVENTORY_FILE" ] || exit 1
printf 'selftest: 5 passed\n'
SUITE
printf 'OLD\n' >"$TREE/docs/dev/suite-inventory.tsv"
printf 'caller config\n' >"$WORK/external/config.json"
tick=$'\033[1;32m\u2713\033[0m'
stream() {
    printf '2026-01-01T00:00:00.1Z preamble line\n'
    printf '2026-01-01T00:00:00.2Z == first section ==\n'
    printf '2026-01-01T00:00:00.2Z == headed fragment ==\n'
    printf '2026-01-01T00:00:00.3Z   %s a fully dynamic label\n' "$tick"
    printf '2026-01-01T00:00:00.4Z   %s headed one\n' "$tick"
    printf '2026-01-01T00:00:00.5Z   %s parent after headed return\n' "$tick"
    printf '2026-01-01T00:00:00.6Z == linux Debian deployment ==\n'
    printf '2026-01-01T00:00:00.7Z   %s bare fragment check 1\n' "$tick"
    printf '2026-01-01T00:00:00.8Z   %s bare fragment check 2\n' "$tick"
    printf '2026-01-01T00:00:00.9Z   %s parent after bare return\n' "$tick"
    printf '2026-01-01T00:00:00.9Z == third *** section ==\n'
    printf '2026-01-01T00:00:00.9Z   %s third section check\n' "$tick"
    printf '2026-01-01T00:00:01.0Z rigforge tests: \033[1;32m%s passed\033[0m, %s failed\n' "$1" "$2"
    printf '2026-01-01T00:00:01.1Z   %s a later suite tick\n' "$tick"
}
stream 7 0 >"$WORK/stream.txt"
stream 6 1 >"$WORK/failed.txt"
stream 6 0 | grep -v 'third' >"$WORK/partial.txt"
sed 's/== third \*\*\* section ==/== *** section ==/' "$WORK/stream.txt" >"$WORK/ambiguous.txt"
stream 9 0 >"$WORK/short.txt"
sed $'s/\033/^[/g' "$WORK/stream.txt" >"$WORK/caret.txt"

generate() {
    env -u SUITE_INVENTORY_FILE RIGFORGE_STATE="$WORK/external" FIXTURE_PIDFILE="$WORK/slow.pid" SUITE_INVENTORY_TIMEOUT=3 \
        FRAG_SENTINEL="$WORK/sentinel" SUITE_INVENTORY_ROOT="$TREE" python3 -I -B "$INV" --generate "$1" 2>&1
}

before=$(cksum <"$TREE/docs/dev/suite-inventory.tsv")
for bad in missing failed partial ambiguous short; do
    rc=0
    generate "$WORK/$bad.txt" >"$WORK/out" || rc=$?
    [ "$rc" -ne 0 ] || fail "a $bad suite output was accepted"
    [ "$(cksum <"$TREE/docs/dev/suite-inventory.tsv")" = "$before" ] || fail "a $bad suite output changed the inventory"
    cp "$WORK/out" "$WORK/out.$bad"
done
grep -q 'never reached 1 section' "$WORK/out.partial" || fail "the partial output was not named: $(cat "$WORK/out.partial")"
grep -q 'matches 2 units' "$WORK/out.ambiguous" || fail "the ambiguous masked header was not named: $(cat "$WORK/out.ambiguous")"
grep -q '7 tick lines for 9 passes' "$WORK/out.short" || fail "the short output was not named: $(cat "$WORK/out.short")"
printf 'PASS: a missing, failed, partial, ambiguous or short suite output leaves the committed bytes alone\n'

(cd "$TREE" && find . -type f | sort) >"$WORK/files.before"
generate "$WORK/stream.txt" >"$WORK/out" || fail "regeneration failed: $(cat "$WORK/out")"
[ ! -e "$WORK/sentinel" ] || fail "regeneration launched a sourced fragment on its own"
printf 'PASS: regeneration never launches a sourced fragment by itself\n'

[ "$(cat "$WORK/external/config.json")" = 'caller config' ] || fail "a measured suite wrote into the caller's state folder"
(cd "$TREE" && find . -type f | sort) >"$WORK/files.after"
cmp -s "$WORK/files.before" "$WORK/files.after" || fail "a measured suite wrote into the checkout: $(diff "$WORK/files.before" "$WORK/files.after")"
printf 'PASS: measured suites write neither the caller state folder nor the checkout\n'

read -r shell_pid child_pid <"$WORK/slow.pid"
for pid in "$shell_pid" "$child_pid"; do
    ! kill -0 "$pid" 2>/dev/null || fail "the timed-out suite's process $pid is still running"
done
grep -q 'test-slow.sh timed out' "$WORK/out" || fail "the timeout was not reported"
printf 'PASS: a timed-out suite and its background child are killed\n'

row() { awk -F'\t' -v k="$1" -v u="$2" '$1 == k && $2 == u { print $5 "/" $6 }' "$TREE/docs/dev/suite-inventory.tsv"; }
want() { [ "$(row "$1" "$2")" = "$3" ] || fail "$1 $2: expected $3, got [$(row "$1" "$2")]"; }
want section 'first section' 1/-
want sourced tests/frag-headed.sh 2/-
want section 'linux $HOST_OS deployment' 1/-
want sourced tests/frag-bare.sh 2/-
want section 'third Bearer section' 1/-
want chained tests/test-chained.sh -/2
want make tests/test-a.sh -/2
want make tests/test-slow.sh -/-
want make tests/test-suite-inventory.sh -/5
printf 'PASS: every unit carries its own count across a sourced header, a source return, an expanded and a masked header, a fixture argument, a result footer and indented ok lines\n'

cp "$TREE/docs/dev/suite-inventory.tsv" "$WORK/generated.tsv"
generate "$WORK/caret.txt" >"$WORK/out" || fail "a caret-escaped log was refused: $(cat "$WORK/out")"
cmp -s "$WORK/generated.tsv" "$TREE/docs/dev/suite-inventory.tsv" || fail "a caret-escaped log gave other counts than the raw output"
printf 'PASS: a gh run view log with caret escapes gives the same inventory as the raw output\n'

rm -f "$WORK/slow.pid"
before=$(cksum <"$TREE/docs/dev/suite-inventory.tsv")
env -u SUITE_INVENTORY_FILE RIGFORGE_STATE="$WORK/external" FIXTURE_PIDFILE="$WORK/slow.pid" SUITE_INVENTORY_TIMEOUT=60 \
    FRAG_SENTINEL="$WORK/sentinel" SUITE_INVENTORY_ROOT="$TREE" \
    python3 -I -c 'import os, signal, sys; signal.signal(signal.SIGINT, signal.SIG_DFL); os.execvp(sys.argv[1], sys.argv[1:])' \
    python3 -I -B "$INV" --generate "$WORK/stream.txt" >"$WORK/out" 2>&1 &
generator=$!
for _ in $(seq 100); do
    [ -s "$WORK/slow.pid" ] && break
    sleep 0.1
done
[ -s "$WORK/slow.pid" ] || fail "the slow suite never started"
kill -INT "$generator"
rc=0
wait "$generator" || rc=$?
[ "$rc" -ne 0 ] || fail "an interrupted regeneration exited 0"
read -r shell_pid child_pid <"$WORK/slow.pid"
for pid in "$shell_pid" "$child_pid"; do
    ! kill -0 "$pid" 2>/dev/null || fail "process $pid of the interrupted suite is still running"
done
[ "$(cksum <"$TREE/docs/dev/suite-inventory.tsv")" = "$before" ] || fail "an interrupted regeneration changed the inventory"
printf 'PASS: an interrupted regeneration kills the measured suite and its child and keeps the committed bytes\n'

printf 'suite inventory generation selftest: all checks passed\n'
