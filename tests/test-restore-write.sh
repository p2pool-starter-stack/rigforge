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

out=$(
    source "$SCRIPT" >/dev/null 2>&1
    printf '%s\n' "$TUNE" >"$TEST_DIR/regular"
    _bundle_regular "$TEST_DIR/regular" cat
) || bad "staging an ordinary file failed"
[ "$out" = "$TUNE" ] || bad "an ordinary file is not read for a backup"

mkdir -p "$TEST_DIR/perl"
printf '%s\n' 'BEGIN {' \
    '    *CORE::GLOBAL::lstat = sub {' \
    '        if ($ENV{FAIL_STAT} eq "swap") { unlink $_[0]; open my $h, ">", $_[0]; print $h "other\n" }' \
    '        $ENV{FAIL_STAT} =~ /^(path|both)$/ ? () : CORE::lstat($_[0]);' \
    '    };' \
    '    *CORE::GLOBAL::stat = sub { $ENV{FAIL_STAT} =~ /^(fd|both)$/ ? () : CORE::stat($_[0]) };' \
    '}' '1;' >"$TEST_DIR/perl/FailStat.pm"
failed_stat() {
    local out rc
    out=$(
        source "$SCRIPT" >/dev/null 2>&1
        set +eE
        trap - ERR
        printf '%s\n' "$TUNE" >"$TEST_DIR/regular"
        FAIL_STAT=$1 PERL5LIB="$TEST_DIR/perl" PERL5OPT=-MFailStat _bundle_regular "$TEST_DIR/regular" cat
    ) && rc=0 || rc=$?
    [ "$rc|$out" = "2|" ] || bad "a file was read although the identity check had to refuse it ($1): rc=$rc out=$out"
}
failed_stat path
failed_stat fd
failed_stat both
failed_stat swap

shell_words=$(
    source "$SCRIPT" >/dev/null 2>&1
    set +eE
    trap - ERR
    cd "$TEST_DIR" && printf 'dashed\n' >-n && _bundle_regular -n cat && _bundle_regular regular 'echo shell; false'
) || true
[ "$shell_words" = dashed ] || bad "a file name or command word was taken for a switch or a shell line: $shell_words"

swapped() {
    local f="$TEST_DIR/swap-$1" rc=0 pid i
    printf '%s\n' "$TUNE" >"$f"
    : >"$f.armed"
    (
        source "$SCRIPT" >/dev/null 2>&1
        set +eE
        trap - ERR
        eval '[() {
            local r=0
            builtin [ "$@" || r=$?
            if builtin [ "x$1" = x-f ] && builtin [ -e "$f.armed" ]; then
                rm -f "$f.armed" "$f"
                if builtin [ "$kind" = fifo ]; then mkfifo "$f"; else ln -s "$TEST_DIR/regular" "$f"; fi
            fi
            return "$r"
        }'
        kind=$1
        _bundle_regular "$f" cat >"$f.out"
    ) &
    pid=$!
    for ((i = 0; i < 50; i++)); do
        kill -0 "$pid" 2>/dev/null || break
        sleep 0.1
    done
    if kill -0 "$pid" 2>/dev/null; then
        bad "a $1 put there after the check stalls the staging"
        printf 'streamed\n' >"$f"
    fi
    wait "$pid" || rc=$?
    [ "$rc" = 2 ] && [ ! -s "$f.out" ] || bad "a $1 put there after the check was read: rc=$rc"
}
swapped fifo
swapped link

