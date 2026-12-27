# shellcheck shell=bash disable=SC1090,SC2034,SC2329
echo "== unit: control_update_check — a staged check reads the release channel and records the versions (#700) =="
cuc_run() {
    local d="$SANDBOX/cuc-run" appliance="$1" mode="$2"
    rm -rf "$d"
    mkdir -p "$d/state/spool" "$d/lib"
    [ "${CUC_KEEP:-}" = 1 ] || rm -rf "$SANDBOX/cuc-proc"
    [ -d "$SANDBOX/cuc-proc" ] || mkdir -m 700 "$SANDBOX/cuc-proc"
    printf '1.20.0\n' >"$d/lib/VERSION"
    printf '{"pools":[{"url":"h:3333"}]%s}\n' "${CUC_CFG:-}" >"$d/config.json"
    if [ "$mode" != none ]; then
        printf '{"update_check":true}\n' >"$d/state/spool/update-check-${CUC_CID:-abc123def4567890}.json"
        touch -d "@$(($(date +%s) - ${CUC_AGE:-0}))" "$d/state/spool/update-check-${CUC_CID:-abc123def4567890}.json"
    fi
    case "$mode" in
    offer) printf '#!/bin/sh\necho "$0|$(pwd)" >>"%s/ran"\necho "rig-update: running v2.0.3, release channel offers v2.0.5 (1234 bytes) — nothing installed."\n' "$d" >"$d/pithead" ;;
    same) printf '#!/bin/sh\necho "rig-update: running v2.0.5, release channel offers v2.0.5 (1234 bytes) — nothing installed."\necho "rig-update: this rig already runs v2.0.5."\necho "rig-update: the release channel has not advanced since /secret/path — it may be stale or frozen."\n' >"$d/pithead" ;;
    replay) printf '#!/bin/sh\necho "rig-update: running v2.0.3, release channel offers v2.0.4 (1 bytes) — nothing installed."\necho "rig-update: the release channel offered v2.0.4 after its last listing showed v2.0.5 — treat this as a possible replayed listing."\n' >"$d/pithead" ;;
    refuse) printf '#!/bin/sh\necho "rig-update: the update channel could not be reached (curl exit 7) — nothing was changed." >&2\nexit 1\n' >"$d/pithead" ;;
    garble) printf '#!/bin/sh\necho "hello"\n' >"$d/pithead" ;;
    slow) printf '#!/bin/sh\nsleep 5\n' >"$d/pithead" ;;
    esac
    [ -f "$d/pithead" ] && chmod "${CUC_FILE_PERM:-755}" "$d/pithead"
    chmod "${CUC_DIR_PERM:-755}" "$d"
    (
        source "$SCRIPT"
        OS_TYPE=Linux
        SCRIPT_DIR="$d"
        CONFIG_JSON="$d/config.json"
        RIGFORGE_APPLIANCE="$appliance"
        if [ "${CUC_DEFAULT_DIR:-}" = 1 ]; then
            unset RIGFORGE_PITHEAD_DIR
            cd() {
                if [ "$1" = /data/pithead ]; then
                    echo "$1" >>"$d/cd"
                    builtin cd "$d" || return
                else
                    builtin cd "$@" || return
                fi
            }
        else
            RIGFORGE_PITHEAD_DIR="${CUC_PITHEAD_DIR:-$d}"
        fi
        if [ "${CUC_ROOT:-}" = 1 ]; then
            RIGFORGE_TRUST_USER="${CUC_OWNER:-$(command id -un)}"
            mkdir -p "$d/bin"
            printf '#!/bin/sh\n[ "$*" = "-u" ] && echo 0 || exec /usr/bin/id "$@"\n' >"$d/bin/id"
            [ -z "${CUC_BROKEN:-}" ] || printf '#!/bin/sh\nexit 1\n' >"$d/bin/$CUC_BROKEN"
            chmod +x "$d/bin/"*
        fi
        CONTROL_UPDATE_CHECK_TIMEOUT=1
        RIGFORGE_CONTROL_STATE="$d/state"
        RIGFORGE_CONTROL_PROCESSING="$SANDBOX/cuc-proc"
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
        set +e
        PATH="$d/bin:$STUBS:$PATH" control_update_check >/dev/null 2>"$d/stderr"
    )
    cat "$d/state/update-check-status.json" 2>/dev/null
}
uj() { printf '%s' "$1" | jq -r "$2" 2>/dev/null; }
s="$(cuc_run 1 offer free)"
assert_eq "update-check: an appliance check records applied with the verb and no config keys" "$(uj "$s" '.status + "|" + .verb + "|" + .change_id + "|" + (.changed_keys | length | tostring)')" "applied|update-check|abc123def4567890|0"
assert_eq "update-check: the appliance answer names the running and available OS versions and that it is newer" "$(uj "$s" '.update_check | "\(.kind)|\(.os.running)|\(.os.available)|\(.os.newer)"')" "appliance|2.0.3|2.0.5|true"
assert_eq "update-check: the appliance answer carries the RigForge version and no separate RigForge offer" "$(uj "$s" '.update_check.rigforge | "\(.running)|\(.available)"')" "1.20.0|null"
assert_contains "update-check: the answer carries the time the listing was last seen" "$(uj "$s" '.update_check.listing_seen_at')" "T"
assert_eq "update-check: the image updater ran exactly once, as ./pithead from its own directory" "$(cat "$SANDBOX/cuc-run/ran")" "./pithead|$SANDBOX/cuc-run"
s="$(CUC_DEFAULT_DIR=1 cuc_run 1 offer free)"
assert_eq "update-check: with no override the updater is the image's /data/pithead/pithead, run from /data/pithead" "$(cat "$SANDBOX/cuc-run/cd" 2>/dev/null)|$(cat "$SANDBOX/cuc-run/ran" 2>/dev/null)|$(uj "$s" .status)" "/data/pithead|./pithead|$SANDBOX/cuc-run|applied"
assert_eq "update-check: the staged request is consumed and the in-flight marker is gone" "$(ls "$SANDBOX/cuc-run/state/spool" | wc -l | tr -d ' ')|$([ -e "$SANDBOX/cuc-run/state/active-update-check" ] && echo left || echo gone)" "0|gone"
assert_eq "update-check: the active marker covers the claim-to-started handoff" "$(cat "$SANDBOX/cuc-run/handoff" 2>/dev/null)" "active"
s="$(cuc_run 1 same free)"
assert_eq "update-check: an equal version is reported as not newer, with the channel's own note" "$(uj "$s" '.update_check | "\(.os.newer)|\(.note)"')" "false|the release channel may be stale or frozen"
s="$(cuc_run 1 replay free)"
assert_eq "update-check: a replayed channel listing is flagged with a fixed sentence" "$(uj "$s" '.update_check.note')" "the release channel may have replayed an older listing"
s="$(cuc_run 1 refuse free)"
assert_eq "update-check: a refused or unreachable channel records failed with a fixed reason and none of the updater's text" "$(uj "$s" '.status + "|" + (.reason | startswith("the image updater refused the check (exit 1)") | tostring) + "|" + (.update_check | tostring)')" "failed|true|null"
assert_absent "update-check: the updater's own wording never reaches the record" "$s" "curl exit"
assert_contains "update-check: the updater's own lines go to the oneshot's journal, prefixed" "$(cat "$SANDBOX/cuc-run/stderr")" "control-update-check: rig-update: the update channel could not be reached (curl exit 7)"
s="$(cuc_run 1 garble free)"
assert_eq "update-check: an updater answer that cannot be read is failed, not applied" "$(uj "$s" .status)" "failed"
s="$(cuc_run 1 slow free)"
assert_contains "update-check: an updater that outlives the bound is cut off and recorded" "$s" "did not finish within 1 seconds"
s="$(CUC_PITHEAD_DIR="$SANDBOX/cuc-run/no-such" cuc_run 1 offer free)"
assert_contains "update-check: an appliance without the updater says so" "$s" "carries no pithead updater"
cuc_trust() { printf '%s|%s|%s' "$(uj "$1" .status)" "$(uj "$1" .reason)" "$([ -e "$SANDBOX/cuc-run/ran" ] && echo ran || echo idle)"; }
CUC_REFUSED="failed|refused: the image updater is not root-owned or is writable by others; nothing was changed|idle"
s="$(CUC_ROOT=1 cuc_run 1 offer free)"
assert_eq "update-check: a root oneshot runs an updater only its owner can write" "$(cuc_trust "$s")" "applied|null|ran"
s="$(CUC_ROOT=1 CUC_FILE_PERM=775 cuc_run 1 offer free)"
assert_eq "update-check: a root oneshot refuses an updater script its group can write, never running it" "$(cuc_trust "$s")" "$CUC_REFUSED"
s="$(CUC_ROOT=1 CUC_DIR_PERM=777 cuc_run 1 offer free)"
assert_eq "update-check: a root oneshot refuses an updater directory that others can write, never running it" "$(cuc_trust "$s")" "$CUC_REFUSED"
s="$(CUC_ROOT=1 CUC_OWNER=nobody cuc_run 1 offer free)"
assert_eq "update-check: a root oneshot refuses an updater the trusted user does not own, never running it" "$(cuc_trust "$s")" "$CUC_REFUSED"
for tool in id find; do
    s="$(CUC_ROOT=1 CUC_BROKEN="$tool" CUC_FILE_PERM=775 cuc_run 1 offer free)"
    assert_eq "update-check: a failed $tool while checking the updater's owner refuses it, never running it" "$(cuc_trust "$s")" "$CUC_REFUSED"
