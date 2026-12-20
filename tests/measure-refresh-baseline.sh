#!/usr/bin/env bash
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DEFAULT_SCRIPT="$SCRIPT_DIR/rigforge.sh"

_sorted() {
    printf '%s\n' "$@" | LC_ALL=C sort -n
}

_measure_median() {
    local -a values
    mapfile -t values < <(_sorted "$@")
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

_measure_one() {
    local script="$1" label="$2" verb="$3" shift_cache="$4" fixture="$5" log="$6" out_dir="$7"
    local result
    : >"$log"
    result="$(
        PATH="$fixture/bin:$fixture/realbin:$PATH" \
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
            python3 - "$script" "$verb" "$out_dir" "$shift_cache" <<'PYEOF'
import resource
import subprocess
import sys
import time

script, verb, out_dir, shift_cache = sys.argv[1:5]
start = time.monotonic()
args = [script, verb] if verb != "doctor --json" else [script, "doctor", "--json"]
if verb == "apply --dry-run":
    args = [script, "apply", "--dry-run"]
proc = subprocess.run(args, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                      stdin=subprocess.DEVNULL)
wall = time.monotonic() - start
usage = resource.getrusage(resource.RUSAGE_CHILDREN)
cpu = usage.ru_utime + usage.ru_stime
print(f"rc={proc.returncode}\twall_s={wall:.3f}\tcpu_s={cpu:.3f}\tpeak_rss_kib={usage.ru_maxrss}")
PYEOF
    )" || return 1
    local rc wall cpu rss spawns jq_count f_rc f_wall f_cpu f_rss
    IFS=$'\t' read -r f_rc f_wall f_cpu f_rss <<<"$result"
    rc="${f_rc#rc=}"
    wall="${f_wall#wall_s=}"
    cpu="${f_cpu#cpu_s=}"
    rss="${f_rss#peak_rss_kib=}"
    spawns="$(wc -l <"$log" | tr -d ' ')"
    jq_count="$(grep -c '^jq$' "$log" || true)"
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$label" "$verb" "$rc" "$wall" "$cpu" "$rss" "$spawns" "$jq_count" "$shift_cache"
}

_measure_setup_fixture() {
    local root="$1"
    mkdir -p "$root/bin" "$root/realbin" "$root/no-hw" "$root/rig/home" "$root/rig/ctl/changes" "$root/rig/data"
    printf '#!/bin/sh\nprintf %%s %s\n' "'{\"hashrate\":{\"total\":[1234.5,0,0]},\"connection\":{\"pool\":\"h:3333\"}}'" >"$root/realbin/curl"
    for _c in systemctl journalctl dmidecode ip lscpu; do printf '#!/bin/sh\nexit 1\n' >"$root/realbin/$_c"; done
    chmod +x "$root/realbin"/*
    local _c _real
    for _c in jq tr cat dirname basename awk sed head tail cut grep egrep date mv rm mkdir id uname sha256sum shasum getconf wc sort uniq readlink stat touch tee cp ln mktemp sleep xargs find ls nproc hostname env flock curl systemctl journalctl dmidecode ip lscpu; do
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
    [ "${#scripts[@]}" -gt 0 ] || scripts=("$DEFAULT_SCRIPT")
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
    {
        local rep verb idx
        for ((rep = 0; rep < warmup + reps; rep++)); do
            for idx in "${!scripts[@]}"; do
                for verb in "${verbs[@]}"; do
                    [ "$rep" -lt "$warmup" ] || [ "$cold" -eq 0 ] || _measure_drop_caches || return 1
                    local row
                    row="$(_measure_one "${scripts[$idx]}" "${labels[$idx]}" "$verb" "$cache" "$fixture" "$fixture/spawns.log" "$fixture/rig/data")" || return 1
                    if [ "$rep" -ge "$warmup" ]; then printf '%s\n' "$row" >>"$raw"; fi
                done
            done
        done
    } >"$tmp/summary.tsv"
    local arm verb
    for arm in "${labels[@]}"; do
        for verb in "${verbs[@]}"; do
            awk -F'\t' -v a="$arm" -v v="$verb" 'NR == 1 { next } $1 == a && $2 == v { print $4, $5, $6, $7, $8 }' "$raw" >"$tmp/vals"
            [ -s "$tmp/vals" ] || continue
            local -a walls=() cpus=() rsses=() spawn_counts=() jq_counts=()
            while read -r w c r s j; do
                walls+=("$w")
                cpus+=("$c")
                rsses+=("$r")
                spawn_counts+=("$s")
                jq_counts+=("$j")
            done <"$tmp/vals"
            printf 'SUMMARY\t%s\t%s\t%s\twall_s median=%.3f spread=%.3f (min %.3f max %.3f) cpu_s median=%.3f spread=%.3f (min %.3f max %.3f) peak_rss_kib median=%s spread=%s (min %s max %s) spawns median=%s spread=%s (min %s max %s) jq_spawns median=%s\n' \
                "$arm" "$verb" "$cache" \
                "$(_measure_median "${walls[@]}")" "$(_measure_spread "${walls[@]}")" "$(_measure_min "${walls[@]}")" "$(_measure_max "${walls[@]}")" \
                "$(_measure_median "${cpus[@]}")" "$(_measure_spread "${cpus[@]}")" "$(_measure_min "${cpus[@]}")" "$(_measure_max "${cpus[@]}")" \
                "$(_measure_median "${rsses[@]}")" "$(_measure_spread "${rsses[@]}")" "$(_measure_min "${rsses[@]}")" "$(_measure_max "${rsses[@]}")" \
                "$(_measure_median "${spawn_counts[@]}")" "$(_measure_spread "${spawn_counts[@]}")" "$(_measure_min "${spawn_counts[@]}")" "$(_measure_max "${spawn_counts[@]}")" \
                "$(_measure_median "${jq_counts[@]}")"
        done
    done
    if [ -n "$out" ]; then
        mkdir -p "$(dirname "$out")"
        {
            local i
            for i in "${!scripts[@]}"; do
                printf 'commit\t%s\t%s\n' "${labels[$i]}" "$(git -C "$(dirname "${scripts[$i]}")" rev-parse HEAD 2>/dev/null || printf 'unknown')"
            done
            cat "$raw"
            cat "$tmp/summary.tsv"
        } >"$out"
    fi
    cat "$tmp/summary.tsv"
    cat "$raw"
    return 0
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    _measure_main "$@"
fi
