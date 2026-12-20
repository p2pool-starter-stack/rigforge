# shellcheck shell=bash disable=SC1090,SC2034,SC2329
echo "== unit: control_update — a staged update hands off to the image updater and records a verdict that outlives the reboot (#957) =="
CU_PY=$(PATH="${PATH//"$STUBS":/}" command -v python3 || true)
cu_stub() {
    cat >"$1/pithead/pithead" <<'EOF'
#!/bin/bash
echo "$*" >>"$CU_DIR/args"
now=$(date +%s)
w() { printf '{"state":"%s","from":"2.0.3","to":"2.0.5","ts":%s%s}\n' "$1" "$now" "${2:-}" >rig-update.json; }
case "$CU_MODE" in
pending) w pending ;;
pendingfail)
    w pending
    exit 1
    ;;
refused)
    w refused ',"reason":"not enough free space on /data/x for host.example"'
    exit 1
    ;;
silent0) ;;
silent1) exit 3 ;;
hang) sleep 5 ;;
die) kill -TERM "$CU_SELF" ;;
diepending)
    w pending
    kill -TERM "$CU_SELF"
    sleep 1
    ;;
esac
exit 0
EOF
    chmod +x "$1/pithead/pithead"
}
cu_run() {
    local d="$SANDBOX/cu-run" body="$1" mode="$2"
    [ "${CU_KEEP:-}" = 1 ] || {
        rm -rf "$d"
        mkdir -p "$d/state/spool" "$d/pithead" "$d/worker"
    }
    mkdir -p "$d/state/spool" "$d/pithead" "$d/worker"
    rm -rf "$SANDBOX/cu-proc"
    mkdir -m 700 "$SANDBOX/cu-proc"
    [ "${CU_NOSTUB:-}" = 1 ] || cu_stub "$d"
    : >"$d/args"
    if [ "$body" != none ]; then
        printf '%s\n' "$body" >"$d/state/spool/update-${CU_CID:-abc123def4567890}.json"
        touch -d "@$(($(date +%s) - ${CU_AGE:-0}))" "$d/state/spool/update-${CU_CID:-abc123def4567890}.json"
    fi
    (
        source "$SCRIPT"
        OS_TYPE=Linux
        SCRIPT_DIR="$d"
        RIGFORGE_CONTROL_STATE="$d/state"
        RIGFORGE_CONTROL_LOCK="$d/lock"
        RIGFORGE_CONTROL_PROCESSING="$SANDBOX/cu-proc"
        RIGFORGE_PITHEAD_DIR="$d/pithead"
        RIGFORGE_APPLIANCE="${CU_APPLIANCE:-1}"
        CONTROL_UPDATE_SETTLE_SLEEP=0
        CONTROL_UPDATE_SETTLE_TRIES="${CU_TRIES:-2}"
        export CU_DIR="$d" CU_MODE="$mode" CU_SELF="$BASHPID"
        set +e
        PATH="$STUBS:$PATH" control_update >/dev/null 2>&1
    )
    cat "$d/state/update-status.json" 2>/dev/null
}
cu_view() {
    [ -n "$CU_PY" ] || return 0
    "$CU_PY" -c 'import json, runpy, sys; c, _, o = runpy.run_path(sys.argv[1])["update_status_response"](sys.argv[2]); print(json.dumps(o))' "$ROOT/util/control-guard.py" "$SANDBOX/cu-run/state"
}
cu_args() { cat "$SANDBOX/cu-run/args" 2>/dev/null | tr '\n' '|'; }
cu_spool() { ls "$SANDBOX/cu-run/state/spool" | wc -l | tr -d ' '; }

s="$(cu_run '{"tag":"v2.0.5","coordinator_version":"2.0.5"}' pending)"
assert_eq "update: the handoff runs pithead rig-update install with the staged tag and ceiling" "$(cu_args)" "rig-update install --tag v2.0.5 --max-version 2.0.5|"
assert_eq "update: a verified handoff records started with the pending verdict, never a terminal state" "$(printf '%s' "$s" | jq -r '[.status, .update.state, .update.from, .update.to, .verb, .change_id] | join("|")')" "started|pending|2.0.3|2.0.5|update|abc123def4567890"
assert_contains "update: the pending record says the verdict follows the boot" "$s" "the verdict is recorded after the boot"
assert_eq "update: the staged intent is consumed and the in-flight marker removed" "$(cu_spool)|$([ -e "$SANDBOX/cu-run/state/active-update" ] && echo left || echo gone)" "0|gone"
assert_eq "update: the change history carries the same record for the id the receiver returned" "$(jq -r .status "$SANDBOX/cu-run/state/changes/abc123def4567890.json")" "started"
if [ -n "$CU_PY" ]; then
    v="$(cu_view)"
    assert_eq "update: GET /update/status serves the pending record with its verdict and no refusal text" "$(printf '%s' "$v" | jq -r '[.status, .update.state, .update.to, (.reason | type)] | join("|")')" "started|pending|2.0.5|string"
