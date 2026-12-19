#!/usr/bin/env bash

THREAD_PROFILE_SAVED="" THREAD_PROFILE_OVERRIDES="" THREAD_PROFILE_EXISTED=0 THREAD_PROFILE_DROPIN=""

thread_profile_restrict_off() {
    [ -n "$THREAD_PROFILE_DROPIN" ] || return 0
    rm -f "$THREAD_PROFILE_DROPIN" || {
        printf 'thread-profile: restricted CPU drop-in retained at %s\n' "$THREAD_PROFILE_DROPIN" >&2
        return 1
    }
    rmdir "${THREAD_PROFILE_DROPIN%/*}" 2>/dev/null || true
    systemctl daemon-reload || return 1
    "$RIGFORGE" restart >/dev/null 2>&1 || return 1
    THREAD_PROFILE_DROPIN=""
}

thread_profile_restore() {
    local dropin_fail=0
    if [ -n "$THREAD_PROFILE_DROPIN" ]; then
        thread_profile_restrict_off || dropin_fail=1
    fi
    [ -n "$THREAD_PROFILE_SAVED" ] || return "$dropin_fail"
    if [ "$THREAD_PROFILE_EXISTED" = 1 ]; then
        cp -p "$THREAD_PROFILE_SAVED/overrides.json" "$THREAD_PROFILE_OVERRIDES" || {
            printf 'thread-profile: tuning restoration failed; snapshot retained at %s\n' "$THREAD_PROFILE_SAVED" >&2
            return 1
        }
    else
        rm -f "$THREAD_PROFILE_OVERRIDES" || return 1
    fi
    if ! rm -r "$THREAD_PROFILE_SAVED"; then
        printf 'thread-profile: tuning restored; temporary snapshot retained at %s\n' "$THREAD_PROFILE_SAVED" >&2
    fi
    THREAD_PROFILE_SAVED=""
    return "$dropin_fail"
}

