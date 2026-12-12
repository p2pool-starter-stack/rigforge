#!/usr/bin/env bash
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

usage() {
    echo "usage: linux.sh [all|deploy|appliance|isolation]" >&2
    exit 2
}
[ "$#" -le 1 ] || usage
MODE="${1-all}"
case "${1-all}" in
all)
    PASSES="deploy appliance isolation"
    ;;
deploy | appliance | isolation)
    PASSES="$1"
    ;;
*) usage ;;
esac

if ! command -v docker >/dev/null 2>&1; then
    echo "FATAL: docker not found — the dependency-free suite (tests/run.sh) covers unit logic, but the full deploy+appliance contract requires a container runtime." >&2
    exit 1
fi
if ! docker info >/dev/null 2>&1; then
    echo "FATAL: docker daemon not reachable — the deploy+appliance contract requires a running container runtime." >&2
    exit 1
fi

IMAGES=""
for pin in tests/e2e-24/Dockerfile tests/e2e/Dockerfile; do
    image="$(sed -n 's/^FROM //p' "$ROOT/$pin" 2>/dev/null)"
    [ -n "$image" ] || {
        echo "FATAL: cannot read the pinned base image from $pin" >&2
        exit 1
    }
    IMAGES="$IMAGES $image"
done

run_pass() {
    local label="$1" image="$2"
    shift 2
    echo "=================== E2E ($label): $image (linux/amd64) ==================="
    docker run --rm --platform linux/amd64 "$@" \
        -v "$ROOT:/src:ro" \
        "$image" bash /src/tests/e2e/in-container.sh
}

pass_deploy() { run_pass "deploy" "$1"; }
pass_appliance() { run_pass "appliance" "$1" -e RIGFORGE_APPLIANCE=1; }
pass_isolation() { bash "$ROOT/tests/e2e/isolation.sh" "$1"; }

STATUS=0
for pass in $PASSES; do
    for image in $IMAGES; do
        "pass_$pass" "$image" || STATUS=1
    done
done
echo ""
if [ "$STATUS" = 0 ]; then
    echo "rigforge e2e ($MODE): passed on$IMAGES"
else
    echo "rigforge e2e ($MODE): FAILED (see the failing pass above)"
fi
exit "$STATUS"
