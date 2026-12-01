#!/usr/bin/env bash
# shellcheck shell=bash

_pkg_marker="${RIGFORGE_PACKAGE_MARKER:-$(_script_dir)/.rigforge-package}"
[ -n "${RIGFORGE_STATE:-}" ] || [ ! -f "$_pkg_marker" ] || {
    read -r _pkg_marker <"$_pkg_marker" || :
    [ "$_pkg_marker" != apt ] || export RIGFORGE_LIB="${RIGFORGE_LIB:-$(_script_dir)}" RIGFORGE_STATE=/var/lib/rigforge
}
for _v in RIGFORGE_LIB RIGFORGE_STATE; do [ -z "${!_v:-}" ] || [[ ${!_v} =~ ^/[A-Za-z0-9._/-]+$ ]] || exit "$(echo "rigforge: $_v must be a clean absolute path" >&2 && echo 1)"; done
[ -z "${RIGFORGE_LIB:-}" ] || [ "$(id -u)" != 0 ] || [ -z "$(find -H "$RIGFORGE_LIB" -maxdepth 0 \( ! -user root -o -perm -020 -o -perm -002 \) 2>/dev/null)" ] || exit "$(echo "rigforge: RIGFORGE_LIB must be root-owned and not group/world-writable" >&2 && echo 1)"
