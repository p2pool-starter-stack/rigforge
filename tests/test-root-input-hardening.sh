#!/usr/bin/env bash
# shellcheck disable=SC1090,SC2034,SC2317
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

swap_case() {
    local ws="$TEST_DIR/swap-$1" out
    mkdir -p "$ws/worker" "$ws/outside"
    printf 'payload\n' >"$ws/outside/file"
    printf '%s' "$2" >"$ws/worker/xmrig.swap"
    mkdir -p "$ws/worker/xmrig-ok"
    printf 'archived\n' >"$ws/worker/xmrig-ok/marker"
    out=$(
        (
            source "$SCRIPT"
            WORKER_ROOT="$ws/worker"
            decide_rebuild() { :; }
            _recover_xmrig_swap
        ) 2>&1
    ) || true
    [ ! -e "$ws/worker/xmrig.swap" ] || bad "$1: marker was not removed"
    case "$3" in
    moved)
        [ "$(cat "$ws/worker/xmrig/marker" 2>/dev/null)" = archived ] || bad "$1: valid marker was not rolled back"
        ;;
    kept)
        [ ! -e "$ws/worker/xmrig" ] || bad "$1: invalid marker moved something into place"
        [ -f "$ws/outside/file" ] || bad "$1: a directory outside the worker tree was moved"
        [ -d "$ws/worker/xmrig-ok" ] || bad "$1: an unrelated archive was moved"
        [ "$(grep -c 'invalid XMRig swap marker' <<<"$out")" = 1 ] || bad "$1: expected exactly one warning"
        ;;
    esac
}

swap_case valid xmrig-ok moved
swap_case valid-newline $'xmrig-ok\n' moved
swap_case parent '../outside' kept
swap_case parent-prefixed 'xmrig-ok/../../outside' kept
swap_case slash 'xmrig-ok/sub' kept
swap_case absolute "$TEST_DIR/swap-absolute/outside" kept
swap_case dot '.' kept
swap_case dotdot '..' kept
swap_case other-prefix 'other-ok' kept
swap_case empty '' kept
swap_case space 'xmrig-ok x' kept
swap_case newline $'xmrig-ok\n../outside' kept
swap_case glob 'xmrig-*' kept

(
    ws="$TEST_DIR/swap-link"
    mkdir -p "$ws/worker" "$ws/outside"
    ln -s "$ws/outside" "$ws/worker/xmrig-link"
    printf 'xmrig-link' >"$ws/worker/xmrig.swap"
    source "$SCRIPT"
    WORKER_ROOT="$ws/worker"
    decide_rebuild() { :; }
    _recover_xmrig_swap
    [ ! -e "$ws/worker/xmrig" ] && [ ! -L "$ws/worker/xmrig" ]
) >/dev/null 2>&1 || bad "a symlink named by the marker was installed as the xmrig directory"

(
    ws="$TEST_DIR/swap-newlink"
    mkdir -p "$ws/worker" "$ws/outside"
    ln -s "$ws/outside" "$ws/worker/xmrig.new"
    printf 'xmrig-ok' >"$ws/worker/xmrig.swap"
    source "$SCRIPT"
    WORKER_ROOT="$ws/worker"
    decide_rebuild() { :; }
    _recover_xmrig_swap
    [ ! -e "$ws/worker/xmrig" ] && [ ! -L "$ws/worker/xmrig" ]
) >/dev/null 2>&1 || bad "a symlinked xmrig.new was installed as the xmrig directory"

(
    ws="$TEST_DIR/swap-fallback"
    mkdir -p "$ws/xmrig.new"
    printf 'xmrig-ok\n' >"$ws/xmrig.swap"
    source "$SCRIPT"
    WORKER_ROOT="$ws"
    decide_rebuild() { :; }
    _recover_xmrig_swap
    [ -d "$ws/xmrig" ] && [ ! -e "$ws/xmrig.swap" ]
) >/dev/null 2>&1 || bad "a valid marker no longer rolls the staged build forward"

STUBS="$TEST_DIR/stubs"
mkdir -p "$STUBS"
printf '#!/usr/bin/env bash\nexec "$@"\n' >"$STUBS/sudo"
chmod +x "$STUBS/sudo"
CFG='{ "DONATION": 7, "pools": [{"url": "poolbox.lan:3333"}] }'
TUNE='{ "cpu": { "rx": 4 } }'

