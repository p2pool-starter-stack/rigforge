#!/usr/bin/env bash
# shellcheck disable=SC1090,SC2034
set -Eeuo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="${1:-$ROOT/rigforge.sh}"
TEST_DIR=$(mktemp -d)
trap 'rm -rf "$TEST_DIR"' EXIT
export RIGFORGE_HOME="$TEST_DIR/rigforge"
export RIGFORGE_APPLIANCE=0
export NO_COLOR=1
mkdir -p "$RIGFORGE_HOME"

FAIL=0
bad() {
    printf 'FAIL: %s\n' "$1" >&2
    FAIL=1
}
STUBS="$TEST_DIR/stubs"
mkdir -p "$STUBS"
printf '#!/usr/bin/env bash\nexec "$@"\n' >"$STUBS/sudo"
chmod +x "$STUBS/sudo"
CFG='{ "DONATION": 7, "pools": [{"url": "poolbox.lan:3333"}] }'
TUNE='{ "cpu": { "rx": 4 } }'

put_case() {
    local pc="$TEST_DIR/put-$1"
    mkdir -p "$pc/worker"
    printf 'keep\n' >"$pc/outside"
    printf '%s\n' "$TUNE" >"$pc/src"
    ln -s "$pc/outside" "$pc/worker/tune-overrides.json"
    : >"$pc/worker/tune-overrides-pre.json"
    PUT_LOG=$(
        source "$SCRIPT" >/dev/null 2>&1
        REAL_USER=$2 KEEPS=$3 PUT_UID=$4
        id() { printf '%s\n' "$PUT_UID"; }
        _rg_keeps_root() { [ "$KEEPS" = yes ]; }
        [ "$1" != link-returns ] || rm() { :; }
        sudo() {
            if [ "$1" = mktemp ] || { [ "$1" = -u ] && [ "$3" = mktemp ]; }; then
                printf 'as-mktemp ' >&2
                [ "$1" = -u ] && shift 2
                "$@"
                return
            fi
            if [ "$1" = -u ]; then printf 'as-%s ' "$2" && shift 2; else printf 'as-root '; fi
            "$@"
        }
        rc=0
        _restore_put "$pc/src" "$pc/worker" tune-overrides.json || rc=$?
        printf 'rc=%s' "$((rc != 0))"
    )
    PUT_FILE=$([ -L "$pc/worker/tune-overrides.json" ] && echo link || jq -r .cpu.rx "$pc/worker/tune-overrides.json")
    [ "$(cat "$pc/outside")" = keep ] || bad "put-$1: the restore wrote through a link"
}
expect_put() {
    put_case "$1" "$2" "$3" "$4"
    [ "$PUT_LOG|$PUT_FILE" = "$5" ] || bad "put-$1: expected [$5], got [$PUT_LOG|$PUT_FILE]"
}
expect_put root-only rfop yes 0 'rc=0|4'
expect_put sudo-only rfop yes 1000 'as-root as-root as-root as-root as-root rc=0|4'
expect_put operator rfop no 1000 'rc=0|4'
expect_put root-elsewhere rfop no 0 'as-rfop as-rfop as-rfop as-rfop as-rfop rc=0|4'
expect_put root-login root no 0 'rc=0|4'
expect_put link-returns root no 0 'rc=0|4'

put_devnull() {
    local pc="$TEST_DIR/put-devnull"
    mkdir -p "$pc/worker"
    printf '%s\n' "$TUNE" >"$pc/src"
    ln -s /dev/null "$pc/worker/tune-overrides.json"
    (
        source "$SCRIPT" >/dev/null 2>&1
        REAL_USER=root
        id() { printf '0\n'; }
        _rg_keeps_root() { return 1; }
        rm() { :; }
        _restore_put "$pc/src" "$pc/worker" tune-overrides.json
    ) >/dev/null 2>&1 || bad "devnull: restore failed"
    [ ! -L "$pc/worker/tune-overrides.json" ] && [ -f "$pc/worker/tune-overrides.json" ] || bad "devnull: destination is not a regular file"
    [ "$(jq -r .cpu.rx "$pc/worker/tune-overrides.json" 2>/dev/null)" = 4 ] || bad "devnull: destination has the wrong content"
    [ -c /dev/null ] || bad "devnull: /dev/null is no longer a character device"
    [ -z "$(find "$pc/worker" -name '.rigforge-restore.*' -print)" ] || bad "devnull: a temporary file was left behind"
}
put_devnull

backup_link() {
    local fr="$TEST_DIR/fr-backup"
    mkdir -p "$fr/backups" "$fr/bin"
    cp "$ROOT/VERSION" "$fr/"
    printf '%s\n' "$CFG" >"$fr/config.json"
    printf 'keep\n' >"$fr/outside"
    ln -s "$fr/outside" "$fr/backups/rigforge-backup-20260101-000000.tar.gz"
    printf '#!/bin/sh\necho 20260101-000000\n' >"$fr/bin/date"
    chmod +x "$fr/bin/date"
    RC=0
    OUT=$(cd "$fr" && PATH="$fr/bin:$STUBS:$PATH" RIGFORGE_HOME="$PWD" bash "$SCRIPT" backup </dev/null 2>&1) || RC=$?
    [ "$RC" != 0 ] && [ "$(cat "$fr/outside")" = keep ] || bad "backup: wrote through an existing link: $OUT"
    [ -z "$(find "$fr/backups" -name '.rigforge-backup.*')" ] || bad "backup: a refused archive left its temporary file"
}
backup_link

exit "$FAIL"
