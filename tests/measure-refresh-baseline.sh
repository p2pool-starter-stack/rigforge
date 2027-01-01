#!/usr/bin/env bash
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DEFAULT_SCRIPT="$SCRIPT_DIR/rigforge.sh"

_sorted() {
    printf '%s\n' "$@" | LC_ALL=C sort -n
}

_measure_median() {
    local -a values=()
    local value
    while IFS= read -r value; do
        values+=("$value")
    done < <(_sorted "$@")
    local n=${#values[@]}
    [ "$n" -gt 0 ] || return 1
    if [ $((n % 2)) -eq 1 ]; then
        printf '%s\n' "${values[$((n / 2))]}"
    else
        awk -v a="${values[$((n / 2 - 1))]}" -v b="${values[$((n / 2))]}" 'BEGIN { printf "%.3f", (a + b) / 2 }'
    fi
}

_measure_min() {
    _sorted "$@" | head -n 1
}

_measure_max() {
    _sorted "$@" | tail -n 1
}

_measure_spread() {
    local lo hi
    lo="$(_measure_min "$@")"
    hi="$(_measure_max "$@")"
    awk -v lo="$lo" -v hi="$hi" 'BEGIN { printf "%.3f", hi - lo }'
}

_measure_env() {
    local fixture="$1" path="$2"
    shift 2
    PATH="$path" \
        RIGFORGE_TEST_OVERRIDES=1 RIGFORGE_IMPL=bash RIGFORGE_APPLIANCE=0 SERVICE_NAME=xmrig API_CMD="" RIGFORGE_STATE="" RIGFORGE_LIB="" \
        SYSTEMD_DIR="$fixture/no-hw/systemd" FSTAB="$fixture/no-hw/fstab" LIMITS_CONF="$fixture/no-hw/limits.conf" \
        GRUB_DEFAULT="$fixture/no-hw/grub" GRUB_DROPIN_DIR="$fixture/no-hw/grub.d" GRUB_CFG="$fixture/no-hw/grub.cfg" \
        LOGROTATE_DIR="$fixture/no-hw/logrotate.d" MODULES_LOAD_DIR="$fixture/no-hw/modules-load.d" \
        MODULES_FILE="$fixture/no-hw/modules" NR_HUGEPAGES_FILE="$fixture/no-hw/nr_hugepages" \
        BIN_DIR="$fixture/no-hw/bin-dir" RIGFORGE_BIN="$fixture/no-hw/rigforge-bin" \
        RIGFORGE_PITHEAD_DIR="$fixture/no-hw/pithead" RIGFORGE_BOOT_ID_FILE="$fixture/no-hw/boot-id" \
        RIGFORGE_APPLIANCE_MARKER="$fixture/no-hw/appliance" \
        RIGFORGE_LEGACY_APPLIANCE_UNIT="$fixture/no-hw/legacy-unit" \
        RIGFORGE_EGRESS_AUDIT_BIN="$fixture/no-hw/egress-audit-absent" \
        RIGFORGE_MACHINE_ROLE_FILE="$fixture/no-hw/machine-role" \
        RIGFORGE_PKG_STATE="$fixture/no-hw/pkg-state" RIGFORGE_NET_SYSFS="$fixture/no-hw/net" \
        RIGFORGE_OS_VERSION_FILE="$fixture/no-hw/os-version" RIGFORGE_CGROUP_ROOT="$fixture/no-hw/cgroup" \
        RIGFORGE_PROC_CGROUP="$fixture/no-hw/proc-cgroup" NODE_SYS="$fixture/no-hw/node" \
        RIGFORGE_HOME="$fixture/rig" RIGFORGE_API_DATA="$fixture/rig/data" \
        RIGFORGE_CONTROL_STATE="$fixture/rig/ctl" RIGFORGE_REVISION_KEY="$fixture/rig/revkey" \
        RIGFORGE_CONFIG_META="$fixture/rig/meta.json" \
        MEMINFO="$fixture/no-hw/meminfo" MSR_MODULE_DIR="$fixture/no-hw/msr-module" \
        GOVERNOR_FILE="$fixture/no-hw/governor" HUGEPAGES_1G_NR="$fixture/no-hw/nr_1g" \
        HUGEPAGES_1G_DIR="$fixture/no-hw/hugepages1G" CPUFREQ_MAX="$fixture/no-hw/cpufreq_max" \
        CPU_SYSFS="$fixture/no-hw/cpu" RAPL_DIR="$fixture/no-hw/powercap" DMI_DIR="$fixture/no-hw/dmi" \
        SMT_CONTROL="$fixture/no-hw/smt" LOCKDOWN_FILE="$fixture/no-hw/lockdown" \
        NODE_SYSFS="$fixture/no-hw/node" THERMAL_ZONE="$fixture/no-hw/thermal" \
        HWMON_DIR="$fixture/no-hw/hwmon" CPUINFO="$fixture/no-hw/cpuinfo" \
        DMIDECODE="$fixture/no-hw/dmidecode-absent" RDMSR_BIN="$fixture/no-hw/rdmsr-absent" \
        RIGFORGE_MAC_FILE="$fixture/no-hw/mac" RIGFORGE_CPUINFO="$fixture/no-hw/cpuinfo-identity" \
        "$@"
}

_measure_verb_args() {
    case "$2" in
    "doctor --json") printf '%s\n' "$1" doctor --json ;;
    "apply --dry-run") printf '%s\n' "$1" apply --dry-run ;;
    *) printf '%s\n' "$1" "$2" ;;
    esac
}