done
s="$(cuc_run 0 gh free)"
assert_eq "update-check: a standalone check reports RigForge only, no OS, and says to use the git upgrade" "$(uj "$s" '.status + "|" + .update_check.kind + "|" + (.update_check.os | tostring) + "|" + .update_check.rigforge.running + "|" + .update_check.rigforge.available + "|" + (.update_check.rigforge.newer | tostring)')" "applied|standalone|null|1.20.0|1.21.0|true"
assert_eq "update-check: a standalone check never runs the image updater" "$([ -e "$SANDBOX/cuc-run/ran" ] && echo ran || echo idle)" "idle"
assert_contains "update-check: a standalone check asks the release API" "$(cat "$SANDBOX/cuc-run/fetch")" "api.github.com/repos/p2pool-starter-stack/rigforge/releases/latest"
assert_eq "update-check: without tor_socks5 a standalone check goes direct" "$(grep -cx 'via=' "$SANDBOX/cuc-run/fetch")" "1"
assert_eq "update-check: a standalone check on the latest release is not newer" "$(uj "$(cuc_run 0 ghsame free)" '.update_check.rigforge.newer')" "false"
s="$(CUC_CFG=',"tor_socks5":"127.0.0.1:9050"' cuc_run 0 gh free)"
assert_contains "update-check: a standalone check uses tor_socks5 when it is set" "$(cat "$SANDBOX/cuc-run/fetch")" "via=127.0.0.1:9050"
s="$(CUC_CFG=',"tor_socks5":"127.0.0.1:9050"' cuc_run 0 fail free)"
assert_contains "update-check: a failed standalone fetch through tor_socks5 says there is no direct fallback" "$s" "through tor_socks5 (no direct fallback)"
assert_eq "update-check: a failed standalone fetch is failed, not applied" "$(uj "$s" .status)" "failed"
s="$(cuc_run 1 none free)"
assert_eq "update-check: nothing staged -> no status and no network request" "$s|$([ -e "$SANDBOX/cuc-run/ran" ] && echo ran || echo idle)" "|idle"
cuc_run 1 offer free >/dev/null
s="$(CUC_KEEP=1 cuc_run 1 offer free)"
assert_eq "update-check: the root consumer enforces its own cooldown, whatever the receiver admitted, and makes no request" "$(uj "$s" .status)|$([ -e "$SANDBOX/cuc-run/ran" ] && echo ran || echo idle)" "throttled|idle"
assert_contains "update-check: the consumer throttle says why" "$s" "too soon since the last update check"
s="$(CUC_AGE=3600 cuc_run 1 offer free)"
assert_eq "update-check: a request that waited more than ten minutes is refused as expired and never reaches the network" "$(uj "$(cat "$SANDBOX/cuc-run/state/changes/abc123def4567890.json" 2>/dev/null)" .status)|$([ -e "$SANDBOX/cuc-run/ran" ] && echo ran || echo idle)" "rejected|idle"
s="$(CUC_CID=ZZZZ cuc_run 1 offer free)"
assert_eq "update-check: a malformed change id is dropped with no request and no in-flight marker" "$s|$([ -e "$SANDBOX/cuc-run/ran" ] && echo ran || echo idle)|$([ -e "$SANDBOX/cuc-run/state/active-update-check" ] && echo left || echo gone)" "|idle|gone"

