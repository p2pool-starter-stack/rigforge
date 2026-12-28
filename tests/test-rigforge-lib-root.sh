# shellcheck shell=bash disable=SC1090,SC2034,SC2329
echo "== unit: RIGFORGE_LIB root ownership check fails closed (#978) =="
libroot_stub_dir="$SANDBOX/libroot-stubs"
mkdir -p "$libroot_stub_dir" "$SANDBOX/libroot-state"
REAL_ID_BIN=$(command -v id)
printf '#!/usr/bin/env bash\ncase "$*" in *-u*) [ -n "${LIBROOT_ID_OUT:-}" ] && printf "%%s\\n" "$LIBROOT_ID_OUT"; exit "${LIBROOT_ID_RC:-0}" ;; *) exec "%s" "$@" ;; esac\n' "$REAL_ID_BIN" >"$libroot_stub_dir/id"
printf '#!/usr/bin/env bash\ncase "${LIBROOT_FIND_MODE:-ok}" in fail) exit 1 ;; bad) printf "%%s\\n" "$1" ;; *) exit 0 ;; esac\n' >"$libroot_stub_dir/find"
chmod +x "$libroot_stub_dir/id" "$libroot_stub_dir/find"
libroot_run() {
    if [ "$4" = unset ]; then
        ( PATH="$libroot_stub_dir:$PATH" USER=libroot RIGFORGE_TEST_OVERRIDES=1 LIBROOT_ID_OUT="$1" LIBROOT_ID_RC="$2" LIBROOT_FIND_MODE="$3" RIGFORGE_STATE="$SANDBOX/libroot-state" env -u RIGFORGE_LIB bash "$SCRIPT" --version >/dev/null 2>"$SANDBOX/libroot-err" )
    else
        ( PATH="$libroot_stub_dir:$PATH" USER=libroot RIGFORGE_TEST_OVERRIDES=1 LIBROOT_ID_OUT="$1" LIBROOT_ID_RC="$2" LIBROOT_FIND_MODE="$3" RIGFORGE_STATE="$SANDBOX/libroot-state" RIGFORGE_LIB="$ROOT" bash "$SCRIPT" --version >/dev/null 2>"$SANDBOX/libroot-err" )
    fi
    echo $?
}
assert_eq "RIGFORGE_LIB: root run refuses when id -u fails (#978)" "$(libroot_run "" 1 ok set)" "1"
assert_contains "RIGFORGE_LIB: failed id inspection names the refusal (#978)" "$(cat "$SANDBOX/libroot-err")" "RIGFORGE_LIB must be root-owned and not group/world-writable"
assert_eq "RIGFORGE_LIB: root run refuses when id -u prints a non-number (#978)" "$(libroot_run "root" 0 ok set)" "1"
assert_eq "RIGFORGE_LIB: root run refuses when find fails (#978)" "$(libroot_run "0" 0 fail set)" "1"
assert_eq "RIGFORGE_LIB: root run refuses a group- or world-writable lib (#978)" "$(libroot_run "0" 0 bad set)" "1"
assert_eq "RIGFORGE_LIB: root-owned, non-writable lib is accepted (#978)" "$(libroot_run "0" 0 ok set)" "0"
assert_eq "RIGFORGE_LIB: non-root run is unchanged when find fails (#978)" "$(libroot_run "1000" 0 fail set)" "0"
assert_eq "RIGFORGE_LIB: unset lib is unchanged when id fails (#978)" "$(libroot_run "" 1 ok unset)" "0"
