#!/usr/bin/env bash
# shellcheck disable=SC1090,SC2034
set -euo pipefail
SCRIPT="${1:-$(dirname "${BASH_SOURCE[0]}")/../rigforge.sh}"
D=$(mktemp -d)
trap 'rm -rf "$D"' EXIT
export RIGFORGE_HOME="$D" RIGFORGE_TEST_OVERRIDES=1 RIGFORGE_APPLIANCE=1
source "$SCRIPT"
fail() {
    printf 'host egress audit: FAIL: %s\n' "$1" >&2
    exit 1
}
BIN="$D/pithead-egress-audit"
RIGFORGE_EGRESS_AUDIT_BIN="$BIN"
RIGFORGE_MACHINE_ROLE_FILE="$D/machine-role"
printf 'rig\n' >"$RIGFORGE_MACHINE_ROLE_FILE"
cat >"$BIN" <<STUB
#!/bin/sh
echo "role=\${PITHEAD_EGRESS_ROLE:-unset}" >>"$D/calls"
echo "Log-only host egress audit table loaded (inet pithead_egress_audit)"
STUB
chmod +x "$BIN"

out=$(_load_host_egress_audit)
[ "$(cat "$D/calls")" = "role=rig" ] || fail "appliance setup did not run the audit loader with role=rig"
[[ "$out" == *"inet pithead_egress_audit"* ]] || fail "the loader's output was swallowed"
_load_host_egress_audit >/dev/null
[ "$(wc -l <"$D/calls")" -eq 2 ] || fail "each setup pass must call the idempotent loader"

rm -f "$D/calls"
RIGFORGE_APPLIANCE=0 _load_host_egress_audit
[ ! -e "$D/calls" ] || fail "a standalone rig must not load the audit table"

printf 'coordinator\n' >"$D/other-role"
RIGFORGE_MACHINE_ROLE_FILE="$D/other-role" _load_host_egress_audit
[ ! -e "$D/calls" ] || fail "a coordinator running a local miner must not take the rig role"
RIGFORGE_MACHINE_ROLE_FILE="$D/no-such-role" _load_host_egress_audit
[ ! -e "$D/calls" ] || fail "an image without a machine role must not load the rig render"

RIGFORGE_EGRESS_AUDIT_BIN="$D/absent" _load_host_egress_audit
[ ! -e "$D/calls" ] || fail "a missing loader must be skipped"

printf '#!/bin/sh\nexit 1\n' >"$BIN"
warned=$(_load_host_egress_audit 2>&1) || fail "a failing loader must not fail setup"
[[ "$warned" == *"did not load"* ]] || fail "a failing loader must warn"

body=$(declare -f main)
after_firewall=${body##*install_api_firewall}
[[ "$after_firewall" == *_load_host_egress_audit*link_cli* ]] || fail "setup must call the audit loader after the final API firewall step and before linking the CLI"
printf 'host egress audit: PASS\n'
