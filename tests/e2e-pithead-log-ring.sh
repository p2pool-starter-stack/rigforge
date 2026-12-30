# shellcheck shell=bash
phase_log_ring() {
    phase "log-ring — bounded, redacted ring fills and wraps on this rig (#691)"
    local ring="/run/rigforge-api/log-ring.jsonl" cap=1048576 i
    set_cfg '.logs = "enabled" | .log_ring_mb = 1' soft || {
        bad "log-ring: enable via config + apply"
        return 0
    }
    if ! wait_for 60 2 systemctl is-active --quiet rigforge-log-ring.service; then
        bad "log-ring: writer unit active within 60s of enabling logs"
        return 0
    fi
    ok "log-ring: rigforge-log-ring.service active"
    if ! wait_for 60 2 test -s "$ring"; then
        bad "log-ring: ring file fills within 60s"
        return 0
    fi
    ok "log-ring: ring file fills at $ring"
    if systemctl cat rigforge-log-ring.service 2>/dev/null | grep -q -- "--source journal"; then
        ok "log-ring: appliance journald source selected"
    elif [ -n "$WLOG" ] && [ -f "$WLOG" ]; then
        ok "log-ring: file source selected ($WLOG)"
    else
        bad "log-ring: neither journald nor a worker log found"
    fi
    if [ -s "$ring" ] && [ "$(stat -c %s "$ring" 2>/dev/null || echo 0)" -le $((cap + 8192)) ]; then
        ok "log-ring: ring stays within the 1 MiB cap"
    else
        bad "log-ring: ring exceeds the 1 MiB cap"
    fi
    if python3 -I - "$HERE/util/log-ring.py" "$ring" <<'PY' >/dev/null 2>&1
import runpy, sys
m = runpy.run_path(sys.argv[1])
entries, _, _ = m["read_ring"](sys.argv[2], 0)
seqs = [e["seq"] for e in entries]
assert seqs and seqs == sorted(seqs) and len(set(seqs)) == len(seqs)
PY
    then
        ok "log-ring: entries are JSONL with strictly increasing seq"
    else
        bad "log-ring: ring entries are JSONL with strictly increasing seq"
    fi
    if [ -n "$WLOG" ] && [ -f "$WLOG" ] && systemctl cat rigforge-log-ring.service 2>/dev/null | grep -q -- "--source file"; then
        for i in $(seq 1 2500); do printf 'e2e fill line %s %s\n' "$i" "$(printf 'x%.0s' $(seq 1 600))" >>"$WLOG"; done
        if wait_for 90 2 python3 -I -c "import json,sys; d=json.load(open(sys.argv[1]+'.state.json')); sys.exit(0 if d['total'] >= 2500 else 1)" "$ring"; then
            local lost
            lost=$(python3 -I -c "import runpy,sys; m=runpy.run_path(sys.argv[1]); print(m['read_ring'](sys.argv[2], 0)[2])" "$HERE/util/log-ring.py" "$ring" 2>/dev/null || echo 0)
            if [ "${lost:-0}" -gt 0 ] && [ "$(stat -c %s "$ring" 2>/dev/null || echo 0)" -le $((cap + 8192)) ]; then
                ok "log-ring: wrap drops the oldest entries and reports $lost lost lines within the cap"
            else
                bad "log-ring: wrap reports lost lines within the cap (lost=${lost:-0})"
            fi
        else
            bad "log-ring: writer consumes the fed lines within 90s"
        fi
    fi
    set_cfg '.logs = "disabled"' soft || bad "log-ring: disable via config + apply"
    if ! systemctl is-enabled --quiet rigforge-log-ring.service 2>/dev/null && ! systemctl is-active --quiet rigforge-log-ring.service 2>/dev/null; then
        ok "log-ring: logs=disabled removes the writer"
    else
        bad "log-ring: logs=disabled removes the writer"
    fi
}