new_archive() {
    SRC="$TEST_DIR/src-$1"
    mkdir -p "$SRC"
    printf '%s\n' "$CFG" >"$SRC/config.json"
    printf '%s\n' "$TUNE" >"$SRC/tune-overrides.json"
}

run_restore() {
    local fr="$TEST_DIR/fr-$1"
    mkdir -p "$fr" "$TEST_DIR/tmp-$1"
    cp "$ROOT/VERSION" "$fr/"
    [ -n "${NO_LIVE_CONFIG:-}" ] || jq -n --arg h "${LIVE_HOME:-DYNAMIC_HOME}" '{DONATION: 3, HOME_DIR: $h, pools: [{url: "keep.lan:3333"}]}' >"$fr/config.json"
    RC=0
    OUT=$(cd "$fr" && TMPDIR="$TEST_DIR/tmp-$1" PATH="$STUBS:$PATH" RIGFORGE_HOME="$PWD" bash "$SCRIPT" restore -y "$2" </dev/null 2>&1) || RC=$?
}

expect_refused() {
    run_restore "$1" "$2"
    [ "$RC" != 0 ] || bad "$1: restore accepted the archive"
    grep -q "$3" <<<"$OUT" || bad "$1: expected message '$3', got: $OUT"
    [ "$(jq -r .DONATION "$TEST_DIR/fr-$1/config.json")" = 3 ] || bad "$1: the live config was replaced"
    [ ! -e "$TEST_DIR/fr-$1/data/worker/tune-overrides.json" ] || bad "$1: a tuning file was copied out"
    [ -z "$(ls -A "$TEST_DIR/tmp-$1")" ] || bad "$1: the staging folder was left behind"
}

new_archive good
chmod 777 "$SRC/tune-overrides.json"
tar -czf "$TEST_DIR/good.tar.gz" -C "$SRC" config.json tune-overrides.json
run_restore good "$TEST_DIR/good.tar.gz"
[ "$RC" = 0 ] || bad "good: a plain archive was refused: $OUT"
[ "$(jq -r .DONATION "$TEST_DIR/fr-good/config.json")" = 7 ] || bad "good: config.json was not restored"
[ "$(jq -r .cpu.rx "$TEST_DIR/fr-good/data/worker/tune-overrides.json")" = 4 ] || bad "good: tuning was not restored"
[ "$(stat -c %a "$TEST_DIR/fr-good/data/worker/tune-overrides.json" 2>/dev/null || stat -f %Lp "$TEST_DIR/fr-good/data/worker/tune-overrides.json")" != 777 ] || bad "good: archive permissions were restored"

fresh_mode_case() {
    new_archive "fresh-$1"
    chmod "$1" "$SRC/config.json"
    tar -czf "$TEST_DIR/fresh-$1.tar.gz" -C "$SRC" config.json tune-overrides.json
    NO_LIVE_CONFIG=1 run_restore "fresh-$1" "$TEST_DIR/fresh-$1.tar.gz"
    [ "$RC" = 0 ] || bad "fresh-$1: restore with no live config was refused: $OUT"
    local f="$TEST_DIR/fr-fresh-$1/config.json"
    [ "$(stat -c %a "$f" 2>/dev/null || stat -f %Lp "$f")" = 600 ] || bad "fresh-$1: restored config.json is not mode 600"
}

fresh_mode_case 644
fresh_mode_case 600

new_archive dirs
mkdir -p "$SRC/sub/deeper"
printf 'x\n' >"$SRC/sub/deeper/file"
tar -czf "$TEST_DIR/dirs.tar.gz" -C "$SRC" .
run_restore dirs "$TEST_DIR/dirs.tar.gz"
[ "$RC" = 0 ] || bad "dirs: an archive with folders was refused: $OUT"

new_archive symlink
printf 'secret\n' >"$TEST_DIR/target"
rm -f "$SRC/tune-overrides.json"
ln -s "$TEST_DIR/target" "$SRC/tune-overrides.json"
tar -czf "$TEST_DIR/symlink.tar.gz" -C "$SRC" config.json tune-overrides.json
expect_refused symlink "$TEST_DIR/symlink.tar.gz" "not a regular file"

new_archive dirlink
ln -s "$TEST_DIR" "$SRC/linkdir"
tar -czf "$TEST_DIR/dirlink.tar.gz" -C "$SRC" config.json linkdir
expect_refused dirlink "$TEST_DIR/dirlink.tar.gz" "not a regular file"