thread_profile_count() {
    local data count token deadline=$((SECONDS + 120))
    token=$(jq -r '.ACCESS_TOKEN // empty' "$CFG") || return 1
    while [ "$SECONDS" -lt "$deadline" ]; do
        if data=$(_control_curl "$token" -fsS --max-time 5 http://127.0.0.1:8080/2/backends 2>/dev/null) &&
            count=$(printf '%s' "$data" | jq -er '[.[] | select(.type == "cpu" and .algo == "rx/0") | .threads | select(type == "array") | length] | select(length == 1) | .[0] | select(. > 0)'); then
            printf '%s\n' "$count"
            return 0
        fi
        sleep 2
    done
    return 1
}

thread_profile_check() {
    local label="$1" want="$2" got
    "$RIGFORGE" start >/dev/null 2>&1 || return 1
    got=$(thread_profile_count) || {
        bad "$label: no running RandomX CPU profile within 120s"
        return 1
    }
    if [ "$got" = "$want" ]; then
        ok "$label: XMRig runs $want thread(s)"
    else
        bad "$label: XMRig runs $got thread(s), expected $want"
    fi
}

thread_profile_affinity_check() {
    local label="$1" lo="$2" hi="$3" token data out
    token=$(jq -r '.ACCESS_TOKEN // empty' "$CFG") || return 1
    data=$(_control_curl "$token" -fsS --max-time 5 http://127.0.0.1:8080/2/backends 2>/dev/null) || {
        bad "$label: cannot read the running thread affinities"
        return 1
    }
    out=$(printf '%s' "$data" | jq -r --argjson lo "$lo" --argjson hi "$hi" '[.[] | select(.type == "cpu" and .algo == "rx/0") | .threads[] | .affinity | select(type == "number" and . >= 0 and (. < $lo or . > $hi))] | map(tostring) | join(",")') || {
        bad "$label: cannot parse the running thread affinities"
        return 1
    }
    if [ -z "$out" ]; then
        ok "$label: every pinned thread is inside CPUs $lo-$hi"
    else
        bad "$label: threads are pinned outside CPUs $lo-$hi: $out"
    fi
}

thread_profile_restricted_service() {
    local unit="$1" systemd_dir="$2" auto="$3" total n lo hi dropin restricted effective
    total=$(nproc 2>/dev/null) || {
        skip "restricted service cap: nproc is unavailable on this host"
        return 0
    }
    n=$((total / 2))
    if [ "$n" -lt 2 ]; then
        skip "restricted service cap: host has $total CPU(s), restricting needs at least 4"
        return 0
    fi
    if [ "$auto" -le "$n" ]; then
        skip "restricted service cap: auto-selection ($auto) is not above the restricted set ($n)"
        return 0
    fi
    hi=$((total - 1))
    lo=$((total - n))
    dropin="$systemd_dir/${unit}.service.d/e2e-thread-profile.conf"
    [ ! -e "$dropin" ] || die "thread-profile refuses an existing $dropin"
    mkdir -p "${dropin%/*}" || die "cannot create ${dropin%/*}"
    THREAD_PROFILE_DROPIN="$dropin"
    printf '[Service]\nAllowedCPUs=%d-%d\n' "$lo" "$hi" >"$dropin" || die "cannot write $dropin"
    systemctl daemon-reload || die "systemd daemon-reload failed"
    cp "$THREAD_PROFILE_SAVED/base.json" "$THREAD_PROFILE_OVERRIDES" || die "cannot reset tuning overrides"
    chmod 600 "$THREAD_PROFILE_OVERRIDES"
    set_cfg '.threads = ""'
    "$RIGFORGE" restart >/dev/null 2>&1 || die "cannot restart ${unit}.service with the restricted CPU set"
    restricted=$(systemctl show "${unit}.service" -p AllowedCPUs --value 2>/dev/null) || restricted=""
    effective=$(systemctl show "${unit}.service" -p EffectiveCPUs --value 2>/dev/null) || effective=""
    if [ -z "$restricted" ] || [ -z "$effective" ]; then
        skip "restricted service cap: systemd reports no effective CPU set for ${unit}.service"
        thread_profile_restrict_off
        return 0
    fi
    thread_profile_check "restricted service auto-selection" "$n"
    thread_profile_affinity_check "restricted service auto-selection" "$lo" "$hi"
    set_cfg ".threads = $((n + 2))"
    thread_profile_check "cap above auto-selection (restricted service)" "$n"
    thread_profile_affinity_check "cap above auto-selection (restricted service)" "$lo" "$hi"
    thread_profile_restrict_off
}

phase_thread_profile() {
    phase "thread-profile — XMRig enforces auto-selection and the configured ceiling"
    local root unit systemd_dir auto high tmp
    {
        read -r root
        read -r unit
        read -r systemd_dir
    } < <(
        # shellcheck disable=SC1090
        source "$RIGFORGE"
        export CONFIG_JSON="$CFG"
        parse_config >/dev/null
        printf '%s\n%s\n%s\n' "$WORKER_ROOT" "${SERVICE_NAME:-xmrig}" "${SYSTEMD_DIR:-/etc/systemd/system}"
    ) || die "cannot resolve configured worker root"
    THREAD_PROFILE_OVERRIDES="$root/tune-overrides.json"
    [ ! -L "$THREAD_PROFILE_OVERRIDES" ] || die "thread-profile refuses symlinked tuning overrides"
    THREAD_PROFILE_SAVED=$(mktemp -d)
    if [ -e "$THREAD_PROFILE_OVERRIDES" ]; then
        THREAD_PROFILE_EXISTED=1
        cp -p "$THREAD_PROFILE_OVERRIDES" "$THREAD_PROFILE_SAVED/overrides.json" || die "cannot snapshot tuning overrides"
        jq 'del(.cpu.rx)' "$THREAD_PROFILE_OVERRIDES" >"$THREAD_PROFILE_SAVED/base.json" || die "invalid tuning overrides"
    else
        printf '{}\n' >"$THREAD_PROFILE_SAVED/base.json"
    fi
    cp "$THREAD_PROFILE_SAVED/base.json" "$THREAD_PROFILE_OVERRIDES"
    chmod 600 "$THREAD_PROFILE_OVERRIDES"
    set_cfg '.threads = ""'
    "$RIGFORGE" start >/dev/null 2>&1
    auto=$(thread_profile_count) || die "cannot observe XMRig auto-selection"
    [ "$auto" -gt 1 ] || die "thread-profile requires XMRig auto-selection above one thread"
    ok "uncapped XMRig auto-selection observed"
    high=$((auto + 2))
    set_cfg '.threads = 1'
    thread_profile_check "cap below auto-selection" 1
    set_cfg ".threads = $high"
    thread_profile_check "cap above auto-selection" "$auto"
    tmp="$THREAD_PROFILE_SAVED/tuned.json"
    jq --argjson count "$((auto + 1))" '.cpu.rx = {mode: 0, threads: $count, max_threads_cnt: $count, intensity: 1, affinity: -1}' "$THREAD_PROFILE_SAVED/base.json" >"$tmp"
    cp "$tmp" "$THREAD_PROFILE_OVERRIDES"
    chmod 600 "$THREAD_PROFILE_OVERRIDES"
    set_cfg ".threads = $high"
    thread_profile_check "tuned count cannot raise auto-selection" "$auto"
    jq '.cpu.rx = {mode: 0, threads: 1, max_threads_cnt: 1, intensity: 1, affinity: -1}' "$THREAD_PROFILE_SAVED/base.json" >"$tmp"
    cp "$tmp" "$THREAD_PROFILE_OVERRIDES"
    chmod 600 "$THREAD_PROFILE_OVERRIDES"
    set_cfg ".threads = $high"
    thread_profile_check "tuned count below auto-selection" 1
    thread_profile_restricted_service "$unit" "$systemd_dir" "$auto"
}