_measure_spawns() {
    local script="$1" verb="$2" fixture="$3"
    local -a args=()
    local arg
    while IFS= read -r arg; do
        args+=("$arg")
    done < <(_measure_verb_args "$script" "$verb")
    : >"$fixture/spawns.log"
    local rc=0
    _measure_env "$fixture" "$fixture/bin:$fixture/realbin:$PATH" bash "${args[@]}" </dev/null >"$fixture/count.out" 2>/dev/null || rc=$?
    wc -l <"$fixture/spawns.log" | tr -d ' '
    grep -c '^jq$' "$fixture/spawns.log" || true
    printf '%s\n' "$rc"
}

_measure_one() {
    local script="$1" label="$2" verb="$3" cache="$4" fixture="$5"
    local result counts spawns jq_count
    local -a args=()
    local arg
    while IFS= read -r arg; do
        args+=("$arg")
    done < <(_measure_verb_args "$script" "$verb")
    result="$(
        _measure_env "$fixture" "$fixture/realbin:$PATH" \
            python3 - "$fixture/rss" "${args[@]}" <<'PYEOF'
import os
import resource
import subprocess
import sys
import time

rss_file = sys.argv[1]
args = ["bash"] + sys.argv[2:]
timer = os.path.exists("/usr/bin/time")
if timer:
    args = ["/usr/bin/time", "-f", "%M", "-o", rss_file] + args
start = time.monotonic()
proc = subprocess.run(args, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                      stdin=subprocess.DEVNULL)
wall = time.monotonic() - start
usage = resource.getrusage(resource.RUSAGE_CHILDREN)
cpu = usage.ru_utime + usage.ru_stime
rss = -1
if timer:
    try:
        rss = int(open(rss_file).read().split()[-1])
    except (OSError, ValueError, IndexError):
        rss = -1
print(f"{proc.returncode}\t{wall:.3f}\t{cpu:.3f}\t{rss}")
PYEOF
    )" || return 1
    counts="$(_measure_spawns "$script" "$verb" "$fixture")"
    spawns="$(printf '%s\n' "$counts" | sed -n 1p)"
    jq_count="$(printf '%s\n' "$counts" | sed -n 2p)"
    if [ "${result%%$'\t'*}" != "$(printf '%s\n' "$counts" | sed -n 3p)" ]; then
        result="rc-mismatch$(printf '\t%s' "${result#*$'\t'}")"
    elif [ "$verb" = "doctor --json" ] && ! jq -es 'length == 1' "$fixture/count.out" >/dev/null 2>&1; then
        result="no-report$(printf '\t%s' "${result#*$'\t'}")"
    fi
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$label" "$verb" "$result" "$spawns" "$jq_count" "$cache"
}

_measure_setup_fixture() {
    local root="$1"
    mkdir -p "$root/bin" "$root/realbin" "$root/no-hw" "$root/rig/home" "$root/rig/ctl/changes" "$root/rig/data"
    printf '#!/bin/sh\nprintf %%s %s\n' "'{\"hashrate\":{\"total\":[1234.5,0,0]},\"connection\":{\"pool\":\"h:3333\"}}'" >"$root/realbin/curl"
    for _c in systemctl journalctl dmidecode ip lscpu; do printf '#!/bin/sh\nexit 1\n' >"$root/realbin/$_c"; done
    chmod +x "$root/realbin"/*
    local _c _real
    for _c in jq tr cat dirname basename awk sed head tail cut grep egrep date mv rm mkdir id uname sha256sum shasum getconf wc sort uniq readlink stat touch tee cp ln mktemp sleep xargs find ls nproc hostname env flock seq timeout openssl bc nft ss ps pgrep curl systemctl journalctl dmidecode ip lscpu; do
        _real="$(PATH="$root/realbin:$PATH" command -v "$_c" 2>/dev/null)" || continue
        printf '#!/bin/sh\necho %s >>"%s"\nexec "%s" "$@"\n' "$_c" "$root/spawns.log" "$_real" >"$root/bin/$_c"
        chmod +x "$root/bin/$_c"
    done
    printf '{ "HOME_DIR": "%s/rig/home", "pools": [{"url": "a.example:3333", "pass": "secret-a"}, {"url": "b.example:4444", "pass": "secret-b", "tls": true}], "autotune": "performance", "watchdog": "enabled", "max_temp_c": 85, "rig_id": "rig-1" }\n' "$root" >"$root/rig/config.json"
    printf '%s\n' "0.0.0-test" >"$root/rig/VERSION"
    mkdir -p "$root/rig/home/worker/xmrig/build"
    printf '#!/bin/sh\nexit 0\n' >"$root/rig/home/worker/xmrig/build/xmrig"
    chmod +x "$root/rig/home/worker/xmrig/build/xmrig"
    printf '{"change_id":"s","status":"applied","reason":null}' >"$root/rig/ctl/status.json"
    local i
    for i in $(seq 1 20); do printf '{"change_id":"c%s","status":"applied","reason":null}' "$i" >"$root/rig/ctl/changes/c$i.json"; done
    printf '%s\n' "$root"
}

_measure_rc_ok() {
    case "$1" in
    "doctor --json") [ "$2" = 0 ] || [ "$2" = 1 ] ;;
    *) [ "$2" = 0 ] ;;
    esac
}

_measure_miner() {
    command -v pgrep >/dev/null 2>&1 || {
        printf 'unknown\n'
        return 0
    }
    if pgrep -x xmrig >/dev/null 2>&1; then
        printf 'running\n'
    else
        printf 'not-running\n'
    fi
}

_measure_commit() {
    local dir="$1" sha
    sha="$(git -C "$dir" rev-parse HEAD 2>/dev/null)" || {
        printf 'unknown\n'
        return 0
    }
    if [ -n "$(git -C "$dir" status --porcelain -- rigforge.sh util VERSION tests/measure-refresh-baseline.sh 2>/dev/null)" ]; then
        sha="$sha-dirty"
    fi
    printf '%s\n' "$sha"
}

_measure_drop_caches() {
    [ "$(id -u)" = 0 ] || {
        printf 'measure-refresh-baseline: --cold needs root to drop page cache\n' >&2
        return 1
    }
    sync
    printf '3' >/proc/sys/vm/drop_caches
}

_measure_main() {
    [ "$(uname -s)" = Linux ] || {
        printf 'measure-refresh-baseline: Linux only (got %s)\n' "$(uname -s)" >&2
        return 2
    }
    command -v python3 >/dev/null || {
        printf 'measure-refresh-baseline: python3 is required\n' >&2
        return 2
    }
    command -v jq >/dev/null || {
        printf 'measure-refresh-baseline: jq is required\n' >&2
        return 2
    }
    local reps=5 warmup=1 cache=warm out="" cold=0
    local -a scripts=() labels=()
    while [ $# -gt 0 ]; do
        case "$1" in
        --script)
            scripts+=("$2")
            shift 2
            ;;
        --label)
            labels+=("$2")
            shift 2
            ;;
        --reps)
            reps="$2"
            shift 2
            ;;
        --warmup)
            warmup="$2"
            shift 2
            ;;
        --cold)
            cold=1
            shift
            ;;
        --out)
            out="$2"
            shift 2
            ;;
        *)
            printf 'measure-refresh-baseline: unknown option %s\n' "$1" >&2
            return 2
            ;;
        esac
    done
    if [ "${#scripts[@]}" -eq 0 ]; then
        scripts=("$DEFAULT_SCRIPT")
        [ "${#labels[@]}" -gt 0 ] || labels=("current")
    fi
    [ "${#labels[@]}" -ge "${#scripts[@]}" ] || {
        printf 'measure-refresh-baseline: one --label per --script, in order\n' >&2
        return 2
    }
    [[ "$reps" =~ ^[1-9][0-9]*$ ]] && [[ "$warmup" =~ ^[0-9]+$ ]] || {
        printf 'measure-refresh-baseline: --reps >= 1 and --warmup >= 0\n' >&2
        return 2
    }
    [ "$cold" -eq 0 ] || cache=cold
    local tmp
    tmp="$(mktemp -d)"
    _MEASURE_TMP="$tmp"
    trap 'rm -rf "$_MEASURE_TMP"' EXIT
    local fixture
    fixture="$(_measure_setup_fixture "$tmp/fixture")"
    local -a verbs=("version" "api-refresh" "status" "doctor --json" "apply --dry-run")
    local raw="$tmp/raw.tsv"
    printf 'arm\tverb\trc\twall_s\tcpu_s\tpeak_rss_kib\tspawns\tjq_spawns\tcache\n' >"$raw"
    local rep k j row rc_field commits="" failed=0 i miner
    miner="$(_measure_miner)"
    for i in "${!scripts[@]}"; do
        commits+="$(printf 'commit\t%s\t%s' "${labels[$i]}" "$(_measure_commit "$(dirname "${scripts[$i]}")")")"$'\n'
    done
    local n_arms="${#scripts[@]}" n_verbs="${#verbs[@]}"
    for ((rep = 0; rep < warmup + reps; rep++)); do
        for ((k = 0; k < n_arms; k++)); do
            local idx=$(((k + rep) % n_arms))
            for ((j = 0; j < n_verbs; j++)); do
                local verb="${verbs[$(((j + rep) % n_verbs))]}"
                [ "$rep" -lt "$warmup" ] || [ "$cold" -eq 0 ] || _measure_drop_caches || return 1
                row="$(_measure_one "${scripts[$idx]}" "${labels[$idx]}" "$verb" "$cache" "$fixture")" || return 1
                IFS=$'\t' read -r _ _ rc_field _ <<<"$row"
                _measure_rc_ok "$verb" "$rc_field" || {
                    printf 'measure-refresh-baseline: %s %s exited %s\n' "${labels[$idx]}" "$verb" "$rc_field" >&2
                    failed=1
                }
                if [ "$rep" -ge "$warmup" ]; then printf '%s\n' "$row" >>"$raw"; fi
            done
        done
    done
    miner="$(printf 'miner\t%s\t%s' "$miner" "$(_measure_miner)")"
    local arm verb rss_note
    : >"$tmp/summary.tsv"
    for arm in "${labels[@]}"; do
        for verb in "${verbs[@]}"; do
            awk -F'\t' -v a="$arm" -v v="$verb" 'NR == 1 { next } $1 == a && $2 == v { print $4, $5, $6, $7, $8 }' "$raw" >"$tmp/vals"
            [ -s "$tmp/vals" ] || continue
            local -a walls=() cpus=() rsses=() spawn_counts=() jq_counts=()
            while read -r w c r s jc; do
                walls+=("$w")
                cpus+=("$c")
                rsses+=("$r")
                spawn_counts+=("$s")
                jq_counts+=("$jc")
            done <"$tmp/vals"
            if [ "$(_measure_min "${rsses[@]}")" -lt 0 ]; then
                rss_note="peak_rss_kib unavailable (needs /usr/bin/time)"
            else
                rss_note="$(printf 'peak_rss_kib median=%s spread=%s (min %s max %s)' "$(_measure_median "${rsses[@]}")" "$(_measure_spread "${rsses[@]}")" "$(_measure_min "${rsses[@]}")" "$(_measure_max "${rsses[@]}")")"
            fi
            printf 'SUMMARY\t%s\t%s\t%s\twall_s median=%.3f spread=%.3f (min %.3f max %.3f) cpu_s median=%.3f spread=%.3f (min %.3f max %.3f) %s spawns median=%s spread=%s (min %s max %s) jq_spawns median=%s\n' \
                "$arm" "$verb" "$cache" \
                "$(_measure_median "${walls[@]}")" "$(_measure_spread "${walls[@]}")" "$(_measure_min "${walls[@]}")" "$(_measure_max "${walls[@]}")" \
                "$(_measure_median "${cpus[@]}")" "$(_measure_spread "${cpus[@]}")" "$(_measure_min "${cpus[@]}")" "$(_measure_max "${cpus[@]}")" \
                "$rss_note" \
                "$(_measure_median "${spawn_counts[@]}")" "$(_measure_spread "${spawn_counts[@]}")" "$(_measure_min "${spawn_counts[@]}")" "$(_measure_max "${spawn_counts[@]}")" \
                "$(_measure_median "${jq_counts[@]}")" >>"$tmp/summary.tsv"
        done
    done
    if [ -n "$out" ]; then
        mkdir -p "$(dirname "$out")"
        {
            printf '%s' "$commits"
            printf '%s\n' "$miner"
            cat "$raw"
            cat "$tmp/summary.tsv"
        } >"$out"
    fi
    printf '%s' "$commits"
    printf '%s\n' "$miner"
    cat "$tmp/summary.tsv"
    cat "$raw"
    return "$failed"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    _measure_main "$@"
fi