put_case() {
    local pc="$TEST_DIR/put-$1" out
    mkdir -p "$pc/worker"
    printf 'keep\n' >"$pc/outside"
    printf '%s\n' "$TUNE" >"$pc/src"
    ln -s "$pc/outside" "$pc/worker/tune-overrides.json"
    : >"$pc/worker/tune-overrides-pre.json"
    out=$(
        source "$SCRIPT" >/dev/null 2>&1
        REAL_USER=$2 KEEPS=$3 PUT_UID=$4
        id() { printf '%s\n' "$PUT_UID"; }
        _rg_keeps_root() { [ "$KEEPS" = yes ]; }
        [ "$1" != link-returns ] || rm() { :; }
        sudo() {
            if [ "$1" = -u ]; then
                local who=$2
                shift 2
                "$@" && printf 'as-%s ' "$who" >>"$pc/as-log"
            else
                "$@" && printf 'as-root ' >>"$pc/as-log"
            fi
        }
        sh() {
            printf '%s\n' "$@" >>"$pc/sh-argv"
            command sh "$@"
        }
        rc=0
        _restore_put "$pc/src" "$pc/worker" tune-overrides.json || rc=$?
        printf 'rc=%s' "$((rc != 0))"
    )
    PUT_LOG="$(cat "$pc/as-log" 2>/dev/null || true)$out"
    PUT_FILE=$([ -L "$pc/worker/tune-overrides.json" ] && echo link || jq -r .cpu.rx "$pc/worker/tune-overrides.json")
    [ "$(cat "$pc/outside")" = keep ] || bad "put-$1: the restore wrote through a link"
}
expect_put() {
    put_case "$1" "$2" "$3" "$4"
    [ "$PUT_LOG|$PUT_FILE" = "$5" ] || bad "put-$1: expected [$5], got [$PUT_LOG|$PUT_FILE]"
    [ -z "$(grep '\.rigforge-restore\.' "$TEST_DIR/put-$1/sh-argv" 2>/dev/null | grep -v XXXXXX)" ] || bad "put-$1: a generated temporary name reached a command line"
    grep -q '\.rigforge-restore\.X\{16\}")' "$TEST_DIR/put-$1/sh-argv" 2>/dev/null || bad "put-$1: the temporary name does not have 16 random characters"
}
expect_put root-only rfop yes 0 'rc=0|4'
expect_put sudo-only rfop yes 1000 'as-root as-root as-root as-root rc=0|4'
expect_put operator rfop no 1000 'rc=0|4'
expect_put root-elsewhere rfop no 0 'as-rfop as-rfop as-rfop as-rfop rc=0|4'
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

put_dirlink() {
    local pc="$TEST_DIR/put-dirlink"
    mkdir -p "$pc/worker" "$pc/target-dir"
    printf '%s\n' "$TUNE" >"$pc/src"
    ln -s "$pc/target-dir" "$pc/worker/tune-overrides.json"
    (
        source "$SCRIPT" >/dev/null 2>&1
        REAL_USER=root
        id() { printf '0\n'; }
        _rg_keeps_root() { return 1; }
        _restore_put "$pc/src" "$pc/worker" tune-overrides.json
    ) >/dev/null 2>&1 || bad "dirlink: restore failed"
    [ ! -L "$pc/worker/tune-overrides.json" ] && [ -f "$pc/worker/tune-overrides.json" ] || bad "dirlink: destination is not a regular file"
    [ "$(jq -r .cpu.rx "$pc/worker/tune-overrides.json" 2>/dev/null)" = 4 ] || bad "dirlink: destination has the wrong content"
    [ -z "$(find "$pc/target-dir" -mindepth 1 -print)" ] || bad "dirlink: a file was placed inside the linked directory"
}
put_dirlink

put_realdir() {
    local pc="$TEST_DIR/put-realdir"
    mkdir -p "$pc/worker/tune-overrides.json"
    printf '%s\n' "$TUNE" >"$pc/src"
    (
        source "$SCRIPT" >/dev/null 2>&1
        REAL_USER=root
        id() { printf '0\n'; }
        _rg_keeps_root() { return 1; }
        _restore_put "$pc/src" "$pc/worker" tune-overrides.json
    ) >/dev/null 2>&1 && bad "realdir: restore succeeded over a real directory"
    [ -d "$pc/worker/tune-overrides.json" ] || bad "realdir: the directory was replaced"
    [ -z "$(find "$pc/worker" -name '.rigforge-restore.*' -print)" ] || bad "realdir: a temporary file was left behind"
}
put_realdir

