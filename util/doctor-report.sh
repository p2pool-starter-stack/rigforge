#!/usr/bin/env bash

_DR_JSON_FILE=""

_dr_record() {
    [ -n "$_DR_JSON_FILE" ] || return 0
    jq -cn --arg status "$1" --arg message "$2" --arg id "$3" \
        '{id: $id, status: $status, message: $message}' >>"$_DR_JSON_FILE" || exit 1
}

_ck_ok() { _dr_record ok "$1" "${2:-}" && echo -e "  ${C_GREEN}✓${C_RESET} $1"; }
_ck_warn() { _dr_record warn "$1" "${2:-}" && echo -e "  ${C_YELLOW}!${C_RESET} $1"; }
_ck_info() { _dr_record info "$1" "${2:-}" && echo -e "  ${C_BLUE}∙${C_RESET} $1"; }

_doctor_placement() {
    local body cores
    if [ "$1" != y ]; then
        _ck_info "thread placement unavailable: the miner is not running" thread-placement
        return 0
    fi
    body=$(ACCESS_TOKEN="$(jq -r '.ACCESS_TOKEN // empty' "$CONFIG_JSON" 2>/dev/null || true)" _read_api_summary backends)
    if [ -z "$body" ]; then
        _ck_info "thread placement unavailable: /2/backends is not reachable" thread-placement
        return 0
    fi
    cores=$(jq -r '[.[]? | select(.type == "cpu") | .threads[]? | .affinity | select(. != null)] | if length == 0 then empty else "\(length) thread(s), affinity " + (map(tostring) | join(",")) end' <<<"$body" 2>/dev/null || true)
    if [ -n "$cores" ]; then
        _ck_info "thread placement: $cores (-1 = not pinned)" thread-placement
    else
        _ck_info "thread placement unavailable: /2/backends reported no CPU thread affinity" thread-placement
    fi
}

_bundle_real() {
    local p="$1" rest="$2"
    while :; do
        p="$p/${rest%%/*}"
        [ ! -L "$p" ] || return 2
        [ -e "$p" ] || return 3
        [ "$rest" != "${rest#*/}" ] || break
        [ -d "$p" ] || return 2
        rest="${rest#*/}"
    done
    [ -f "$p" ] || return 2
}

_bundle_doctor_safe() {
    local f rc
    for f in xmrig/build/config.json xmrig/build/xmrig xmrig/build/.rigforge-apply.json xmrig/.rigforge-sha256 xmrig.log tune-overrides.json .rigforge-msr-preset; do
        rc=0
        _bundle_real "$1" "$f" || rc=$?
        [ "$rc" != 2 ] || return 1
    done
}

_bundle_doctor() {
    if [ -n "$1" ] && ! _bundle_doctor_safe "$1"; then
        _skip "doctor.txt(not-regular-file)"
    elif ("$0" doctor </dev/null 2>&1 || true) | sed -e $'s/\x1b\[[0-9;]*m//g' >"$STAGE_DIR/doctor.txt"; then
        _take doctor.txt
    fi
}

_bundle_topology() {
    local dir="$1/xmrig/build" bin out rc=0
    _bundle_real "$1" xmrig/build/xmrig || rc=$?
    [ "$rc" != 2 ] || { echo "not-regular-file" && return 1; }
    [ -x "$dir/xmrig" ] || { echo "miner-not-built" && return 1; }
    case "$(id -u)" in [1-9]*) ;; *)
        dir=$(cd -P "$dir" && pwd -P) && ! _rg_chain_unsafe "$dir/xmrig" >/dev/null || { echo "miner-not-root-owned" && return 1; }
        ;;
    esac
    bin="$dir/xmrig" out="$dir/topology.xml"
    "$bin" --help 2>&1 </dev/null | grep -q -- '--export-topology' || { echo "export-topology-unsupported" && return 1; }
    command -v timeout >/dev/null 2>&1 || { echo "no-timeout-binary" && return 1; }
    rm -f "$out" 2>/dev/null
    [ ! -e "$out" ] || { echo "stale-export-not-removable" && return 1; }
    timeout 20 "$bin" --export-topology >/dev/null 2>&1 </dev/null || true
    [ -s "$out" ] || { echo "export-failed" && return 1; }
    cp "$out" "$2" || { rm -f "$out" && echo "copy-failed" && return 1; }
    rm -f "$out"
}