fi
s="$(cu_run '{}' pending)"
assert_eq "update: with no tag and no ceiling the handoff passes neither flag" "$(cu_args)" "rig-update install|"
s="$(cu_run '{"tag":"v2.0.5"}' pendingfail)"
assert_eq "update: a pending verdict with a failed reboot stays non-terminal and says to reboot" "$(printf '%s' "$s" | jq -r '[.status, .update.state] | join("|")')" "started|pending"
assert_contains "update: the unconfirmed reboot is named" "$s" "did not confirm the reboot"

s="$(cu_run '{"tag":"v2.0.5"}' refused)"
assert_eq "update: an updater refusal is recorded as rejected with the updater's state" "$(printf '%s' "$s" | jq -r '[.status, .update.state, .update.to] | join("|")')" "rejected|refused|2.0.5"
assert_eq "update: the updater's own free-text reason, with its path and host, never reaches the record" "$(printf '%s' "$s" | grep -c -e '/data/x' -e 'host.example' -e 'free space')" "0"
assert_contains "update: the refusal points at the journal" "$s" "journalctl -u rigforge-control-update"
if [ -n "$CU_PY" ]; then
    assert_eq "update: the refusal reason is one the status route serves" "$(cu_view | jq -r '.reason != null')" "true"
fi
printf '{"state":"rolled_back","from":"2.0.2","to":"2.0.3","ts":1000,"reason":"old"}\n' >"$SANDBOX/cu-stale.json"
cu_stale_run() {
    local d="$SANDBOX/cu-run"
    rm -rf "$d"
    mkdir -p "$d/state/spool" "$d/pithead"
    cp "$SANDBOX/cu-stale.json" "$d/pithead/rig-update.json"
    CU_KEEP=1 cu_run '{}' "$1"
}
s="$(cu_stale_run silent1)"
assert_eq "update: a stale verdict from an earlier run is never taken as this run's" "$(printf '%s' "$s" | jq -r '[.status, (.update // "none" | tostring)] | join("|")')" "failed|none"
s="$(cu_run '{}' silent0)"
assert_eq "update: an updater that exits 0 without recording a pending update is failed, not applied" "$(printf '%s' "$s" | jq -r .status)" "failed"
assert_contains "update: the silent exit says so" "$s" "finished without recording a pending update"
s="$(CONTROL_UPDATE_TIMEOUT=1 cu_run '{}' hang)"
assert_eq "update: an updater that outlives its bound is failed" "$(printf '%s' "$s" | jq -r .status)" "failed"
assert_contains "update: the bound is named" "$s" "did not finish within 1 seconds"
if [ -n "$CU_PY" ]; then
    assert_eq "update: the timeout reason is one the status route serves" "$(cu_view | jq -r '.reason != null')" "true"
fi

s="$(CU_APPLIANCE=0 cu_run '{"tag":"v2.0.5"}' pending)"
assert_eq "update: a DIY rig refuses the staged intent, never invokes the updater and drains the spool" "$(printf '%s' "$s" | jq -r .status)|$(wc -c <"$SANDBOX/cu-run/args" | tr -d ' ')|$(cu_spool)" "rejected|0|0"
assert_contains "update: the DIY refusal names the git upgrade path" "$s" "git upgrade path"
if [ -n "$CU_PY" ]; then
    assert_eq "update: the DIY refusal reason is one the status route serves" "$(cu_view | jq -r '.reason != null')" "true"
fi
s="$(CU_NOSTUB=1 cu_run '{}' pending)"
assert_eq "update: an appliance without pithead refuses and records why" "$(printf '%s' "$s" | jq -r .status)" "rejected"
assert_contains "update: the missing updater is named" "$s" "carries no pithead updater"

