#!/usr/bin/env bash
# shellcheck disable=SC2154
redact_runner_temp() {
    local line
    while IFS= read -r line || [ -n "$line" ]; do
        if [ -n "${RUNNER_TEMP:-}" ]; then line=${line//"$RUNNER_TEMP"/<runner-temp>}; fi
        printf '%s\n' "$line"
    done
}
capture_journal() {
    sudo journalctl -u rigforge-api.service --no-pager --no-hostname | tee "$TEST_DIR/journal.log" >/dev/null
}
report_failure() {
    local token
    printf 'stock-home failure: stage=%s line=%s setup_rc=%s apply_rc=%s http_code=%s\n' "$stage" "$1" "$setup_rc" "$apply_rc" "$http_code" >&2
    token=$(od -An -N16 -tx1 /dev/urandom 2>/dev/null | tr -d ' \n') || token=
    if [[ "$token" =~ ^[0-9a-f]{32}$ ]]; then
        printf '::stop-commands::%s\n' "$token" >&2
    else
        token=
        printf 'diagnostic log tails withheld: no workflow-command token\n' >&2
    fi
    for diagnostic_log in setup.log apply.log failed-apply.log recovered-apply.log start-limit.log control-enable.log control-disable.log journal.log cleanup.log; do
        if [ -n "$token" ] && [ -s "$TEST_DIR/$diagnostic_log" ]; then
            printf '%s tail:\n' "$diagnostic_log" >&2
            tail -n 40 "$TEST_DIR/$diagnostic_log" 2>/dev/null | redact_runner_temp >&2 || printf '%s tail unreadable\n' "$diagnostic_log" >&2
        fi
        for marker in 'Permission denied' 'command not found' 'rigforge aborted' 'Failed to' 'does not exist' 'Could not resolve' 'Unable to locate package' 'CMake Error' 'fatal:'; do
            if grep -Fq "$marker" "$TEST_DIR/$diagnostic_log" 2>/dev/null; then printf '%s diagnostic: %s\n' "$diagnostic_log" "$marker" >&2; fi
        done
    done
    if [ -n "$token" ]; then printf '::%s::\n' "$token" >&2; fi
    systemctl show rigforge-api.service rigforge-api-refresh.timer rigforge-api-refresh.service rigforge-control.service xmrig.service -p Id -p ActiveState -p SubState -p Result -p ExecMainStatus >&2 || true
}
exec 3>&2
trap 'report_failure "$LINENO" 2>&3' ERR
