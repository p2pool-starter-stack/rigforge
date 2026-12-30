# shellcheck shell=bash disable=SC1090,SC2034,SC2329
echo "== unit: bounded log ring writer (#691) =="
LR_MOD="$ROOT/util/log-redact.py"
[ -f "$ROOT/util/log-ring.py" ] && ok "util/log-ring.py exists (#691)" || bad "util/log-ring.py is missing" ""
[ -f "$ROOT/systemd/rigforge-log-ring.service.template" ] && ok "rigforge-log-ring.service.template exists (#691)" || bad "rigforge-log-ring.service.template is missing" ""
if ! command -v python3 >/dev/null 2>&1; then
    echo "  SKIP: python3 not present; the log-ring harness runs in the other CI jobs (#691)"
elif [ -f "$ROOT/util/log-ring.py" ]; then
    LR_OUT="$(mktemp -d "$SANDBOX/lr691.XXXXXX")"
    lr_rc=0
    python3 -I "$ROOT/tests/test-log-ring.py" "$ROOT/util/log-ring.py" "$LR_OUT" 2>"$LR_OUT/err" || lr_rc=$?
    if [ "$lr_rc" -eq 0 ]; then ok "log-ring harness ran to completion (#691)"; else bad "log-ring harness exited $lr_rc (#691)" "$(tail -n 3 "$LR_OUT/err" 2>/dev/null)"; fi
    if [ -s "$LR_OUT/results" ]; then
        while IFS=$'\t' read -r lr_v lr_label; do
            if [ "$lr_v" = ok ]; then ok "$lr_label"; else bad "$lr_label" ""; fi
        done <"$LR_OUT/results"
    else
        bad "log-ring harness produced no results (#691)" "$(tail -n 3 "$LR_OUT/err" 2>/dev/null)"
    fi
fi
run_lr() {
    (
        source "$SCRIPT"
        OS_TYPE=Linux
        SYSTEMD_DIR="$LR_SANDBOX"
        WORKER_ROOT="$LR_SANDBOX/worker"
        LOGS_MODE="$1"
        RIGFORGE_APPLIANCE="$2"
        LOG_RING_MB=2
        SERVICE_NAME=xmrig
        set +e
        PATH="$STUBS:$PATH" install_log_ring 2>&1
    )
}
LR_SANDBOX="$(mktemp -d "$SANDBOX/lr691sh.XXXXXX")"
echo stale >"$LR_SANDBOX/rigforge-log-ring.service"
run_lr disabled 0 >/dev/null 2>&1
[ ! -f "$LR_SANDBOX/rigforge-log-ring.service" ] && ok "logs=disabled installs nothing and removes a stale unit (#691)" || bad "logs=disabled left rigforge-log-ring.service behind (#691)" ""
if command -v envsubst >/dev/null 2>&1; then
    run_lr enabled 0 >/dev/null 2>&1
    lr_unit="$(cat "$LR_SANDBOX/rigforge-log-ring.service" 2>/dev/null)"
    assert_contains "logs=enabled renders the file-source unit (#691)" "$lr_unit" "--source file --file $LR_SANDBOX/worker/xmrig.log"
    assert_contains "log-ring unit restarts on failure (#691)" "$lr_unit" "Restart=on-failure"
    assert_contains "log-ring unit shares RuntimeDirectory=rigforge-api (#691)" "$lr_unit" "RuntimeDirectory=rigforge-api"
    assert_contains "log-ring unit bounds the ring to log_ring_mb MiB (#691)" "$lr_unit" "--max-bytes 2097152"
    run_lr enabled 1 >/dev/null 2>&1
    assert_contains "appliance logs=enabled renders the journald source (#691)" "$(cat "$LR_SANDBOX/rigforge-log-ring.service" 2>/dev/null)" "--source journal --unit xmrig"
else
    echo "  skipped: envsubst absent, log-ring unit rendering not checked"
fi
lr691_cfg() { (source "$SCRIPT" && CONFIG_JSON="$1" SCRIPT_DIR="$ROOT" && set +e && parse_config 2>&1 && printf 'mode=%s mb=%s\n' "${LOGS_MODE:-}" "${LOG_RING_MB:-}"); }
lr691_doctor() { (
    lr691_rc=$2
    source "$SCRIPT" && CONFIG_JSON="$1" && systemctl() { return "$lr691_rc"; } && _log_ring_doctor 2>&1
); }
c="$(mkconf lr691_logs_bad "{ $POOL, \"logs\": \"maybe\" }")"
assert_contains "an unknown logs value is refused (#691)" "$(lr691_cfg "$c")" 'Invalid "logs" value'
for mb in 0 65; do
    c="$(mkconf "lr691_mb_$mb" "{ $POOL, \"logs\": \"enabled\", \"log_ring_mb\": $mb }")"
    assert_contains "log_ring_mb $mb is refused, the range is 1-64 (#691)" "$(lr691_cfg "$c")" "log_ring_mb must be a whole number of MB, 1-64"
done
c="$(mkconf lr691_mb_ok "{ $POOL, \"logs\": \"enabled\", \"log_ring_mb\": 64 }")"
assert_contains "logs enabled with log_ring_mb 64 parses (#691)" "$(lr691_cfg "$c")" "mode=enabled mb=64"
c="$(mkconf lr691_doc_on "{ $POOL, \"logs\": \"enabled\" }")"
assert_contains "doctor reports an active log-ring writer (#691)" "$(lr691_doctor "$c" 0)" "log-ring writer is active"
assert_contains "doctor warns when the log-ring writer is down (#691)" "$(lr691_doctor "$c" 3)" "log-ring writer is not active"
c="$(mkconf lr691_doc_off "{ $POOL }")"
assert_eq "doctor is silent when logs are disabled (#691)" "$(lr691_doctor "$c" 0)" ""
