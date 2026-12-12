#!/usr/bin/env bash
# shellcheck shell=bash

_load_host_egress_audit() {
    [ "${RIGFORGE_APPLIANCE:-0}" = 1 ] || return 0
    local bin="${RIGFORGE_EGRESS_AUDIT_BIN:-/usr/local/sbin/pithead-egress-audit}"
    local role_file="${RIGFORGE_MACHINE_ROLE_FILE:-/data/pithead/machine-role}" role=""
    [ -r "$role_file" ] && role=$(tr -d '[:space:]' <"$role_file")
    [ "$role" = rig ] || return 0
    [ -x "$bin" ] || return 0
    PITHEAD_EGRESS_ROLE=rig "$bin" || warn "The log-only host egress audit table did not load; nothing is dropped, but host flows are not counted or logged."
    return 0
}
