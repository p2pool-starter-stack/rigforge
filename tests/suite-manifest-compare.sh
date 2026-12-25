#!/usr/bin/env bash
set -euo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
OUT=${1:-$(mktemp -d)}
mkdir -p "$OUT"
printf 'suite-manifest-compare: manifests are written to %s\n' "$OUT"
export RIGFORGE_TEST_OVERRIDES=${RIGFORGE_TEST_OVERRIDES:-1}
TOOL="$ROOT/tests/suite-manifest.py"
python3 -I "$TOOL" run "$OUT/serial.manifest" -- bash "$ROOT/tests/run.sh" >"$OUT/serial.out"
python3 -I "$TOOL" run "$OUT/isolated.manifest" -- python3 -I "$ROOT/tests/suite-parallel.py" >"$OUT/isolated.out"
python3 -I "$TOOL" compare "$OUT/serial.manifest" "$OUT/isolated.manifest" --grouped
