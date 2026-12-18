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

cp -R "$ROOT/.github" "$ROOT/Makefile" "$WORK/"
mkdir -p "$WORK/tests" "$WORK/docs/dev"
cp "$ROOT/tests/e2e-pithead.sh" "$ROOT/tests/e2e-real.sh" "$ROOT/tests/proof-manifest.json" "$WORK/tests/"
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

cp "$ROOT/.github/workflows/ci.yml" "$WORK/.github/workflows/ci.yml"
sed -i 's/^  apt-feed:$/  apt-feed-renamed:/' "$WORK/.github/workflows/ci.yml"
expect_drift 'a renamed CI job'
cp "$ROOT/.github/workflows/ci.yml" "$WORK/.github/workflows/ci.yml"

sed -i 's/PATCH_COVERAGE_MIN: "90"/PATCH_COVERAGE_MIN: "80"/' "$WORK/.github/workflows/ci.yml"
expect_drift 'a lowered patch-coverage guard'
cp "$ROOT/.github/workflows/ci.yml" "$WORK/.github/workflows/ci.yml"

sed -i 's/^\tbash tests\/test-workflow-contract.sh$//' "$WORK/Makefile"
expect_drift 'a suite dropped from make test-suite'
cp "$ROOT/Makefile" "$WORK/Makefile"

sed -i 's/^connect) phase_connect ;;$//' "$WORK/tests/e2e-pithead.sh"
expect_drift 'a dropped live phase'
cp "$ROOT/tests/e2e-pithead.sh" "$WORK/tests/e2e-pithead.sh"

printf '\n' >>"$WORK/tests/proof-manifest.json"
expect_drift 'a hand-edited manifest'
rm "$WORK/tests/proof-manifest.json"
out=$(check) && fail "a missing manifest was accepted"
case "$out" in *"is missing"*) printf 'PASS: a missing manifest is refused\n' ;; *) fail "wrong message: $out" ;; esac