cu_bad() {
    local s
    s="$(cu_run "$1" pending)"
    assert_eq "update: $2 is refused as malformed, never handed to the updater" "$(printf '%s' "$s" | jq -r .status)|$(wc -c <"$SANDBOX/cu-run/args" | tr -d ' ')|$(cu_spool)" "rejected|0|0"
}
cu_bad '{"url":"https://example.invalid/x"}' "an unknown field"
cu_bad '{"tag":"v2.0"}' "a short tag"
cu_bad '{"tag":"2.0.5"}' "a tag without the v"
cu_bad '{"tag":"--help"}' "an option-shaped tag"
cu_bad '{"tag":"v2.0.5 --x"}' "a tag with trailing words"
cu_bad '{"tag":5}' "a non-string tag"
cu_bad '{"coordinator_version":"1.2.3.4"}' "a four-part ceiling"
cu_bad '{"coordinator_version":"v1.2.3"}' "a ceiling with a v"
cu_bad '[]' "a non-object body"
cu_bad 'not json' "a body that is not JSON"
s="$(CU_AGE=3600 cu_run '{"tag":"v2.0.5"}' pending)"
assert_eq "update: a request accepted more than ten minutes ago expires and is never handed off" "$(printf '%s' "$s" | jq -r .status)|$(wc -c <"$SANDBOX/cu-run/args" | tr -d ' ')" "rejected|0"
assert_contains "update: the expiry says why" "$s" "expired after waiting more than 600 seconds"

s="$(CU_CID=ZZZZZZZZZZZZZZZZ cu_run '{}' pending)"
assert_eq "update: a staged intent with a malformed change id is dropped, never handed off" "$s|$(wc -c <"$SANDBOX/cu-run/args" | tr -d ' ')|$(cu_spool)|$([ -e "$SANDBOX/cu-run/state/active-update" ] && echo left || echo gone)" "|0|0|gone"
s="$(CU_CID=abc123def4567890 cu_run none pending)"
printf '{"update_check":true}\n' >"$SANDBOX/cu-run/state/spool/update-check-abc123def4567890.json"
printf '{}\n' >"$SANDBOX/cu-run/state/spool/update-abc.json"
(
    source "$SCRIPT"
    OS_TYPE=Linux
    RIGFORGE_CONTROL_STATE="$SANDBOX/cu-run/state"
    RIGFORGE_CONTROL_LOCK="$SANDBOX/cu-run/lock"
    RIGFORGE_CONTROL_PROCESSING="$SANDBOX/cu-proc"
    RIGFORGE_PITHEAD_DIR="$SANDBOX/cu-run/pithead"
    RIGFORGE_APPLIANCE=1
    set +e
    PATH="$STUBS:$PATH" control_update >/dev/null 2>&1
)
assert_eq "update: the consumer never claims an update-check intent or a short-named file" "$(ls "$SANDBOX/cu-run/state/spool" | tr '\n' ' ')|$(wc -c <"$SANDBOX/cu-run/args" | tr -d ' ')" "update-abc.json update-check-abc123def4567890.json |0"
glob=$(sed -n 's#^PathExistsGlob=.*/spool/##p' "$ROOT/systemd/rigforge-control-update.path.template")
cu_match() {
    # shellcheck disable=SC2254
    case "$1" in $glob) echo match ;; *) echo none ;; esac
}
cu_g="$(cu_match update-abc123def4567890.json)|$(cu_match update-check-abc123def4567890.json)"
assert_eq "update: the path unit fires on an update intent and not on an update-check intent" "$cu_g" "match|none"

s="$(cu_run '{"tag":"v2.0.5"}' die)"
assert_eq "update: an updater that dies mid-handoff leaves a failed record naming the lost run, never a silent gap" "$(printf '%s' "$s" | jq -r .status)" "failed"
assert_contains "update: the lost run names itself" "$s" "the update run ended before recording an outcome"
s="$(cu_run '{"tag":"v2.0.5"}' diepending)"
assert_eq "update: a run killed by the reboot after the updater wrote pending keeps the non-terminal pending record" "$(printf '%s' "$s" | jq -r '[.status, .update.state] | join("|")')" "started|pending"

echo "== unit: control_update — the verdict is settled after the reboot from the image updater's record (#957) =="
cu_boot() {
    local d="$SANDBOX/cu-run" st="$1"
    jq --arg s "$st" '.state = $s | .ts = (now | floor)' "$d/pithead/rig-update.json" >"$d/pithead/v.tmp" && mv "$d/pithead/v.tmp" "$d/pithead/rig-update.json"
}
cu_run '{"tag":"v2.0.5"}' pending >/dev/null
cu_boot updated
s="$(CU_KEEP=1 CU_NOSTUB=1 cu_run none none)"
assert_eq "update: after the boot the pending record becomes applied with the updater's from and to" "$(printf '%s' "$s" | jq -r '[.status, .update.state, .update.from, .update.to, .change_id] | join("|")')" "applied|updated|2.0.3|2.0.5|abc123def4567890"
assert_eq "update: the settled verdict reaches the change history the receiver pointed at" "$(jq -r .status "$SANDBOX/cu-run/state/changes/abc123def4567890.json")" "applied"
if [ -n "$CU_PY" ]; then
    assert_eq "update: GET /update/status serves the settled verdict" "$(cu_view | jq -r '[.status, .update.state, .update.to] | join("|")')" "applied|updated|2.0.5"