put_tmplink() {
    local pc="$TEST_DIR/put-tmplink"
    mkdir -p "$pc/worker" "$pc/bin"
    printf '%s\n' "$TUNE" >"$pc/src"
    printf 'keep\n' >"$pc/outside"
    chmod 600 "$pc/outside"
    ln -s "$pc/outside" "$pc/worker/.rigforge-restore.planted"
    printf '#!/bin/sh\necho %s\n' "$pc/worker/.rigforge-restore.planted" >"$pc/bin/mktemp"
    chmod +x "$pc/bin/mktemp"
    (
        source "$SCRIPT" >/dev/null 2>&1
        REAL_USER=root
        id() { printf '0\n'; }
        _rg_keeps_root() { return 1; }
        PATH="$pc/bin:$PATH"
        _restore_put "$pc/src" "$pc/worker" tune-overrides.json
    ) >/dev/null 2>&1 && bad "tmplink: restore succeeded through a planted temporary-file link"
    [ "$(cat "$pc/outside")" = keep ] || bad "tmplink: the link target was overwritten"
    [ "$(stat -c %a "$pc/outside" 2>/dev/null || stat -f %Lp "$pc/outside")" = 600 ] || bad "tmplink: the link target mode changed"
}
put_tmplink

put_prekept() {
    local pc="$TEST_DIR/put-prekept"
    mkdir -p "$pc/worker"
    printf 'old\n' >"$pc/worker/tune-overrides.json"
    printf 'snapshot\n' >"$pc/worker/tune-overrides-pre.json"
    (
        source "$SCRIPT" >/dev/null 2>&1
        REAL_USER=root
        id() { printf '0\n'; }
        _rg_keeps_root() { return 1; }
        _restore_put "$pc/missing-source" "$pc/worker" tune-overrides.json
    ) >/dev/null 2>&1 && bad "prekept: restore succeeded with a missing source"
    [ -f "$pc/worker/tune-overrides-pre.json" ] && [ "$(cat "$pc/worker/tune-overrides-pre.json")" = snapshot ] || bad "prekept: the pre-restore snapshot was removed before the write succeeded"
    [ "$(cat "$pc/worker/tune-overrides.json")" = old ] || bad "prekept: the destination changed on a failed write"
}
put_prekept

put_mvfail() {
    local pc="$TEST_DIR/put-mvfail"
    mkdir -p "$pc/worker"
    printf '%s\n' "$TUNE" >"$pc/src"
    printf 'old\n' >"$pc/worker/tune-overrides.json"
    printf 'snapshot\n' >"$pc/worker/tune-overrides-pre.json"
    (
        source "$SCRIPT" >/dev/null 2>&1
        REAL_USER=root
        id() { printf '0\n'; }
        _rg_keeps_root() { return 1; }
        mv() { return 1; }
        _restore_put "$pc/src" "$pc/worker" tune-overrides.json
    ) >/dev/null 2>&1 && bad "mvfail: restore succeeded when the rename failed"
    [ "$(cat "$pc/worker/tune-overrides.json")" = old ] || bad "mvfail: the destination changed when the rename failed"
    [ "$(cat "$pc/worker/tune-overrides-pre.json")" = snapshot ] || bad "mvfail: the pre-restore snapshot was removed when the rename failed"
    [ -z "$(find "$pc/worker" -name '.rigforge-restore.*' -print)" ] || bad "mvfail: a temporary file was left behind"
}
put_mvfail

put_catfail() {
    local pc="$TEST_DIR/put-catfail"
    mkdir -p "$pc/worker" "$pc/bin"
    printf '%s\n' "$TUNE" >"$pc/src"
    printf 'old\n' >"$pc/worker/tune-overrides.json"
    printf '#!/bin/sh\nprintf partial\nexit 1\n' >"$pc/bin/cat"
    chmod +x "$pc/bin/cat"
    (
        source "$SCRIPT" >/dev/null 2>&1
        REAL_USER=root
        id() { printf '0\n'; }
        _rg_keeps_root() { return 1; }
        PATH="$pc/bin:$PATH"
        _restore_put "$pc/src" "$pc/worker" tune-overrides.json
    ) >/dev/null 2>&1 && bad "catfail: restore succeeded when the write failed"
    [ "$(cat "$pc/worker/tune-overrides.json")" = old ] || bad "catfail: the destination changed when the write failed"
    [ -z "$(find "$pc/worker" -name '.rigforge-restore.*' -print)" ] || bad "catfail: a temporary file was left behind"
}
put_catfail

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

