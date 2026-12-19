# shellcheck shell=bash disable=SC1090,SC2034,SC2329
echo "== unit: control_update_check — a staged check reads the release channel and records the versions (#700) =="
if ! command -v flock >/dev/null; then
    mkdir -p "$SANDBOX/flock-stub-u"
    printf '#!/bin/sh\nexit 0\n' >"$SANDBOX/flock-stub-u/flock"
    chmod +x "$SANDBOX/flock-stub-u/flock"
    PATH="$SANDBOX/flock-stub-u:$PATH"
    HAVE_FLOCK_U=0
else
    HAVE_FLOCK_U=1
fi
cuc_run() {
    local d="$SANDBOX/cuc-run" appliance="$1" mode="$2" lockm="$3"
    rm -rf "$d"
    mkdir -p "$d/state/spool" "$d/lib" "$d/proc"
    chmod 700 "$d/proc"
    printf '1.20.0\n' >"$d/lib/VERSION"
    printf '{"pools":[{"url":"h:3333"}]%s}\n' "${CUC_CFG:-}" >"$d/config.json"
    if [ "$mode" != none ]; then
        printf '{"update_check":true}\n' >"$d/state/spool/update-check-${CUC_CID:-abc123def4567890}.json"
        touch -d "@$(($(date +%s) - ${CUC_AGE:-0}))" "$d/state/spool/update-check-${CUC_CID:-abc123def4567890}.json"
    fi
    case "$mode" in
    offer) printf '#!/bin/sh\necho "x" >>"%s/ran"\necho "rig-update: running v2.0.3, release channel offers v2.0.5 (1234 bytes) — nothing installed."\n' "$d" >"$d/pithead" ;;
    same) printf '#!/bin/sh\necho "rig-update: running v2.0.5, release channel offers v2.0.5 (1234 bytes) — nothing installed."\necho "rig-update: this rig already runs v2.0.5."\necho "rig-update: the release channel has not advanced since Monday — it may be stale or frozen."\n' >"$d/pithead" ;;
    refuse) printf '#!/bin/sh\necho "rig-update: the update channel could not be reached (curl exit 7) — nothing was changed." >&2\nexit 1\n' >"$d/pithead" ;;
    garble) printf '#!/bin/sh\necho "hello"\n' >"$d/pithead" ;;
    slow) printf '#!/bin/sh\nsleep 5\n' >"$d/pithead" ;;
    esac
    [ -f "$d/pithead" ] && chmod +x "$d/pithead"
    (
        source "$SCRIPT"
        OS_TYPE=Linux
        SCRIPT_DIR="$d"
        CONFIG_JSON="$d/config.json"
        RIGFORGE_APPLIANCE="$appliance"
        RIGFORGE_PITHEAD="${CUC_PITHEAD:-$d/pithead}"
        CONTROL_UPDATE_CHECK_TIMEOUT=1
        RIGFORGE_CONTROL_STATE="$d/state"
        RIGFORGE_CONTROL_LOCK="$d/lock"
        RIGFORGE_CONTROL_PROCESSING="$d/proc"
        _lib_dir() { echo "$d/lib"; }
        _fetch_curl() {
            echo "$*" >>"$d/fetch"
            echo "via=$(_tor_socks5)" >>"$d/fetch"
            case "$mode" in
            gh) printf '{"tag_name":"v1.21.0"}' ;;
            ghsame) printf '{"tag_name":"v1.20.0"}' ;;
            *) return 22 ;;
            esac
        }
        parse_config() {
            [ ! -e "$d/state/active-update-check" ] || echo active >>"$d/handoff"
        }
        if [ "$lockm" = held ]; then
            exec 7>"$d/lock"
            flock -x 7
        fi
        set +e
        PATH="$STUBS:$PATH" control_update_check >/dev/null 2>&1
    )
    cat "$d/state/status.json" 2>/dev/null
}
uj() { printf '%s' "$1" | jq -r "$2" 2>/dev/null; }
s="$(cuc_run 1 offer free)"
assert_eq "update-check: an appliance check records applied with the verb and no config keys" "$(uj "$s" '.status + "|" + .verb + "|" + .change_id + "|" + (.changed_keys | length | tostring)')" "applied|update-check|abc123def4567890|0"
assert_eq "update-check: the appliance answer names the running and available OS versions and that it is newer" "$(uj "$s" '.update_check | "\(.kind)|\(.os.running)|\(.os.available)|\(.os.newer)"')" "appliance|2.0.3|2.0.5|true"
assert_eq "update-check: the appliance answer carries the RigForge version and no separate RigForge offer" "$(uj "$s" '.update_check.rigforge | "\(.running)|\(.available)"')" "1.20.0|null"
assert_contains "update-check: the answer carries the time the listing was last seen" "$(uj "$s" '.update_check.listing_seen_at')" "T"
assert_eq "update-check: the image updater ran exactly once" "$(wc -l <"$SANDBOX/cuc-run/ran" | tr -d ' ')" "1"
assert_eq "update-check: the staged request is consumed and the in-flight marker is gone" "$(ls "$SANDBOX/cuc-run/state/spool" | wc -l | tr -d ' ')|$([ -e "$SANDBOX/cuc-run/state/active-update-check" ] && echo left || echo gone)" "0|gone"
assert_eq "update-check: the active marker covers the claim-to-started handoff" "$(cat "$SANDBOX/cuc-run/handoff" 2>/dev/null)" "active"
s="$(cuc_run 1 same free)"
assert_eq "update-check: an equal version is reported as not newer, with the channel's own note" "$(uj "$s" '.update_check | "\(.os.newer)|\(.note)"')" "false|the release channel has not advanced since Monday — it may be stale or frozen."
s="$(cuc_run 1 refuse free)"
assert_eq "update-check: a refused or unreachable channel records failed with the updater's reason" "$(uj "$s" '.status + "|" + .reason + "|" + (.update_check | tostring)')" "failed|the update channel could not be reached (curl exit 7) — nothing was changed.|null"
s="$(cuc_run 1 garble free)"
assert_eq "update-check: an updater answer that cannot be read is failed, not applied" "$(uj "$s" .status)" "failed"
s="$(cuc_run 1 slow free)"
assert_contains "update-check: an updater that outlives the bound is cut off and recorded" "$s" "did not finish within 1 seconds"
s="$(CUC_PITHEAD="$SANDBOX/cuc-run/no-such" cuc_run 1 offer free)"
assert_contains "update-check: an appliance without the updater says so" "$s" "carries no pithead updater"
s="$(cuc_run 0 gh free)"
assert_eq "update-check: a standalone check reports RigForge only, no OS, and says to use the git upgrade" "$(uj "$s" '.status + "|" + .update_check.kind + "|" + (.update_check.os | tostring) + "|" + .update_check.rigforge.running + "|" + .update_check.rigforge.available + "|" + (.update_check.rigforge.newer | tostring)')" "applied|standalone|null|1.20.0|1.21.0|true"
assert_eq "update-check: a standalone check never runs the image updater" "$([ -e "$SANDBOX/cuc-run/ran" ] && echo ran || echo idle)" "idle"
assert_contains "update-check: a standalone check asks the release API" "$(cat "$SANDBOX/cuc-run/fetch")" "api.github.com/repos/p2pool-starter-stack/rigforge/releases/latest"
assert_contains "update-check: without tor_socks5 a standalone check goes direct" "$(cat "$SANDBOX/cuc-run/fetch")" "via="
assert_eq "update-check: a standalone check on the latest release is not newer" "$(uj "$(cuc_run 0 ghsame free)" '.update_check.rigforge.newer')" "false"
s="$(CUC_CFG=',"tor_socks5":"127.0.0.1:9050"' cuc_run 0 gh free)"
assert_contains "update-check: a standalone check uses tor_socks5 when it is set" "$(cat "$SANDBOX/cuc-run/fetch")" "via=127.0.0.1:9050"
s="$(CUC_CFG=',"tor_socks5":"127.0.0.1:9050"' cuc_run 0 fail free)"
assert_contains "update-check: a failed standalone fetch through tor_socks5 says there is no direct fallback" "$s" "through tor_socks5 (no direct fallback)"
assert_eq "update-check: a failed standalone fetch is failed, not applied" "$(uj "$s" .status)" "failed"
s="$(cuc_run 1 none free)"
assert_eq "update-check: nothing staged -> no status and no network request" "$s|$([ -e "$SANDBOX/cuc-run/ran" ] && echo ran || echo idle)" "|idle"
if [ "$HAVE_FLOCK_U" = 1 ]; then
    s="$(cuc_run 1 offer held)"
    rj="$(cat "$SANDBOX/cuc-run/state/changes/abc123def4567890.json" 2>/dev/null)"
    assert_eq "update-check: refused, not queued, while another control run holds the lock" "$(uj "$rj" .status)|$s|$([ -e "$SANDBOX/cuc-run/ran" ] && echo ran || echo idle)" "rejected||idle"
fi
s="$(CUC_AGE=3600 cuc_run 1 offer free)"
assert_eq "update-check: a request that waited more than ten minutes is refused as expired and never reaches the network" "$(uj "$(cat "$SANDBOX/cuc-run/state/changes/abc123def4567890.json" 2>/dev/null)" .status)|$([ -e "$SANDBOX/cuc-run/ran" ] && echo ran || echo idle)" "rejected|idle"
s="$(CUC_CID=ZZZZ cuc_run 1 offer free)"
assert_eq "update-check: a malformed change id is dropped with no request and no in-flight marker" "$s|$([ -e "$SANDBOX/cuc-run/ran" ] && echo ran || echo idle)|$([ -e "$SANDBOX/cuc-run/state/active-update-check" ] && echo left || echo gone)" "|idle|gone"