fi
s2="$(CU_KEEP=1 CU_NOSTUB=1 cu_run none none)"
assert_eq "update: settling twice changes nothing" "$s2" "$s"
cu_run '{"tag":"v2.0.5"}' pending >/dev/null
cu_boot rolled_back
s="$(CU_KEEP=1 CU_NOSTUB=1 cu_run none none)"
assert_eq "update: a rolled-back boot records rolled_back with the updater's state" "$(printf '%s' "$s" | jq -r '[.status, .update.state] | join("|")')" "rolled_back|rolled_back"
if [ -n "$CU_PY" ]; then
    assert_eq "update: the rollback reason is one the status route serves" "$(cu_view | jq -r '.reason != null')" "true"
fi
cu_run '{"tag":"v2.0.5"}' pending >/dev/null
s="$(CU_KEEP=1 CU_NOSTUB=1 CU_TRIES=2 cu_run none none)"
assert_eq "update: an updater that has not settled the update leaves the pending record as it was" "$(printf '%s' "$s" | jq -r '[.status, .update.state] | join("|")')" "started|pending"
cu_run '{"tag":"v2.0.5"}' pending >/dev/null
rm -f "$SANDBOX/cu-run/pithead/rig-update.json"
s="$(CU_KEEP=1 CU_NOSTUB=1 cu_run none none)"
assert_eq "update: a missing updater record after the boot fails the pending record" "$(printf '%s' "$s" | jq -r .status)" "failed"
assert_contains "update: the mismatch says to check the rig" "$s" "no longer matches this update"
cu_run '{"tag":"v2.0.5"}' pending >/dev/null
printf '{"state":"updated","from":"2.0.5","to":"2.0.6","ts":%s}\n' "$(date +%s)" >"$SANDBOX/cu-run/pithead/rig-update.json"
s="$(CU_KEEP=1 CU_NOSTUB=1 cu_run none none)"
assert_eq "update: a record for a different target is never claimed as this update's verdict" "$(printf '%s' "$s" | jq -r '.status + "|" + (.update | type)')" "failed|null"
rm -rf "$SANDBOX/cu-run"
s="$(CU_NOSTUB=1 cu_run none none)"
assert_eq "update: nothing staged and no record writes nothing" "$s" ""

echo "== unit: rigforge-control-update.service — a release without the update verb drops the update units (#957) =="
cuu_run() {
    local d="$SANDBOX/cuu" cmd
    rm -rf "$d"
    mkdir -p "$d/lib/systemd" "$d/units" "$d/bin"
    : >"$d/units/rigforge-control-update.path"
    : >"$d/units/rigforge-control-update.service"
    printf '#!/bin/sh\necho "$*" >>"%s/systemctl"\n' "$d" >"$d/bin/systemctl"
    printf '#!/bin/sh\necho "$*" >>"%s/ran"\n' "$d" >"$d/lib/rigforge.sh"
    chmod +x "$d/bin/systemctl" "$d/lib/rigforge.sh"
    [ "$1" = new ] && : >"$d/lib/systemd/rigforge-control-update.service.template"
    cmd=$(sed -n 's/^ExecStart=//p' "$ROOT/systemd/rigforge-control-update.service.template" | sed -e "s#\$SCRIPT_DIR#$d/lib#g" -e "s#\$SYSTEMD_DIR#$d/units#g" -e 's/\$\$/$/g')
    (
        PATH="$d/bin:$PATH"
        eval "$cmd"
    ) >/dev/null 2>&1
}
cuu_run old
assert_eq "unit: after a rollback to a release without the update verb, the watcher is disabled, both units removed and nothing is run" "$(grep -c 'disable --now rigforge-control-update.path' "$SANDBOX/cuu/systemctl")|$(grep -c daemon-reload "$SANDBOX/cuu/systemctl")|$(ls "$SANDBOX/cuu/units" | wc -l | tr -d ' ')|$([ -e "$SANDBOX/cuu/ran" ] && echo ran || echo idle)" "2|1|0|idle"
cuu_run new
assert_eq "unit: a release that ships the update verb runs control-update and keeps its units" "$(cat "$SANDBOX/cuu/ran" 2>/dev/null)|$(ls "$SANDBOX/cuu/units" | wc -l | tr -d ' ')|$([ -e "$SANDBOX/cuu/systemctl" ] && echo touched || echo untouched)" "control-update|2|untouched"
