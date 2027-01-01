# shellcheck shell=bash disable=SC1090,SC2034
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
    if [ -s "$ring" ] && [ "$(stat -c %s "$ring" 2>/dev/null || echo 0)" -le "$cap" ]; then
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
            if [ "${lost:-0}" -gt 0 ] && [ "$(stat -c %s "$ring" 2>/dev/null || echo 0)" -le "$cap" ]; then
                ok "log-ring: wrap drops the oldest entries and reports $lost lost lines within the cap"
            else
                bad "log-ring: wrap reports lost lines within the cap (lost=${lost:-0})"
            fi
        else
            bad "log-ring: writer consumes the fed lines within 90s"
        fi
    fi
    _log_ring_journal "$ring" "$cap"
    set_cfg '.logs = "disabled"' soft || bad "log-ring: disable via config + apply"
    if [ ! -e /etc/systemd/system/rigforge-log-ring.service ] && [ ! -e /run/systemd/system/rigforge-log-ring.service ] && ! systemctl is-enabled --quiet rigforge-log-ring.service 2>/dev/null && ! systemctl is-active --quiet rigforge-log-ring.service 2>/dev/null; then
        ok "log-ring: logs=disabled removes the writer and its installed unit"
    else
        bad "log-ring: logs=disabled removes the writer and its installed unit"
    fi
}
_log_ring_emit() {
    sudo python3 -I - "$@" <<'PY'
import socket, sys
sock = socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM)
sock.connect("/run/systemd/journal/socket")
for i in range(int(sys.argv[2])):
    sock.send(("OBJECT_SYSTEMD_UNIT=xmrig.service\nMESSAGE=%s %d %s\n" % (sys.argv[1], i, "x" * 600)).encode())
PY
}
_log_ring_marker() {
    _log_ring_emit "e2e journal marker" 1 && grep -q "e2e journal marker" "$1"
}
_log_ring_journal() {
    local ring="$1" cap="$2" lost
    sudo systemctl stop rigforge-log-ring.service
    sudo rm -f "$ring" "$ring.state.json"
    if ! (
        set +eu
        source "$RIGFORGE"
        RIGFORGE_APPLIANCE=1 LOGS_MODE=enabled LOG_RING_MB=1
        install_log_ring
    ) || ! systemctl cat rigforge-log-ring.service 2>/dev/null | grep -q -- "--source journal --unit xmrig"; then
        bad "log-ring: install the appliance journald writer"
        return 0
    fi
    if ! wait_for 60 2 _log_ring_marker "$ring"; then
        bad "log-ring: journald ring fills from the miner unit's journal"
        return 0
    fi
    ok "log-ring: journald ring fills from the miner unit's journal"
    _log_ring_emit "e2e journal fill" 2500
    if ! wait_for 90 2 grep -q "e2e journal fill 2499 " "$ring"; then
        bad "log-ring: journald writer consumes the fed lines within 90s"
        return 0
    fi
    lost=$(python3 -I -c "import runpy,sys; m=runpy.run_path(sys.argv[1]); print(m['read_ring'](sys.argv[2], 0)[2])" "$HERE/util/log-ring.py" "$ring" 2>/dev/null || echo 0)
    if [ "${lost:-0}" -gt 0 ] && [ "$(stat -c %s "$ring" 2>/dev/null || echo "$((cap + 1))")" -le "$cap" ]; then
        ok "log-ring: journald wrap drops the oldest entries and reports $lost lost lines within the cap"
    else
        bad "log-ring: journald wrap reports lost lines within the cap (lost=${lost:-0})"
    fi
}