new_archive hardlink
ln "$SRC/tune-overrides.json" "$SRC/rigforge-tune.json"
tar -czf "$TEST_DIR/hardlink.tar.gz" -C "$SRC" config.json tune-overrides.json rigforge-tune.json
expect_refused hardlink "$TEST_DIR/hardlink.tar.gz" "not a regular file"

new_archive fifo
mkfifo "$SRC/rigforge-bios.json"
tar -czf "$TEST_DIR/fifo.tar.gz" -C "$SRC" config.json rigforge-bios.json
expect_refused fifo "$TEST_DIR/fifo.tar.gz" "not a regular file"

new_archive parent
mkdir -p "$TEST_DIR/pdir/inner"
printf 'x\n' >"$TEST_DIR/pdir/outside.txt"
printf '%s\n' "$CFG" >"$TEST_DIR/pdir/inner/config.json"
(cd "$TEST_DIR/pdir/inner" && tar -czPf "$TEST_DIR/parent.tar.gz" config.json ../outside.txt)
expect_refused parent "$TEST_DIR/parent.tar.gz" "absolute or contains"

new_archive absolute
(cd "$SRC" && tar -czPf "$TEST_DIR/absolute.tar.gz" "$SRC/config.json" "$SRC/tune-overrides.json")
expect_refused absolute "$TEST_DIR/absolute.tar.gz" "absolute or contains"

new_archive home
jq --arg h "$TEST_DIR/elsewhere" '. + {HOME_DIR: $h}' <<<"$CFG" >"$SRC/config.json"
tar -czf "$TEST_DIR/home.tar.gz" -C "$SRC" config.json tune-overrides.json
run_restore home "$TEST_DIR/home.tar.gz"
[ "$RC" = 0 ] || bad "home: restore was refused: $OUT"
[ "$(jq -r .cpu.rx "$TEST_DIR/fr-home/data/worker/tune-overrides.json")" = 4 ] || bad "home: the tuning was not restored under the running install"
[ ! -e "$TEST_DIR/elsewhere" ] || bad "home: restore wrote under the archive's HOME_DIR"
[ "$(jq -r .HOME_DIR "$TEST_DIR/fr-home/config.json")" = DYNAMIC_HOME ] || bad "home: the restored config.json does not name the running install's worker folder"
[ "$(jq -r .DONATION "$TEST_DIR/fr-home/config.json")" = 7 ] || bad "home: the other restored settings changed"
[[ "$OUT" == *"HOME_DIR '$TEST_DIR/elsewhere' is not kept"*"$TEST_DIR/fr-home/data/worker"* ]] || bad "home: restore did not say it replaced the archive's HOME_DIR: $OUT"
run_restore same "$TEST_DIR/good.tar.gz"
[[ "$OUT" != *"is not kept"* ]] || bad "same: restore reported a HOME_DIR change when the archive had none: $OUT"
LIVE_HOME="$TEST_DIR/livehome2" run_restore samelive "$TEST_DIR/good.tar.gz"
[[ "$OUT" != *"is not kept"* ]] || bad "samelive: restore reported a HOME_DIR change when the archive had none: $OUT"
new_archive slash
jq --arg h "$TEST_DIR/livehome3" '. + {HOME_DIR: $h}' <<<"$CFG" >"$SRC/config.json"
tar -czf "$TEST_DIR/slash.tar.gz" -C "$SRC" config.json tune-overrides.json
LIVE_HOME="$TEST_DIR/livehome3/" run_restore slash "$TEST_DIR/slash.tar.gz"
[[ "$OUT" != *"is not kept"* ]] || bad "slash: restore reported a HOME_DIR change for the same folder: $OUT"
new_archive escape
jq '. + {HOME_DIR: "/x\u001b[31mRED\\033[0m"}' <<<"$CFG" >"$SRC/config.json"
tar -czf "$TEST_DIR/escape.tar.gz" -C "$SRC" config.json tune-overrides.json
run_restore escape "$TEST_DIR/escape.tar.gz"
[[ "$OUT" == *"HOME_DIR '/x31mRED033"*"is not kept"* ]] || bad "escape: restore did not report the archive's HOME_DIR: $OUT"
[[ "$OUT" != *$'\e'* ]] || bad "escape: restore printed a terminal escape from the archive"
LIVE_HOME="$TEST_DIR/livehome" run_restore live "$TEST_DIR/home.tar.gz"
[ "$RC" = 0 ] || bad "live: restore was refused: $OUT"
[ "$(jq -r .cpu.rx "$TEST_DIR/livehome/worker/tune-overrides.json")" = 4 ] || bad "live: the tuning was not restored under the running install's HOME_DIR"
[ ! -e "$TEST_DIR/fr-live/data/worker" ] || bad "live: the tuning went to the default worker folder"
[ "$(jq -r .HOME_DIR "$TEST_DIR/fr-live/config.json")" = "$TEST_DIR/livehome" ] || bad "live: the restored config.json does not name the running install's HOME_DIR"
LIVE_HOME=relative/path run_restore badlive "$TEST_DIR/home.tar.gz"
[ "$RC" = 0 ] || bad "badlive: restore was refused when the running config has an unusable HOME_DIR: $OUT"
[ "$(jq -r .cpu.rx "$TEST_DIR/fr-badlive/data/worker/tune-overrides.json")" = 4 ] || bad "badlive: the tuning was not restored under the default worker folder"
[ "$(jq 'has("HOME_DIR")' "$TEST_DIR/fr-badlive/config.json")" = false ] || bad "badlive: the restored config.json kept a HOME_DIR the install cannot use"
new_archive notobject
printf '[1]\n' >"$SRC/config.json"
tar -czf "$TEST_DIR/notobject.tar.gz" -C "$SRC" config.json
LIVE_HOME="$TEST_DIR/livehome4" expect_refused notobject "$TEST_DIR/notobject.tar.gz" "failed validation"
[[ "$OUT" != *"is not kept"* ]] || bad "notobject: restore reported a HOME_DIR change for an archive it refused: $OUT"
NO_LIVE_CONFIG=1 run_restore nolive "$TEST_DIR/home.tar.gz"
[ "$RC" = 0 ] || bad "nolive: restore with no live config was refused: $OUT"
[ "$(jq 'has("HOME_DIR")' "$TEST_DIR/fr-nolive/config.json")" = false ] || bad "nolive: the restored config.json kept the archive's HOME_DIR"
[ ! -e "$TEST_DIR/elsewhere" ] || bad "nolive: restore wrote under the archive's HOME_DIR"

