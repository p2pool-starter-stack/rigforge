#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
IMAGES=()
for pin in tests/e2e-24/Dockerfile tests/e2e/Dockerfile; do
    image="$(sed -n 's/^FROM //p' "$ROOT/$pin" 2>/dev/null)" || image=""
    [ -n "$image" ] || {
        echo "FATAL: cannot read the pinned base image from $pin" >&2
        exit 1
    }
    IMAGES+=("$image")
done
echo "${IMAGES[*]}"
