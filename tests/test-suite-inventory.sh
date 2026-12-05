#!/usr/bin/env bash
set -euo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
INV="$ROOT/tests/suite-inventory.py"
fail() {
    printf 'FAIL: %s\n' "$1" >&2
    exit 1
}

fresh_tree() {
    rm -rf "$WORK/tree"
    mkdir -p "$WORK/tree/tests" "$WORK/tree/docs/dev"
    for f in "$ROOT"/tests/*; do
        [ -f "$f" ] && ln -s "$f" "$WORK/tree/tests/$(basename "$f")"
    done
    rm "$WORK/tree/tests/run.sh"
    cp "$ROOT/tests/run.sh" "$WORK/tree/tests/run.sh"
    cp "$ROOT/Makefile" "$WORK/tree/Makefile"
    for entry in "$ROOT"/*; do
        [ -e "$WORK/tree/$(basename "$entry")" ] || ln -s "$entry" "$WORK/tree/$(basename "$entry")"
    done
    cp "${SUITE_INVENTORY_FILE:-$ROOT/docs/dev/suite-inventory.tsv}" "$WORK/tree/docs/dev/suite-inventory.tsv"
}

recipe_pick() {
    awk -v mode="$1" '
        /^test-suite:/ { t = 1; next }
        t && /^\t#/ { next }
        t && /^\t/ {
            n++
            last = $0
            if ($0 ~ /tests\/run\.sh$/) {
                if (run == "") run = $0
            } else {
                suite = $0
                if (first == "" && $0 ~ /^\tbash tests\//) first = $0
            }
            next
        }
        t && NF && !/^#/ { exit }
        END {
            if (mode == "run") print run
            if (mode == "first-suite") print first
            if (mode == "last-suite") print suite
            if (mode == "last") print last
            if (mode == "count") print n + 0
        }' "$ROOT/Makefile"
}

PROFILE_LINE=$(recipe_pick run)
MAKE_LINE=$(recipe_pick first-suite)
LAST_SUITE_LINE=$(recipe_pick last-suite)
LAST_LINE=$(recipe_pick last)
RECIPE_COUNT=$(recipe_pick count)
MAKE_SUITE=${MAKE_LINE##* }
SOURCED_LINE=$(grep -m1 -E '^source "\$ROOT/tests/[A-Za-z0-9_.-]+\.sh"$' "$ROOT/tests/run.sh" || true)
SOURCED_SUITE=${SOURCED_LINE#source \"\$ROOT/}
SOURCED_SUITE=${SOURCED_SUITE%\"}
FIRST_HEADER=$(grep -m1 -E '^echo "== .* =="$' "$ROOT/tests/run.sh" || true)
[ -n "$PROFILE_LINE" ] || fail "no tests/run.sh line in the make test-suite recipe"
[ -n "$MAKE_LINE" ] || fail "no 'bash tests/...' suite line in the make test-suite recipe"
[ -n "$SOURCED_LINE" ] || fail "no plain 'source \"\$ROOT/tests/...\"' line in tests/run.sh"
[ -n "$FIRST_HEADER" ] || fail "no section header in tests/run.sh"

insert_after() {
    grep -qxF -- "$2" "$1" || fail "no line [$2] in $1"
    A="$2" B="$3" awk '{ print } $0 == ENVIRON["A"] { print ENVIRON["B"] }' "$1" >"$1.new"
    mv "$1.new" "$1"
}

replace_line() {
    grep -qxF -- "$2" "$1" || fail "no line [$2] in $1"
    A="$2" B="$3" awk '$0 == ENVIRON["A"] { print ENVIRON["B"]; next } { print }' "$1" >"$1.new"
    mv "$1.new" "$1"
}

drop_line() {
    grep -qxF -- "$2" "$1" || fail "no line [$2] in $1"
    grep -vxF -- "$2" "$1" >"$1.new" || true
    mv "$1.new" "$1"
}

rule_line() { grep '^test-suite:' "$WORK/tree/Makefile"; }

check_tree() { env -u SUITE_INVENTORY_FILE SUITE_INVENTORY_ROOT="$WORK/tree" python3 -I -B "$INV" --check 2>&1; }

expect_red() {
    local name="$1" want="$2" out rc=0
    out=$(check_tree) || rc=$?
    [ "$rc" -ne 0 ] || fail "$name: the check passed"
    case "$out" in *"$want"*) ;; *) fail "$name: the output does not mention [$want]: $out" ;; esac
    printf 'PASS: %s\n' "$name"
}

expect_green() {
    check_tree >/dev/null || fail "$1: $(check_tree)"
    printf 'PASS: %s\n' "$1"
}

env SUITE_INVENTORY_ROOT="$ROOT" python3 -I -B "$INV" --check >/dev/null 2>&1 ||
    fail "the committed inventory does not match this checkout: $(env SUITE_INVENTORY_ROOT="$ROOT" python3 -I -B "$INV" --check 2>&1)"
printf 'PASS: the committed inventory matches the run.sh and Makefile calls of this checkout\n'

fresh_tree
MAKEFLAGS=' -j2 -- RIGFORGE_SUITE_PROFILE=1' MAKELEVEL=1 RIGFORGE_SUITE_PROFILE=1 check_tree >/dev/null ||
    fail "settings inherited from an outer make broke the check: $(MAKEFLAGS=' -j2 -- RIGFORGE_SUITE_PROFILE=1' MAKELEVEL=1 check_tree)"
printf 'PASS: settings inherited from an outer make do not change the check\n'

fresh_tree
insert_after "$WORK/tree/Makefile" "$LAST_LINE" $'\tbash tests/test-inventory-selftest-appended.sh'
printf 'printf "PASS: listed\\n"\n' >"$WORK/tree/tests/test-inventory-selftest-appended.sh"
printf 'make\ttests/test-inventory-selftest-appended.sh\tMakefile\ttest-suite\t-\t-\n' >>"$WORK/tree/docs/dev/suite-inventory.tsv"
expect_green 'a suite appended to the recipe together with its inventory row is accepted'

fresh_tree
printf 'echo "== unit: a section nobody inventoried =="\n' >>"$WORK/tree/tests/run.sh"
expect_red 'a new run.sh section header is refused' 'a section nobody inventoried'

fresh_tree
drop_line "$WORK/tree/tests/run.sh" "$FIRST_HEADER"
expect_red 'a removed run.sh section header is refused' 'stale in docs/dev/suite-inventory.tsv'

fresh_tree
printf 'bash "$ROOT/%s"\n' "$MAKE_SUITE" >>"$WORK/tree/tests/run.sh"
expect_red 'a suite run by both run.sh and make test-suite is refused' "$MAKE_SUITE runs from both"

fresh_tree
printf 'bash "$ROOT/tests/test-not-inventoried.sh"\n' >>"$WORK/tree/tests/run.sh"
expect_red 'a new chained suite call is refused' 'test-not-inventoried.sh'

fresh_tree
printf '%s\n' "$SOURCED_LINE" >>"$WORK/tree/tests/run.sh"
expect_red 'a suite called a second time is refused' "$SOURCED_SUITE is called 2 times"

fresh_tree
drop_line "$WORK/tree/Makefile" "$MAKE_LINE"
expect_red 'a suite dropped from make test-suite is refused' 'stale in docs/dev/suite-inventory.tsv'

fresh_tree
insert_after "$WORK/tree/Makefile" "$MAKE_LINE" $'\tbash tests/test-new-make-suite.sh'
expect_red 'a suite added to make test-suite is refused' 'test-new-make-suite.sh'

fresh_tree
printf '. "${ROOT}/tests/test-new-dot.sh"\n' >>"$WORK/tree/tests/run.sh"
expect_red 'a dot-sourced suite with a braced ROOT is refused' 'test-new-dot.sh'

fresh_tree
printf 'bash -x "$ROOT"/tests/test-new-flag.sh\n' >>"$WORK/tree/tests/run.sh"
expect_red 'a suite run with a shell flag is refused' 'test-new-flag.sh'

fresh_tree
printf '"$ROOT/tests/test-new-direct.sh"\n' >>"$WORK/tree/tests/run.sh"
expect_red 'a suite executed directly is refused' 'test-new-direct.sh'

fresh_tree
printf "printf '== a printed header ==\\\\n' >&2\n" >>"$WORK/tree/tests/run.sh"
expect_red 'a printf section header is refused' 'a printed header'

fresh_tree
printf '# bash "$ROOT/tests/test-commented.sh"\n' >>"$WORK/tree/tests/run.sh"
expect_green 'a commented-out call is ignored'

fresh_tree
insert_after "$WORK/tree/Makefile" "$MAKE_LINE" $'\t$(MAKE) other-target'
expect_red 'an unrecognised test-suite recipe line is refused' 'unrecognised test-suite recipe line'

fresh_tree
insert_after "$WORK/tree/tests/run.sh" "$SOURCED_LINE" "$SOURCED_LINE"
expect_red 'a repeated call in the same section is refused' "$SOURCED_SUITE is called 2 times"

fresh_tree
printf 'bash %s\n' "$MAKE_SUITE" >>"$WORK/tree/tests/run.sh"
expect_red 'a repository-relative call to a make suite is refused' "$MAKE_SUITE runs from both"

fresh_tree
drop_line "$WORK/tree/Makefile" "$PROFILE_LINE"
expect_red 'a test-suite recipe without tests/run.sh is refused' 'runs tests/run.sh 0 times'

fresh_tree
insert_after "$WORK/tree/Makefile" "$PROFILE_LINE" "$PROFILE_LINE"
expect_red 'a test-suite recipe that runs tests/run.sh twice is refused' 'runs tests/run.sh 2 times'

fresh_tree
printf 'bash "%s"\n' "$MAKE_SUITE" >>"$WORK/tree/tests/run.sh"
expect_red 'a quoted repository-relative call to a make suite is refused' "$MAKE_SUITE runs from both"

for filler in '' '# a comment line' $'\t# a recipe comment'; do
    fresh_tree
    insert_after "$WORK/tree/Makefile" "$PROFILE_LINE" "$filler"
    check_tree >/dev/null || fail "a [$filler] line inside the recipe hid later calls: $(check_tree)"
    drop_line "$WORK/tree/Makefile" "$LAST_SUITE_LINE"
    expect_red "a suite dropped after a [$filler] recipe line is refused" 'stale in docs/dev/suite-inventory.tsv'
done
printf 'PASS: blank and comment lines inside the recipe hide no call\n'

for joined in $'\tbash tests/test-new.sh && '"${MAKE_LINE#?}" \
    $'\tbash tests/test-new.sh; '"${MAKE_LINE#?}" \
    $'\tbash tests/run.sh && '"${MAKE_LINE#?}" \
    $'\tX=$$(bash tests/test-new.sh) '"${MAKE_LINE#?}" \
    $'\tBASH_ENV=tests/test-new.sh '"${MAKE_LINE#?}"; do
    fresh_tree
    replace_line "$WORK/tree/Makefile" "$MAKE_LINE" "$joined"
    expect_red "a recipe line with a second command or a foreign setting [${joined#?}] is refused" 'unrecognised test-suite recipe line'
done

fresh_tree
insert_after "$WORK/tree/Makefile" "$LAST_LINE" $'ifdef EXTRA\n\tbash tests/test-new.sh\nendif'
expect_red 'a conditional at the end of the recipe is refused' 'unrecognised test-suite recipe line: ifdef EXTRA'

fresh_tree
insert_after "$WORK/tree/Makefile" "$LAST_LINE" $'\nifeq ($(OS),Darwin)\nmacos-note:\n\t@echo macOS\nendif'
expect_green 'a conditional around another target after the recipe is accepted'

fresh_tree
replace_line "$WORK/tree/Makefile" "$(rule_line)" 'test-suite: extra-suites'
printf '\nextra-suites:\n\tbash tests/test-new.sh\n' >>"$WORK/tree/Makefile"
expect_red 'a prerequisite that runs another suite is refused' 'not in the recipe: bash tests/test-new.sh'

fresh_tree
printf '\ntest-suite:\n\tbash tests/test-new.sh\n' >>"$WORK/tree/Makefile"
expect_red 'a second test-suite rule that overrides the recipe is refused' 'not in the recipe: bash tests/test-new.sh'

fresh_tree
replace_line "$WORK/tree/Makefile" "$(rule_line)" 'test-suite: warm-up'
printf '\nwarm-up:\n\tbash tests/run.sh\n' >>"$WORK/tree/Makefile"
expect_red 'a prerequisite that runs tests/run.sh a second time is refused' \
    "suite-inventory: make -n test-suite runs $((RECIPE_COUNT + 1)) commands, the test-suite recipe lists $RECIPE_COUNT"

fresh_tree
replace_line "$WORK/tree/Makefile" "$(rule_line)" 'test-suite: $(if $(RIGFORGE_SUITE_PROFILE),profile-extra)'
printf '\nprofile-extra:\n\tbash tests/test-new.sh\n' >>"$WORK/tree/Makefile"
expect_red 'a prerequisite only the profiled run takes is refused' 'RIGFORGE_SUITE_PROFILE=1 make -n test-suite runs'

fresh_tree
printf '\nifdef EXTRA\ntest-suite: extra-suites\nendif\n\nextra-suites:\n\tbash tests/test-new.sh\n' >>"$WORK/tree/Makefile"
expect_red 'a test-suite prerequisite gated on a make variable is refused' 'the Makefile has 2 rules for test-suite'

fresh_tree
replace_line "$WORK/tree/Makefile" "$(rule_line)" 'test-suite: $(EXTRA_SUITES)'
expect_red 'a test-suite prerequisite taken from a make variable is refused' 'has other targets or prerequisites'

printf 'suite inventory selftest: all checks passed\n'
