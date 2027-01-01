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
expect_put sudo-only rfop yes 1000 'as-root as-root as-root as-root rc=0|4'
expect_put operator rfop no 1000 'rc=0|4'
expect_put root-elsewhere rfop no 0 'as-rfop as-rfop as-rfop as-rfop rc=0|4'
expect_put root-login root no 0 'rc=0|4'
expect_put link-returns root no 0 'rc=1|link'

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

backup_linked_tune() {
    local fr="$TEST_DIR/fr-backup-tune"
    mkdir -p "$fr/data/worker" "$fr/bin"
    cp "$ROOT/VERSION" "$fr/"
    printf '%s\n' "$CFG" >"$fr/config.json"
    printf 'secret-tune\n' >"$fr/outside-tune"
    ln -s "$fr/outside-tune" "$fr/data/worker/tune-overrides.json"
    printf '#!/bin/sh\necho 20260101-000000\n' >"$fr/bin/date"
    chmod +x "$fr/bin/date"
    RC=0
    OUT=$(cd "$fr" && PATH="$fr/bin:$STUBS:$PATH" RIGFORGE_HOME="$PWD" bash "$SCRIPT" backup </dev/null 2>&1) || RC=$?
    [ "$RC" -eq 0 ] || bad "backup: linked tuning file should be skipped, not fail: $OUT"
    [ "$(cat "$fr/outside-tune")" = secret-tune ] || bad "backup: linked tuning file changed the target"
    local archive contents
    archive=$(ls "$fr"/backups/rigforge-backup-*.tar.gz 2>/dev/null | head -n1)
    [ -n "$archive" ] || bad "backup: no archive with a linked tuning file"
    contents=$(tar -tzf "$archive" 2>/dev/null)
    case "$contents" in
    *tune-overrides.json*) bad "backup: staged a symlinked tuning file" ;;
    *) ;;
    esac
}
backup_linked_tune

backup_unreadable_tune() {
    [ "$(id -u)" != 0 ] || return 0
    local fr="$TEST_DIR/fr-backup-unreadable"
    mkdir -p "$fr/data/worker" "$fr/bin"
    cp "$ROOT/VERSION" "$fr/"
    printf '%s\n' "$CFG" >"$fr/config.json"
    printf 'tune\n' >"$fr/data/worker/tune-overrides.json"
    chmod 000 "$fr/data/worker/tune-overrides.json"
    printf '#!/bin/sh\necho 20260101-000000\n' >"$fr/bin/date"
    chmod +x "$fr/bin/date"
    RC=0
    OUT=$(cd "$fr" && PATH="$fr/bin:$STUBS:$PATH" RIGFORGE_HOME="$PWD" bash "$SCRIPT" backup </dev/null 2>&1) || RC=$?
    chmod 644 "$fr/data/worker/tune-overrides.json"
    [ "$RC" != 0 ] || bad "backup: unreadable regular tuning file should fail, not be skipped: $OUT"
    [ -z "$(ls "$fr"/backups/rigforge-backup-*.tar.gz 2>/dev/null)" ] || bad "backup: failed staging left an archive"
}
backup_unreadable_tune

exit "$FAIL"