_PERL_NEEDED="Perl with the Fcntl module is missing, so tuning files cannot be read. Install the 'perl' package (an appliance image must include it)."
_has_perl() { perl -MFcntl -e 1 >/dev/null 2>&1; }

_bundle_regular() {
    [ ! -L "$1" ] || return 2
    [ -f "$1" ] || { [ -e "$1" ] && return 2 || return 3; }
    _bundle_open "" "$@"
}

_bundle_open() {
    perl -MFcntl -e '
        my ($top, $f) = (shift, shift);
        if ($top ne "") {
            chdir($top) or exit 3;
            while ($f =~ s{^([^/]+)/}{}) {
                my ($name, $d) = $1;
                sysopen($d, $name, O_RDONLY | O_NOFOLLOW | O_DIRECTORY) && chdir($d) or exit(-l $name ? 2 : 3);
            }
        }
        sysopen(my $h, $f, O_RDONLY | O_NONBLOCK | O_NOFOLLOW) or exit(-l $f ? 2 : 3);
        my @p = lstat($f);
        my @o = stat($h);
        @p && @o && -f $h && "@p[0,1]" eq "@o[0,1]" or exit 2;
        if (!@ARGV) {
            my ($b, $n);
            binmode($h);
            binmode(STDOUT);
            print $b while $n = sysread($h, $b, 65536);
            exit(defined $n && close(STDOUT) ? 0 : 3);
        }
        open(STDIN, "<&", $h) or exit 3;
        exec { $ARGV[0] } @ARGV;
        exit 3' -- "$@"
}

_bundle_member() {
    local src="$1" name="$2" rc=0
    shift 2
    _bundle_regular "$src" "$@" >"$STAGE_DIR/$name" 2>/dev/null || rc=$?
    [ "$rc" -eq 0 ] && _take "$name" && return 0
    rm -f "$STAGE_DIR/$name"
    [ "$rc" -ne 2 ] || _skip "$name(not-regular-file)"
}

_bundle_handover() {
    [ "$(id -u)" = 0 ] && [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != root ]
}

_bundle_backups_dir() {
    mkdir -p "$1/backups" || return 1
    _bundle_handover || return 0
    local state
    state=$(cd -- "$1" && pwd -P) || return 0
    (cd -- "$1/backups" && [ "$(pwd -P)" = "${state%/}/backups" ] && chmod go+rx .) 2>/dev/null || return 0
}

_bundle_reown() {
    _bundle_handover || return 0
    chown -h "$SUDO_USER" "$1" 2>/dev/null || {
        printf 'warning: could not hand %s to %s; it stays root-owned\n' "$1" "$SUDO_USER" >&2
        return 0
    }
    sudo -n -u "$SUDO_USER" test -r "$1" 2>/dev/null || printf 'warning: %s cannot read %s without sudo; check the permissions of the folders above it\n' "$SUDO_USER" "$1" >&2
    return 0
}

_bundle_publish() {
    [ ! -e "$2" ] && [ ! -L "$2" ] || return 1
    ln "$1" "$2" 2>/dev/null && {
        _bundle_reown "$2"
        return 0
    }
    [ ! -e "$2" ] && [ ! -L "$2" ] && mv "$1" "$2" 2>/dev/null || return 1
    _bundle_reown "$2"
}

doctor_json() (
    local _DR_JSON_FILE rc=0 version
    command -v jq >/dev/null 2>&1 || error "doctor --json requires jq."
    _DR_JSON_FILE=$(mktemp) || return 1
    trap 'rm -f "$_DR_JSON_FILE"' EXIT
    (doctor) >&2 || rc=$?
    version=$(cmd_version)
    jq -s --arg version "${version#RigForge }" --argjson exit "$rc" '
        {version: $version, exit: $exit,
         summary: {ok: (map(select(.status == "ok")) | length),
                   warn: (map(select(.status == "warn")) | length),
                   fail: (map(select(.status == "fail")) | length),
                   info: (map(select(.status == "info")) | length)},
         checks: .}' "$_DR_JSON_FILE" || return 1
    return "$rc"
)

doctor_command() {
    if [ "$#" -eq 0 ]; then
        doctor
    elif [ "$#" -eq 1 ] && [ "$1" = --json ]; then
        doctor_json
    else
        error "Unexpected argument for doctor: '${2:-$1}'. Run '$0 help'."
    fi
}