echo "== unit: rigforge-control-update-check.service — a release without the verb drops the update-check units (#700) =="
cur_run() {
    local d="$SANDBOX/cur" cmd
    rm -rf "$d"
    mkdir -p "$d/lib/systemd" "$d/units" "$d/bin"
    : >"$d/units/rigforge-control-update-check.path"
    : >"$d/units/rigforge-control-update-check.service"
    printf '#!/bin/sh\necho "$*" >>"%s/systemctl"\n' "$d" >"$d/bin/systemctl"
    printf '#!/bin/sh\necho "$*" >>"%s/ran"\n' "$d" >"$d/lib/rigforge.sh"
    chmod +x "$d/bin/systemctl" "$d/lib/rigforge.sh"
    [ "$1" = new ] && : >"$d/lib/systemd/rigforge-control-update-check.service.template"
    cmd=$(sed -n 's/^ExecStart=//p' "$ROOT/systemd/rigforge-control-update-check.service.template" | sed -e "s#\$SCRIPT_DIR#$d/lib#g" -e "s#\$SYSTEMD_DIR#$d/units#g" -e 's/\$\$/$/g')
    (
        PATH="$d/bin:$PATH"
        eval "$cmd"
    ) >/dev/null 2>&1
}
cur_run old
assert_eq "unit: after a rollback to a release without the verb, the watcher is disabled, both units removed and nothing is run" "$(grep -c 'disable --now rigforge-control-update-check.path' "$SANDBOX/cur/systemctl")|$(grep -c daemon-reload "$SANDBOX/cur/systemctl")|$(ls "$SANDBOX/cur/units" | wc -l | tr -d ' ')|$([ -e "$SANDBOX/cur/ran" ] && echo ran || echo idle)" "2|1|0|idle"
cur_run new
assert_eq "unit: a release that ships the verb runs control-update-check and keeps its units" "$(cat "$SANDBOX/cur/ran" 2>/dev/null)|$(ls "$SANDBOX/cur/units" | wc -l | tr -d ' ')|$([ -e "$SANDBOX/cur/systemctl" ] && echo touched || echo untouched)" "control-update-check|2|untouched"
