#!/usr/bin/env bash
# shellcheck disable=SC1090,SC2034
set -uo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
PASS=0
FAIL=0

check() {
    if [ "$2" = "$3" ]; then
        PASS=$((PASS + 1))
        printf 'PASS: %s\n' "$1"
    else
        FAIL=$((FAIL + 1))
        printf 'FAIL: %s\n  got:  %s\n  want: %s\n' "$1" "$2" "$3" >&2
    fi
}

mkdir -p "$TMP/bin" "$TMP/node/node0" "$TMP/glob"
touch "$TMP/glob/file-a" "$TMP/glob/file-b"
cat >"$TMP/bin/lscpu" <<'EOF2'
#!/usr/bin/env bash
printf '%s\n' 'L3 cache: 32 MiB' 'Socket(s): 1' 'NUMA node(s): 1'
EOF2
chmod +x "$TMP/bin/lscpu"
if sed --version >/dev/null 2>&1; then SED="sed"; else SED=$(command -v gsed || true); fi
[ -z "$SED" ] || ln -s "$(command -v "$SED")" "$TMP/bin/sed"
printf 'flags : aes avx2\n' >"$TMP/cpuinfo-2m"
printf '0\n' >"$TMP/nr-1g-zero"

host_stubs() {
    GRUB_DROPIN_DIR="$TMP/grub.d"
    GRUB_CFG="$TMP/grub.cfg"
    update-grub() {
        GRUB_DEFAULT="$GRUB_DEFAULT" GRUB_DROPIN_DIR="$GRUB_DROPIN_DIR" GRUB_CFG="$GRUB_CFG" sh -c '
            GRUB_CMDLINE_LINUX_DEFAULT=""
            . "$GRUB_DEFAULT"
            for f in "$GRUB_DROPIN_DIR"/*.cfg; do [ ! -e "$f" ] || . "$f"; done
            printf "menuentry x {\n\tlinux /vmlinuz root=/dev/sda1 ro %s\n}\n" "$GRUB_CMDLINE_LINUX_DEFAULT" >"$GRUB_CFG"
        '
    }
    uname() { if [ "${1:-}" = -m ]; then echo x86_64; else command uname "$@"; fi; }
    sudo() {
        case "$1" in cp | sed | update-grub | mkdir | tee | mv | rm | test | cat) as_root "$@" ;; modprobe) : ;; *) return 1 ;; esac
    }
}

as_root() {
    local rc
    [ "${CFG_ROOT_ONLY:-0}" = 0 ] || [ ! -e "$GRUB_CFG" ] || chmod 600 "$GRUB_CFG"
    "$@"
    rc=$?
    [ "${CFG_ROOT_ONLY:-0}" = 0 ] || [ ! -e "$GRUB_CFG" ] || chmod 000 "$GRUB_CFG"
    return "$rc"
}

edit() {
    (
        export PATH="$TMP/bin:$PATH" CPUINFO="$TMP/cpuinfo-2m"
        export HUGEPAGES_1G_NR="$TMP/nr-1g-zero" NODE_SYS="$TMP/node"
        source "$ROOT/rigforge.sh"
        SCRIPT_DIR="$ROOT"
        GRUB_DEFAULT="$TMP/grub"
        WORKER_ROOT="$TMP"
        MODULES_LOAD_DIR="$TMP/absent"
        MODULES_FILE="$TMP/absent"
        OS_TYPE=Linux
        RIGFORGE_APPLIANCE=0
        RIGFORGE_THREADS=""
        THREADS_CAP=""
        HUGEPAGES_RESERVE_EXTRA_MB=0
        HUGEPAGES_POOL_CEILING_MB=0
        _ensure_hugepages() { :; }
        host_stubs
        tune_kernel >"$TMP/out" 2>&1
        echo "REBOOT=$REBOOT_REQUIRED" >>"$TMP/out"
        SERVICE_INSTALLED=false
        finish_deployment >>"$TMP/out" 2>&1
    )
}

if [ -n "$SED" ]; then
    for line in \
        "GRUB_CMDLINE_LINUX_DEFAULT='quiet splash console=ttyS0,115200 iommu=pt'" \
        'GRUB_CMDLINE_LINUX_DEFAULT="quiet console=ttyS0" # serial console' \
        'GRUB_CMDLINE_LINUX_DEFAULT="quiet"
GRUB_CMDLINE_LINUX_DEFAULT="$GRUB_CMDLINE_LINUX_DEFAULT console=ttyS0"'; do
        printf '%s\nGRUB_TIMEOUT=5\n' "$line" >"$TMP/grub"
        cp "$TMP/grub" "$TMP/orig"
        rm -f "$TMP/grub.bak"
        edit
        check "unparseable line is left byte-identical: $line" "$(cmp "$TMP/orig" "$TMP/grub" && echo same)" same
        check "no backup is made when nothing is edited" "$([ -e "$TMP/grub.bak" ] && echo made || echo none)" none
        check "the refusal names the parameters to set by hand" "$(grep -c 'would have set: .*msr.allow_writes=on' "$TMP/out")" 1
    done

    printf 'GRUB_CMDLINE_LINUX_DEFAULT="quiet console=ttyS0"\n' >"$TMP/grub"
    rm -f "$TMP/grub.bak"
    edit
    check "a plain double-quoted line still merges" \
        "$(sed 's/hugepages=[0-9]*/hugepages=N/' "$TMP/grub")" \
        'GRUB_CMDLINE_LINUX_DEFAULT="quiet console=ttyS0 default_hugepagesz=2M hugepages=N msr.allow_writes=on"'
    check "first edit backs up the original" "$(cat "$TMP/grub.bak")" 'GRUB_CMDLINE_LINUX_DEFAULT="quiet console=ttyS0"'
    printf 'GRUB_CMDLINE_LINUX_DEFAULT="quiet console=ttyS0 hugepages=1"\n' >"$TMP/grub"
    edit
    check "a second edit keeps the first backup" "$(cat "$TMP/grub.bak")" 'GRUB_CMDLINE_LINUX_DEFAULT="quiet console=ttyS0"'

    mkdir -p "$TMP/grub.d"
    printf 'GRUB_CMDLINE_LINUX_DEFAULT="console=ttyS0 hugepages=1 msr.allow_writes=off"\n' >"$TMP/grub.d/50-cloudimg-settings.cfg"
    printf 'GRUB_CMDLINE_LINUX_DEFAULT="quiet hugepagesz=1G hugepages=9"\n' >"$TMP/grub"
    rm -f "$TMP/grub.cfg" "$TMP/grub.d/99-rigforge.cfg"
    edit
    check "a drop-in that reassigns the variable gets a RigForge drop-in" "$([ -e "$TMP/grub.d/99-rigforge.cfg" ] && echo yes || echo no)" yes
    check "the generated config carries the managed tokens" "$(grep -c 'console=ttyS0 default_hugepagesz=2M hugepages=[0-9]* msr.allow_writes=on$' "$TMP/grub.cfg")" 1
    check "stale managed tokens are merged out of the drop-in result" "$(grep -c 'hugepages=1 \|hugepagesz=1G\|msr.allow_writes=off' "$TMP/grub.cfg")" 0
    check "setup does not report an unmet reservation" "$(grep -c 'not in effect' "$TMP/out")" 0
    cp "$TMP/grub.d/99-rigforge.cfg" "$TMP/dropin.1"
    edit
    check "a repeat run leaves the drop-in unchanged" "$(cmp "$TMP/dropin.1" "$TMP/grub.d/99-rigforge.cfg" && echo same)" same
    check "a repeat run does not duplicate tokens" "$(grep -o 'msr.allow_writes=on' "$TMP/grub.cfg" | wc -l | tr -d ' ')" 1

    if [ "$(id -u)" != 0 ]; then
        printf 'GRUB_CMDLINE_LINUX_DEFAULT="quiet"\n' >"$TMP/grub"
        rm -f "$TMP/grub.d/99-rigforge.cfg"
        printf 'menuentry x {\n\tlinux /vmlinuz ro console=ttyS0\n}\n' >"$TMP/grub.cfg"
        chmod 000 "$TMP/grub.cfg"
        CFG_ROOT_ONLY=1 edit
        chmod 600 "$TMP/grub.cfg"
        check "a root-only grub.cfg is verified through sudo" "$(grep -c 'Cannot read' "$TMP/out")" 0
        check "a root-only grub.cfg still gets the RigForge drop-in" "$(grep -c 'console=ttyS0 default_hugepagesz=2M hugepages=[0-9]* msr.allow_writes=on$' "$TMP/grub.cfg")" 1
    fi

    ensure() {
        (
            source "$ROOT/rigforge.sh"
            GRUB_DEFAULT="$TMP/grub"
            warn() { echo "WARN: $*"; }
            log() { :; }
            host_stubs
            rc=0
            grub_dropin_ensure "$1" || rc=$?
            echo "rc=$rc wrote=$GRUB_DROPIN_WROTE"
        ) 2>&1
    }
    entry_cfg() {
        printf 'menuentry "Ubuntu" {\n\tlinux /vmlinuz root=/dev/sda1 ro quiet %s\n}\nmenuentry "Ubuntu, with recovery" {\n\tlinux /vmlinuz root=/dev/sda1 ro single\n}\n' "$1" >"$TMP/grub.cfg"
    }
    clean() {
        rm -rf "$TMP/grub.d" "$TMP/grub.cfg" "$TMP/target"
        mkdir -p "$TMP/grub.d"
    }
    WANT='hugepagesz=1G hugepages=3 hugepagesz=2M hugepages=64'
    printf 'GRUB_CMDLINE_LINUX_DEFAULT="quiet"\n' >"$TMP/grub"

    clean
    entry_cfg 'hugepagesz=1G hugepages=64 hugepagesz=2M hugepages=3'
    check "swapped page counts are not accepted" "$(ensure "$WANT" | grep -c 'wrote=true')" 1
    check "the swapped config is corrected to the requested counts" "$(grep -c "ro quiet $WANT\$" "$TMP/grub.cfg")" 1

    clean
    printf 'menuentry "Ubuntu" {\n\tlinux /vmlinuz ro quiet\n}\nmenuentry "Alt" {\n\tlinux /vmlinuz ro quiet %s\n}\n' "$WANT" >"$TMP/grub.cfg"
    check "a matching alternate entry does not hide a stale default" "$(ensure "$WANT" | grep -c 'wrote=true')" 1
    printf 'GRUB_DEFAULT=saved\nGRUB_CMDLINE_LINUX_DEFAULT="quiet"\n' >"$TMP/grub"
    check "an unverifiable boot selection is reported, not repaired" "$(ensure "$WANT" | grep -c 'rc=2 wrote=false')" 1
    printf 'GRUB_CMDLINE_LINUX_DEFAULT="quiet"\n' >"$TMP/grub"
    printf 'GRUB_DEFAULT=saved\n' >"$TMP/grub.d/40-select.cfg"
    check "a boot selection set in a drop-in is reported, not verified" "$(ensure "$WANT" | grep -c 'rc=2 wrote=false')" 1
    printf 'export GRUB_DEFAULT="1"\n' >"$TMP/grub.d/40-select.cfg"
    check "an exported drop-in selection is reported, not verified" "$(ensure "$WANT" | grep -c 'rc=2 wrote=false')" 1
    printf 'GRUB_DEFAULT=saved\nGRUB_CMDLINE_LINUX_DEFAULT="quiet"\n' >"$TMP/grub"
    printf 'GRUB_DEFAULT=0\n' >"$TMP/grub.d/40-select.cfg"
    check "the last GRUB_DEFAULT assignment, in a drop-in, wins" "$(ensure "$WANT" | grep -c 'rc=0 wrote=false')" 1
    printf 'GRUB_CMDLINE_LINUX_DEFAULT="quiet"\n' >"$TMP/grub"
    rm -f "$TMP/grub.d/40-select.cfg"

    clean
    entry_cfg ''
    printf 'admin\n' >"$TMP/grub.d/99-rigforge.cfg"
    ensure "$WANT" >"$TMP/ens"
    check "an administrator-owned drop-in is left untouched" "$(cat "$TMP/grub.d/99-rigforge.cfg")" admin
    check "the collision fails verification with a warning" "$(grep -c 'rc=1 wrote=false' "$TMP/ens")" 1
    entry_cfg "$WANT"
    ensure "$WANT" >/dev/null
    check "a verified config does not touch an existing drop-in" "$(cat "$TMP/grub.d/99-rigforge.cfg")" admin

    clean
    entry_cfg ''
    printf 'precious\n' >"$TMP/target"
    ln -s "$TMP/target" "$TMP/grub.d/99-rigforge.cfg"
    ensure "$WANT" >"$TMP/ens"
    check "a linked destination is refused" "$(grep -c 'rc=1 wrote=false' "$TMP/ens")" 1
    check "the link target is not truncated" "$(cat "$TMP/target")" precious

    clean
    printf "GRUB_CMDLINE_LINUX_DEFAULT='name=\"two   words\" hugepages=1 other'\\n" >"$TMP/grub.d/50-cloudimg-settings.cfg"
    printf 'GRUB_CMDLINE_LINUX_DEFAULT="quiet"\n' >"$TMP/grub"
    edit
    check "unrelated quoted arguments keep their spacing" "$(grep -c 'name="two   words" other default_hugepagesz=2M' "$TMP/grub.cfg")" 1

    clean
    printf 'GRUB_CMDLINE_LINUX_DEFAULT="locked"\n' >"$TMP/grub.d/99-zz.cfg"
    printf 'GRUB_CMDLINE_LINUX_DEFAULT="quiet"\n' >"$TMP/grub"
    edit
    check "a still-missing reservation is warned about, not logged as success" "$(grep -c 'not in effect' "$TMP/out")" 1
    check "a failed verification does not require a reboot" "$(grep -c '^REBOOT=false' "$TMP/out")" 1
    check "the operator is not told to reboot into the unverified config" "$(grep -c 'sudo reboot' "$TMP/out")" 0

    clean
    printf 'GRUB_CMDLINE_LINUX_DEFAULT="$GRUB_CMDLINE_LINUX_DEFAULT hugepages=0"\n' >"$TMP/grub.d/80-append.cfg"
    printf 'GRUB_CMDLINE_LINUX_DEFAULT="quiet"\n' >"$TMP/grub"
    edit
    first=$(sed -n 's/.*ro //p' "$TMP/grub.cfg" | head -n1)
    printf 'menuentry x {\n\tlinux /vmlinuz ro %s hugepages=0\n}\n' "$first" >"$TMP/grub.cfg"
    rm -f "$TMP/grub.d/99-rigforge.cfg"
    edit
    check "a conflicting appended token is overridden when every requested token is already present" "$(grep -c 'hugepages=0' "$TMP/grub.cfg")" 0
    check "the drop-in is written for it" "$([ -e "$TMP/grub.d/99-rigforge.cfg" ] && echo yes || echo no)" yes
    check "a verified repair requires the reboot" "$(grep -c '^REBOOT=true' "$TMP/out")" 1

    if [ "$(uname -s)" = Linux ]; then
        mkdir -p "$TMP/ubin" "$TMP/un"
        cat >"$TMP/ubin/sudo" <<'SHIM'
#!/usr/bin/env bash
case "$1" in
nft | systemctl | mount | umount) exit 0 ;;
rm | rmdir)
    for a in "${@:2}"; do
        case "$a" in "$UN_ROOT"/* | -*) ;; *) exit 0 ;; esac
    done
    ;;
esac
exec "$@"
SHIM
        cat >"$TMP/ubin/update-grub" <<'SHIM'
#!/usr/bin/env bash
GRUB_DEFAULT="$GRUB_DEFAULT" GRUB_DROPIN_DIR="$GRUB_DROPIN_DIR" GRUB_CFG="$GRUB_CFG" sh -c '
    GRUB_CMDLINE_LINUX_DEFAULT=""
    . "$GRUB_DEFAULT"
    for f in "$GRUB_DROPIN_DIR"/*.cfg; do [ ! -e "$f" ] || . "$f"; done
    printf "menuentry x {\n\tlinux /vmlinuz root=/dev/sda1 ro %s\n}\n" "$GRUB_CMDLINE_LINUX_DEFAULT" >"$GRUB_CFG"
'
SHIM
        chmod +x "$TMP/ubin/sudo" "$TMP/ubin/update-grub"
        mkdir -p "$TMP/ubin-nogrub"
        for _d in /usr/bin /bin /usr/sbin /sbin; do
            for _f in "$_d"/*; do
                [ -x "$_f" ] && [ "${_f##*/}" != update-grub ] && ln -sf "$_f" "$TMP/ubin-nogrub/${_f##*/}" 2>/dev/null
            done
        done
        ln -sf "$TMP/ubin/sudo" "$TMP/ubin-nogrub/sudo"
        unedit() {
            PATH="${UN_PATH:-$TMP/ubin:$PATH}" UN_ROOT="$TMP" RIGFORGE_HOME="$TMP/un" RIGFORGE_APPLIANCE=0 NO_COLOR=1 RIGFORGE_TEST_OVERRIDES=1 \
                GRUB_DEFAULT="$TMP/grub" GRUB_CFG="$TMP/grub.cfg" GRUB_DROPIN_DIR="$TMP/grub.d" \
                SYSTEMD_DIR="$TMP/un/systemd" LOGROTATE_DIR="$TMP/un/logrotate" FSTAB="$TMP/un/fstab" LIMITS_CONF="$TMP/un/limits" \
                MODULES_FILE="$TMP/un/modules" MODULES_LOAD_DIR="$TMP/un/modules-load.d" HUGEPAGES_1G_DIR="$TMP/un/hugepages" \
                BIN_DIR="$TMP/un/bin" ROOT_GUARD_STAMP="$TMP/un/root-guard" RIGFORGE_APPLIANCE_MARKER="$TMP/un/appliance" \
                RIGFORGE_CONTROL_STATE="$TMP/un/ctl" RIGFORGE_CONTROL_UPGRADE_STATE="$TMP/un/ctlu" \
                env -u RIGFORGE_STATE -u RIGFORGE_LIB -u RIGFORGE_PACKAGE_MARKER bash "$ROOT/rigforge.sh" uninstall --yes </dev/null >"$TMP/un.out" 2>&1
        }
        dir_state() {
            (cd "$TMP/grub.d" && for f in * .[!.]*; do [ ! -e "$f" ] && [ ! -L "$f" ] || printf '%s %s\n' "$f" "$(cksum <"$f" 2>/dev/null || readlink "$f")"; done)
        }

        clean
        printf 'GRUB_CMDLINE_LINUX_DEFAULT="quiet"\n' >"$TMP/grub"
        printf 'GRUB_CMDLINE_LINUX_DEFAULT="console=ttyS0"\n' >"$TMP/grub.d/50-cloudimg-settings.cfg"
        printf 'GRUB_TIMEOUT=7\n' >"$TMP/grub.d/60-unrelated.cfg"
        dir_state >"$TMP/dirs.before"
        edit
        check "setup then uninstall: setup added the drop-in" "$([ -e "$TMP/grub.d/99-rigforge.cfg" ] && echo yes || echo no)" yes
        check "setup then uninstall: the generated config carries the managed tokens" "$(grep -c 'msr.allow_writes=on' "$TMP/grub.cfg")" 1
        unedit
        check "uninstall removes the drop-in setup added" "$([ -e "$TMP/grub.d/99-rigforge.cfg" ] && echo yes || echo no)" no
        check "uninstall leaves grub.d exactly as setup found it" "$(dir_state | cmp - "$TMP/dirs.before" && echo same)" same
        check "uninstall regenerates the config without the managed tokens" "$(grep -c 'hugepages\|msr.allow_writes' "$TMP/grub.cfg")" 0
        check "uninstall regenerates the config keeping the unrelated parameters" "$(grep -c 'ro console=ttyS0$' "$TMP/grub.cfg")" 1
        check "uninstall strips the managed tokens from /etc/default/grub" "$(cat "$TMP/grub")" 'GRUB_CMDLINE_LINUX_DEFAULT="quiet"'
        unedit
        check "a second uninstall leaves grub.d as found" "$(dir_state | cmp - "$TMP/dirs.before" && echo same)" same

        clean
        printf 'GRUB_CMDLINE_LINUX_DEFAULT="quiet"\n' >"$TMP/grub"
        printf 'admin\n' >"$TMP/grub.d/99-rigforge.cfg"
        printf 'admin\n' >"$TMP/grub.d/99-rigforge.cfg.new"
        printf 'GRUB_CMDLINE_LINUX_DEFAULT="locked"\n' >"$TMP/grub.d/50-cloudimg-settings.cfg"
        dir_state >"$TMP/dirs.before"
        unedit
        check "uninstall leaves an administrator-owned drop-in and temporary file of that name" "$(dir_state | cmp - "$TMP/dirs.before" && echo same)" same
        rm -f "$TMP/grub.d/99-rigforge.cfg"
        printf 'precious\n' >"$TMP/target"
        ln -s "$TMP/target" "$TMP/grub.d/99-rigforge.cfg"
        dir_state >"$TMP/dirs.before"
        unedit
        check "uninstall leaves a linked drop-in of that name" "$(dir_state | cmp - "$TMP/dirs.before" && echo same)" same
        check "uninstall does not touch the link target" "$(cat "$TMP/target")" precious

        clean
        printf 'GRUB_CMDLINE_LINUX_DEFAULT="locked"\n' >"$TMP/grub.d/50-cloudimg-settings.cfg"
        printf 'GRUB_CMDLINE_LINUX_DEFAULT="quiet hugepages=3"\n' >"$TMP/grub"
        cp "$TMP/grub.d/50-cloudimg-settings.cfg" "$TMP/dropin.keep"
        (
            source "$ROOT/rigforge.sh"
            printf '%s\nGRUB_CMDLINE_LINUX_DEFAULT="x"\n' "$GRUB_DROPIN_MARKER" >"$TMP/grub.d/99-rigforge.cfg"
            printf '%s\n' "$GRUB_DROPIN_MARKER" >"$TMP/grub.d/99-rigforge.cfg.new"
        )
        unedit
        check "uninstall removes the drop-in and its stale temporary file" "$(ls "$TMP/grub.d")" 50-cloudimg-settings.cfg
        check "uninstall regenerates once the managed line is stripped and the drop-in is gone" "$(grep -c 'hugepages' "$TMP/grub.cfg")" 0

        clean
        printf 'GRUB_CMDLINE_LINUX_DEFAULT="quiet"\n' >"$TMP/grub"
        (
            source "$ROOT/rigforge.sh"
            printf '%s\nGRUB_CMDLINE_LINUX_DEFAULT="x"\n' "$GRUB_DROPIN_MARKER" >"$TMP/grub.d/99-rigforge.cfg"
        )
        entry_cfg 'hugepages=3 msr.allow_writes=on'
        unedit
        check "a drop-in removal alone regenerates the config" "$(grep -c 'hugepages\|msr.allow_writes' "$TMP/grub.cfg")" 0
        check "a drop-in removal alone asks for a reboot" "$(grep -c 'Reboot to fully release' "$TMP/un.out")" 1

        clean
        printf 'GRUB_CMDLINE_LINUX_DEFAULT="locked"\n' >"$TMP/grub.d/50-cloudimg-settings.cfg"
        printf 'GRUB_CMDLINE_LINUX_DEFAULT="quiet"\n' >"$TMP/grub"
        edit
        UN_PATH="$TMP/ubin-nogrub"
        if PATH="$UN_PATH" command -v update-grub >/dev/null; then
            printf 'SKIP: this host has update-grub on its base PATH\n'
        else
            check "the drop-in is there before an uninstall without update-grub" "$([ -e "$TMP/grub.d/99-rigforge.cfg" ] && echo yes || echo no)" yes
            unedit
            check "uninstall without update-grub still removes the drop-in" "$([ -e "$TMP/grub.d/99-rigforge.cfg" ] && echo yes || echo no)" no
            check "uninstall without update-grub tells the operator to regenerate by hand" "$(grep -c "'update-grub' not found" "$TMP/un.out")" 1
        fi
        unset UN_PATH

        clean
        rmdir "$TMP/grub.d"
        printf 'GRUB_CMDLINE_LINUX_DEFAULT="quiet"\n' >"$TMP/grub"
        entry_cfg ''
        ensure "$WANT" >"$TMP/ens"
        check "setup creates a missing grub.d for its drop-in" "$(grep -c 'rc=0 wrote=true' "$TMP/ens")" 1
        ensure "$WANT" >"$TMP/ens"
        unedit
        check "uninstall removes a grub.d that setup created" "$([ -e "$TMP/grub.d" ] && echo yes || echo no)" no
        mkdir -p "$TMP/grub.d"
    else
        printf 'SKIP: the uninstall tests need Linux\n'
    fi

    clean
    printf 'GRUB_CMDLINE_LINUX_DEFAULT="quiet hugepages=1"\n' >"$TMP/grub"
    check "an unreadable generated config is warned about" "$(ensure "$WANT" | grep -c 'Cannot read.*rc=2\|rc=2')" 1
    (
        source "$ROOT/rigforge.sh"
        GRUB_DEFAULT="$TMP/iso/grub"
        mkdir -p "$TMP/iso"
        printf 'GRUB_CMDLINE_LINUX_DEFAULT="quiet"\n' >"$GRUB_DEFAULT"
        printf 'menuentry x {\n\tlinux /vmlinuz ro quiet\n}\n' >"$TMP/iso/grub.cfg"
        warn() { :; }
        log() { :; }
        unset GRUB_CFG GRUB_DROPIN_DIR
        sudo() { "$@"; }
        update-grub() { :; }
        grub_dropin_ensure 'hugepages=3' >/dev/null || true
        [ -e "$TMP/iso/grub.d/99-rigforge.cfg" ] && echo ISOLATED >"$TMP/iso.out"
    )
    check "paths follow a relocated GRUB_DEFAULT, never the host" "$(cat "$TMP/iso.out" 2>/dev/null)" ISOLATED
else
    printf 'SKIP: tune_kernel edit tests need GNU sed\n'
fi

(
    source "$ROOT/rigforge.sh"
    cd "$TMP/glob" || exit 1
    check "merge does not expand a glob token" "$(grub_merge_cmdline 'hugepages=1' 'quiet *')" 'quiet * hugepages=1'
    check "merge keeps interior spacing of unrelated arguments" "$(grub_merge_cmdline 'hugepages=1' 'a   b hugepages=2 c')" 'a   b c hugepages=1'
    check "a tab-separated managed token is stripped" "$(grub_strip_managed "$(printf 'a\thugepages=1\tb')")" "$(printf 'a\tb')"
    check "strip does not expand a glob token" "$(grub_strip_managed 'quiet * hugepages=1')" 'quiet *'
    printf 'GRUB_CMDLINE_LINUX_DEFAULT=%s\n' "'a b'" >"$TMP/g1"
    check "editable check refuses a single-quoted line" "$(grub_cmdline_editable "$TMP/g1" 2>/dev/null && echo yes || echo no)" no
    printf 'GRUB_CMDLINE_LINUX_DEFAULT="a b"\n' >"$TMP/g1"
    check "editable check accepts a double-quoted line" "$(grub_cmdline_editable "$TMP/g1" && echo yes || echo no)" yes
    printf 'GRUB_CMDLINE_LINUX_DEFAULT="a"\nGRUB_CMDLINE_LINUX_DEFAULT="b"\n' >"$TMP/g1"
    check "editable check refuses two assignment lines" "$(grub_cmdline_editable "$TMP/g1" 2>/dev/null && echo yes || echo no)" no
    printf 'GRUB_TIMEOUT=5\n' >"$TMP/g1"
    check "editable check accepts a file without the line" "$(grub_cmdline_editable "$TMP/g1" && echo yes || echo no)" yes
) 2>&1 | while IFS= read -r l; do
    case "$l" in PASS:*) echo "$l" ;; FAIL:*) echo "$l" ;; esac
done | tee "$TMP/sub.out"
PASS=$((PASS + $(grep -c '^PASS' "$TMP/sub.out")))
FAIL=$((FAIL + $(grep -c '^FAIL' "$TMP/sub.out")))

printf 'GRUB edit tests: %d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