reown_log() {
    local fr="$TEST_DIR/fr-own-$1"
    mkdir -p "$fr"
    cp "$ROOT/VERSION" "$fr/"
    printf '{ "DONATION": 3, "pools": [{"url": "keep.lan:3333"}] }\n' >"$fr/config.json"
    if [ -n "${2:-}" ]; then
        mkdir -p "$fr/data/worker"
        : >"$fr/data/worker/other-file"
    fi
    : >"$fr/chown.log"
    (
        cd "$fr"
        export RIGFORGE_HOME="$fr"
        source "$SCRIPT"
        OS_TYPE=Linux
        REAL_USER=rfop
        id() { printf '0\n'; }
        sudo() {
            [ "$1" != -u ] || { printf '[as] %s %s\n' "$2" "$3" >>"$fr/chown.log" && shift 2; }
            "$@"
        }
        chown() { printf '[chown] %s\n' "$*" >>"$fr/chown.log"; }
        _rg_claim_worker() { return 1; }
        _rg_worker_kept() { return 1; }
        restore -y "$TEST_DIR/home.tar.gz"
    ) >/dev/null 2>&1 || bad "own-$1: restore failed"
    cat "$fr/chown.log"
}
for own in "new" "old keep"; do
    # shellcheck disable=SC2086
    log=$(reown_log $own)
    [ "$(grep '^\[chown\]' <<<"$log" | grep -v '/config-backups$' | sed 's/^\[chown\] -R /[chown] /' | sort -u)" = "[chown] rfop:rfop $TEST_DIR/fr-own-${own%% *}/config.json" ] || bad "own-$own: root restore re-owned more than config.json: $log"
    [ "$(sort -u <<<"$log" | grep '^\[as\]' | tr '\n' ' ')" = '[as] rfop chmod [as] rfop mkdir [as] rfop mktemp [as] rfop mv [as] rfop rm [as] rfop sh ' ] || bad "own-$own: root restore did not write the tuning as the operator: $log"
done

