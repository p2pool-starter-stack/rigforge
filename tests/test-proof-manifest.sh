#!/usr/bin/env bash
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
GEN="$ROOT/scripts/proof-manifest.py"
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
fail() {
    printf 'FAIL: %s\n' "$1" >&2
    exit 1
}

python3 "$GEN" --check || fail "committed tests/proof-manifest.json differs from a fresh generation"
printf 'PASS: committed manifest matches a fresh generation\n'

for job in stock-home apt-channel; do
    platforms=$(python3 "$GEN" --print | jq -c --arg job "$job" '.ci_jobs["ci.yml"].jobs[$job].platforms')
    [ "$platforms" = '["ubuntu-24.04","ubuntu-26.04"]' ] || fail "the $job matrix records platforms $platforms, not both Ubuntu releases"
done
printf 'PASS: a matrix of include rows records every runner platform\n'

cp -R "$ROOT/.github" "$ROOT/Makefile" "$WORK/"
mkdir -p "$WORK/tests" "$WORK/docs/dev"
cp "$ROOT/tests/e2e-pithead.sh" "$ROOT/tests/e2e-real.sh" "$ROOT/tests/e2e-docs-guest.sh" "$ROOT/tests/proof-manifest.json" "$WORK/tests/"
cp "$ROOT/docs/dev/suite-inventory.tsv" "$WORK/docs/dev/"
check() { PROOF_MANIFEST_ROOT="$WORK" PROOF_MANIFEST_FILE="$WORK/tests/proof-manifest.json" python3 "$GEN" --check 2>&1; }

check >/dev/null || fail "a copy of the tree is not clean"
printf 'PASS: an unchanged tree checks clean\n'

expect_drift() {
    local label=$1 out
    if out=$(check); then fail "$label was not refused"; fi
    case "$out" in *"differs from a fresh generation"*) ;; *) fail "$label: wrong message: $out" ;; esac
    printf 'PASS: %s is refused\n' "$label"
}

restore() {
    cp "$ROOT/Makefile" "$WORK/Makefile"
    cp "$ROOT"/.github/workflows/*.yml "$WORK/.github/workflows/"
    cp "$ROOT/tests/e2e-pithead.sh" "$ROOT/tests/e2e-real.sh" "$WORK/tests/"
}
mutate() {
    local label=$1 file=$2 expr=$3
    restore
    sed -i.bak "$expr" "$WORK/$file"
    cmp -s "$WORK/$file" "$ROOT/$file" && fail "$label: the mutation changed nothing"
    expect_drift "$label"
}

mutate_awk() {
    local label=$1 file=$2 line=$3
    restore
    awk -v add="$line" '{ print } /^    name: Test suite$/ { print add }' "$ROOT/$file" >"$WORK/$file"
    expect_drift "$label"
}

mutate 'a renamed CI job' .github/workflows/ci.yml 's/^  apt-feed:$/  apt-feed-renamed:/'
mutate 'a lowered patch-coverage guard' .github/workflows/ci.yml 's/PATCH_COVERAGE_MIN: "90"/PATCH_COVERAGE_MIN: "80"/'
mutate 'a suite dropped from make test-suite' Makefile '/^\tbash tests\/test-workflow-contract.sh$/d'
mutate 'a lint prerequisite dropped from make lint' Makefile 's/^lint: lint-topology lint-file-budget lint-env-docs/lint: lint-topology lint-env-docs/'
mutate 'a shellcheck recipe line dropped' Makefile '/^\tshellcheck --severity=warning/d'
mutate 'a dropped live phase' tests/e2e-pithead.sh 's/^connect) phase_connect ;;$//'
mutate 'a phase dropped from the e2e-real all sequence' tests/e2e-real.sh '/^        perf$/d'
mutate 'a phase arm dropped from e2e-real dispatch' tests/e2e-real.sh '/^perf) perf ;;$/d'
mutate 'a Docker e2e mode dropped' .github/workflows/ci.yml '/run: bash tests\/e2e\/linux.sh isolation$/d'
mutate 'a suite made non-blocking' .github/workflows/ci.yml 's/run: make test-suite$/run: make test-suite || true/'
mutate_awk 'a continue-on-error added' .github/workflows/ci.yml '    continue-on-error: true'
mutate_awk 'a gate disabled with if false' .github/workflows/ci.yml '    if: false'
mutate 'a pull_request trigger dropped' .github/workflows/ci.yml '/^  pull_request:$/d'
mutate 'a stock-home row changed' .github/workflows/ci.yml 's/expect: working/expect: broken/'
mutate 'a pinned action replaced' .github/workflows/ci.yml 's/actions\/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1/evil\/checkout@main/'
mutate 'a matrix route dropped' .github/workflows/verify-channel.yml 's/route: \[direct, tor\]/route: [direct]/'
mutate 'a changed RIGFORGE_IMPL' .github/workflows/rust.yml 's/RIGFORGE_IMPL: rust/RIGFORGE_IMPL: bash/'

restore
printf '\n' >>"$WORK/tests/proof-manifest.json"
expect_drift 'a hand-edited manifest'
rm "$WORK/tests/proof-manifest.json"
out=$(check) && fail "a missing manifest was accepted"
case "$out" in *"is missing"*) printf 'PASS: a missing manifest is refused\n' ;; *) fail "wrong message: $out" ;; esac

restore
printf 'esac\n' >"$WORK/tests/e2e-real.sh"
out=$(check) && fail "an unparsable phase list was accepted"
case "$out" in *"found no"*) printf 'PASS: an unparsable phase list fails loudly\n' ;; *) fail "wrong message: $out" ;; esac