backup_ordinary_tune() {
    local fr="$TEST_DIR/fr-backup-plain" RC=0
    mkdir -p "$fr/data/worker"
    cp "$ROOT/VERSION" "$fr/"
    printf '%s\n' "$CFG" >"$fr/config.json"
    printf '%s\n' "$TUNE" >"$fr/data/worker/tune-overrides.json"
    OUT=$(cd "$fr" && PATH="$STUBS:$PATH" RIGFORGE_HOME="$PWD" "$BASH" "$SCRIPT" backup </dev/null 2>&1) || RC=$?
    [ "$RC" -eq 0 ] || bad "backup: an ordinary tuning file failed the backup: $OUT"
    [ "$(tar -xzOf "$fr"/backups/rigforge-backup-*.tar.gz ./tune-overrides.json 2>/dev/null)" = "$TUNE" ] || bad "backup: the ordinary tuning file is not in the archive: $OUT"
}
backup_ordinary_tune

perl_settings() {
    local f="$TEST_DIR/accented"
    printf '{"vendor":"caf\xc3\xa9"}\n' >"$f"
    (
        source "$SCRIPT" >/dev/null 2>&1
        PERL_UNICODE=SDA _bundle_regular "$f" >"$f.out" && cmp -s "$f" "$f.out"
    ) || bad "a Perl encoding setting stopped or changed the staged bytes"
    head -c 1048576 /dev/zero >"$f"
    ! (
        source "$SCRIPT" >/dev/null 2>&1
        [ -c /dev/full ] && _bundle_regular "$f" >/dev/full
    ) 2>/dev/null || bad "a failed write counted as a staged file"
}
perl_settings

bundle_missing_miner() {
    local fr="$TEST_DIR/fr-bundle" x="$TEST_DIR/fr-bundle/x" RC=0
    mkdir -p "$x"
    cp "$ROOT/VERSION" "$fr/"
    printf '%s\n' "$CFG" >"$fr/config.json"
    OUT=$(cd "$fr" && PATH="$STUBS:$PATH" RIGFORGE_HOME="$PWD" "$BASH" "$SCRIPT" support-bundle </dev/null 2>&1) || RC=$?
    [ "$RC" -eq 0 ] || bad "support-bundle: failed without a built miner: $OUT"
    tar -xzf "$fr"/rigforge-support-*.tar.gz -C "$x"
    jq -e '.not_collected | index("xmrig-topology.xml(miner-not-built)")' "$x/manifest.json" >/dev/null || bad "support-bundle: the manifest does not name the skipped topology"
    case "$OUT" in
    *"rigforge aborted"*) bad "support-bundle: printed an abort footer: $OUT" ;;
    esac
}
bundle_missing_miner

bundle_linked_records() {
    local fr="$TEST_DIR/fr-bundle-link" x="$TEST_DIR/fr-bundle-link/x" RC=0
    mkdir -p "$x" "$fr/data/worker/xmrig/build"
    cp "$ROOT/VERSION" "$fr/"
    printf '%s\n' "$CFG" >"$fr/config.json"
    printf '{"marker":"outside"}\n' >"$fr/outside.json"
    printf '{"seed":"ab","hash":"0123456789abcdef","verdict":"verified","id":"outside"}\n' >"$fr/outside-bench.json"
    ln -s "$fr/outside.json" "$fr/data/worker/xmrig/build/config.json"
    ln -s "$fr/outside-bench.json" "$fr/data/worker/rigforge-bench.json"
    OUT=$(cd "$fr" && PATH="$STUBS:$PATH" RIGFORGE_HOME="$PWD" "$BASH" "$SCRIPT" support-bundle </dev/null 2>&1) || RC=$?
    [ "$RC" -eq 0 ] || bad "support-bundle: failed with linked records: $OUT"
    tar -xzf "$fr"/rigforge-support-*.tar.gz -C "$x"
    [ ! -e "$x/xmrig-config.redacted.json" ] && [ ! -e "$x/xmrig-logging.json" ] && [ ! -e "$x/rigforge-bench.json" ] || bad "support-bundle: followed a link in the worker folder"
    jq -e '.not_collected | index("xmrig-config.redacted.json(not-regular-file)") and index("rigforge-bench.json(absent-or-invalid)")' "$x/manifest.json" >/dev/null || bad "support-bundle: the manifest does not name the linked records"
    case "$OUT" in
    *"rigforge aborted"*) bad "support-bundle: printed an abort footer: $OUT" ;;
    esac
}
bundle_linked_records

exit "$FAIL"