BENCH_DIR="$TEST_DIR/bench"
mkdir -p "$BENCH_DIR"
cat >"$BENCH_DIR/in.json" <<'EOF'
{
    "api": { "id": "x" },
    "autosave": true,
    "background": true,
    "colors": false,
    "cpu": { "enabled": true, "rx": [0, 1], "huge-pages": true },
    "cuda": { "enabled": true, "loader": "/lib/x.so" },
    "dmi": true,
    "dns": { "ttl": 30 },
    "donate-level": 1,
    "donate-over-proxy": 1,
    "health-print-time": 60,
    "http": { "enabled": true },
    "log-file": "/var/log/x.log",
    "opencl": { "enabled": true, "loader": "/lib/y.so" },
    "pause-on-active": 30,
    "pause-on-battery": true,
    "pools": [{ "url": "poolbox.lan:3333" }],
    "print-time": 60,
    "randomx": { "mode": "fast", "wrmsr": true, "1gb-pages": true },
    "syslog": true,
    "tls": { "enabled": true },
    "verbose": 2,
    "watch": true,
    "benchmark": "1M",
    "plugin": "/lib/z.so"
}
EOF
(
    source "$SCRIPT"
    _bench_safe_config "$BENCH_DIR/in.json" "$BENCH_DIR/out.json"
) >/dev/null 2>&1 || bad "the benchmark config filter failed"
want='["autosave","background","colors","cpu","cuda","health-print-time","opencl","pause-on-active","pause-on-battery","print-time","randomx","verbose","watch"]'
[ "$(jq -c 'keys' "$BENCH_DIR/out.json")" = "$want" ] || bad "benchmark config keys were $(jq -c keys "$BENCH_DIR/out.json")"
[ "$(jq -c '[.cpu, .randomx]' "$BENCH_DIR/out.json")" = "$(jq -c '[.cpu, .randomx]' "$BENCH_DIR/in.json")" ] || bad "cpu or randomx changed in the benchmark config"
[ "$(jq -c '[.colors, .background, .autosave, .watch, ."pause-on-active", ."pause-on-battery", ."print-time", .verbose, .opencl, .cuda]' "$BENCH_DIR/out.json")" = '[true,false,false,false,false,false,60,2,false,false]' ] || bad "benchmark forced settings were wrong"

printf '{ "cpu": { "rx": 4 }, "randomx": { "mode": "fast" }, "print-time": 60 }\n' >"$BENCH_DIR/plain.json"
(
    source "$SCRIPT"
    _bench_safe_config "$BENCH_DIR/plain.json" "$BENCH_DIR/plain-out.json"
) >/dev/null 2>&1 || bad "the benchmark filter failed on a plain config"
[ "$(jq -cS . "$BENCH_DIR/plain-out.json")" = '{"autosave":false,"background":false,"colors":true,"cpu":{"rx":4},"cuda":false,"opencl":false,"pause-on-active":false,"pause-on-battery":false,"print-time":60,"randomx":{"mode":"fast"},"watch":false}' ] || bad "a plain config changed unexpectedly: $(jq -cS . "$BENCH_DIR/plain-out.json")"

bench_randomx() {
    jq -n --argjson r "$1" '{randomx: $r}' >"$BENCH_DIR/rx-in.json"
    (
        source "$SCRIPT"
        _bench_safe_config "$BENCH_DIR/rx-in.json" "$BENCH_DIR/rx-out.json"
    ) >/dev/null 2>&1 || bad "the benchmark filter failed on randomx $1"
    [ "$(jq -cS '.randomx' "$BENCH_DIR/rx-out.json")" = "$2" ] || bad "randomx $1 became $(jq -cS .randomx "$BENCH_DIR/rx-out.json"), wanted $2"
}
bench_randomx '{"mode":"evil","wrmsr":[1,2],"rdmsr":true,"init":-5,"init-avx2":5,"scratchpad_prefetch_mode":9,"1gb-pages":"yes","numa":true,"cache_qos":false,"extra":1}' '{"cache_qos":false,"numa":true,"rdmsr":true}'
bench_randomx '{"mode":"light","wrmsr":false,"1gb-pages":false,"scratchpad_prefetch_mode":3,"init":-1,"init-avx2":0}' '{"1gb-pages":false,"init":-1,"init-avx2":0,"mode":"light","scratchpad_prefetch_mode":3,"wrmsr":false}'
bench_randomx '{"mode":"auto","scratchpad_prefetch_mode":0,"init":1,"init-avx2":-1,"wrmsr":true,"cache_qos":true,"numa":false}' '{"cache_qos":true,"init":1,"init-avx2":-1,"mode":"auto","numa":false,"scratchpad_prefetch_mode":0,"wrmsr":true}'
bench_randomx '{"init":1024,"init-avx2":1,"scratchpad_prefetch_mode":2}' '{"init":1024,"init-avx2":1,"scratchpad_prefetch_mode":2}'
bench_randomx '{"scratchpad_prefetch_mode":1}' '{"scratchpad_prefetch_mode":1}'
bench_randomx '{"init":0,"init-avx2":2,"scratchpad_prefetch_mode":4,"wrmsr":16,"cache_qos":"on","numa":1,"1gb-pages":null}' '{}'
bench_randomx '{"init":1025}' '{"init":1025}'
bench_randomx '{"init":2147483647}' '{"init":2147483647}'
bench_randomx '{"init":2147483648}' '{}'
bench_randomx '{"wrmsr":1}' '{"wrmsr":1}'
bench_randomx '{"wrmsr":15}' '{"wrmsr":15}'
bench_randomx '{"wrmsr":-1}' '{"wrmsr":-1}'
bench_randomx '{"wrmsr":0}' '{"wrmsr":0}'
bench_randomx '{"wrmsr":-2}' '{}'
bench_randomx '{"wrmsr":1.5}' '{}'
bench_randomx '{"wrmsr":[[2976,255]]}' '{}'
(
    source "$SCRIPT"
    _tune_knobs_json 0 false -1 false 2 true false 1 >"$BENCH_DIR/tune-in.json"
    _bench_safe_config "$BENCH_DIR/tune-in.json" "$BENCH_DIR/tune-out.json"
) >/dev/null 2>&1 || bad "the benchmark filter failed on a tuner candidate"
[ "$(jq -c .randomx.wrmsr "$BENCH_DIR/tune-out.json" 2>/dev/null)" = 1 ] || bad "a tuner candidate's numeric wrmsr preset did not reach the benchmark config"
bench_randomx '{"init":1.5}' '{}'
bench_randomx '{"init":"4","mode":1,"scratchpad_prefetch_mode":"1"}' '{}'
bench_randomx '"fast"' '{}'
bench_randomx '[1]' '{}'
bench_randomx 'null' '{}'
bench_randomx '{"rdmsr":false,"wrmsr":true}' '{"rdmsr":false,"wrmsr":true}'
bench_randomx '{"rdmsr":true,"wrmsr":[1,2]}' '{"rdmsr":true}'
bench_randomx '{"rdmsr":"yes","wrmsr":"true"}' '{}'
bench_randomx '{"rdmsr":0}' '{}'
bench_randomx '{"rdmsr":[1]}' '{}'
bench_randomx '{"rdmsr":null}' '{}'
printf '{"cpu":{}}\n' >"$BENCH_DIR/rx-absent.json"
(
    source "$SCRIPT"
    _bench_safe_config "$BENCH_DIR/rx-absent.json" "$BENCH_DIR/rx-absent-out.json"
) >/dev/null 2>&1 || bad "the benchmark filter failed on a config without randomx"
[ "$(jq -c '[has("randomx"), .cpu]' "$BENCH_DIR/rx-absent-out.json")" = '[false,{}]' ] || bad "a config without randomx was changed beyond the filter"

(
    source "$SCRIPT"
    _bench_safe_config "$BENCH_DIR/plain.json" "$BENCH_DIR/pt-out.json" 10
    _bench_safe_config "$BENCH_DIR/rx-absent.json" "$BENCH_DIR/pt-absent-out.json" 10
) >/dev/null 2>&1 || bad "the benchmark filter failed with a print-time argument"
[ "$(jq -c '[."print-time"]' "$BENCH_DIR/pt-out.json" "$BENCH_DIR/pt-absent-out.json" | tr -d '\n')" = '[10][10]' ] || bad "the print-time argument was not applied"

printf '[1]\n' >"$BENCH_DIR/array.json"
if (
    source "$SCRIPT"
    _bench_safe_config "$BENCH_DIR/array.json" "$BENCH_DIR/array-out.json"
) >/dev/null 2>&1; then bad "a non-object benchmark config was accepted"; fi

exit "$FAIL"
