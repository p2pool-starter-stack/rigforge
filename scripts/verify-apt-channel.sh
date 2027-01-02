#!/usr/bin/env bash
set -euo pipefail

PROG=${0##*/}
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
PAGES_URL=${PAGES_URL:-https://p2pool-starter-stack.github.io/rigforge}
PROXY_PORT=${PROXY_PORT:-1080}
KEYRING=/etc/apt/keyrings/rigforge.asc
SOURCES=/etc/apt/sources.list.d/rigforge-verify.sources
PROXY_CONF=/etc/apt/apt.conf.d/99rigforge-verify-proxy
NFT_TABLE=rigforge_verify
SCRATCH=$(mktemp -d)
chmod 755 "$SCRATCH"
PROXY_PID=""
BLOCKED=0
SUDO=()
UNITS_SEEDED=
ARMED=0
[[ $(id -u) -eq 0 ]] || SUDO=(sudo)

die() {
    printf '%s: %s\n' "$PROG" "$1" >&2
    exit 1
}

ok() { printf 'ok: %s\n' "$1"; }

usage() {
    printf 'usage:\n  %s local <deb> [<previous-deb>]\n  %s selftest\n  %s doctor-assert <doctor-json-file> [ok|warn]\n  %s key-check <key-file> <fingerprint-file>\n  %s previous-deb <dir>\n  %s real <tag> <committed-fingerprint-file> [--tor]\n' "$PROG" "$PROG" "$PROG" "$PROG" "$PROG" "$PROG" >&2
    printf 'selftest builds two consecutive packages from this checkout and runs local on them.\n' >&2
    printf 'local installs the .deb from an unsigned file:// feed and runs the lifecycle.\nreal adds the published feed and key, asserts the key fingerprint equals the committed one,\nupgrades from the previous published release and runs the lifecycle; --tor repeats it with\ndirect egress for root and apt blocked and only a local SOCKS5 proxy reachable.\n' >&2
    exit 2
}

cleanup() {
    local rc=$?
    set +e
    if [[ $ARMED -eq 1 ]]; then
        if [[ $BLOCKED -eq 1 ]]; then "${SUDO[@]}" nft delete table inet "$NFT_TABLE" 2>/dev/null; fi
        "${SUDO[@]}" rm -f "$PROXY_CONF" "$SOURCES"
        "${SUDO[@]}" systemctl unmask rigforge-upgrade.service >/dev/null 2>&1
    fi
    [[ -z $PROXY_PID ]] || kill "$PROXY_PID" 2>/dev/null
    rm -rf "$SCRATCH"
    return $rc
}
trap cleanup EXIT

apt_quiet() { "${SUDO[@]}" env DEBIAN_FRONTEND=noninteractive apt-get -y -qq "$@"; }

deb_version() { dpkg-deb -f "$1" Version; }

local_feed() {
    local dir=$1
    shift
    mkdir -p "$dir"
    cp -- "$@" "$dir/"
    chmod -R a+rX "$dir"
    (cd "$dir" && apt-ftparchive packages . >Packages && apt-ftparchive release . >Release)
}

use_source() {
    local uri=$1 signed=${2:-}
    {
        printf 'Types: deb\nURIs: %s\nSuites: ./\n' "$uri"
        if [[ -n $signed ]]; then printf 'Signed-By: %s\n' "$signed"; else printf 'Trusted: yes\n'; fi
    } | "${SUDO[@]}" tee "$SOURCES" >/dev/null
    apt_quiet update -o "Dir::Etc::sourcelist=/dev/null" -o "Dir::Etc::sourceparts=/etc/apt/sources.list.d" \
        -o "APT::Get::List-Cleanup=0" >/dev/null
}

assert_doctor_json() {
    local mode=${2:-ok}
    [[ -f ${1:-} ]] || die "no doctor report: ${1:-}"
    [[ $mode == ok || $mode == warn ]] || die "config-mode expectation must be ok or warn: $mode"
    jq -e --arg mode "$mode" '
        (.checks | type == "array" and length > 0)
        and ([.checks[] | select(.id == "config-mode")] | length == 1 and all(.status == $mode))
        and ([.checks[] | select(.id == "config-apply")] | length == 1 and all(.status != "warn"))
    ' "$1" >/dev/null || die "doctor did not report config-mode $mode and config-apply not warn: $(jq -c '[.checks[]? | {id, status}]' "$1" 2>/dev/null)"
}

run_doctor_json() {
    local rc
    set +e
    "${SUDO[@]}" rigforge doctor --json >"$SCRATCH/doctor.json" 2>"$SCRATCH/doctor.err"
    rc=$?
    set -e
    case $rc in 0 | 1) ;; *) die "doctor exited $rc: $(cat "$SCRATCH/doctor.err")" ;; esac
    DOCTOR_RC=$rc
}

doctor_runs() {
    command -v rigforge >/dev/null || die 'rigforge does not resolve on PATH'
    [[ $(readlink -f "$(command -v rigforge)") == /usr/lib/rigforge/* || $(command -v rigforge) == /usr/bin/rigforge ]] ||
        die "rigforge resolves to $(command -v rigforge), not the packaged command"
    "${SUDO[@]}" chmod 644 /var/lib/rigforge/config.json
    run_doctor_json
    assert_doctor_json "$SCRATCH/doctor.json" warn
    "${SUDO[@]}" chmod 600 /var/lib/rigforge/config.json
    run_doctor_json
    assert_doctor_json "$SCRATCH/doctor.json" ok
    ok "doctor ran (exit $DOCTOR_RC); it reads the packaged /var/lib/rigforge/config.json (config-mode follows the file mode: warn at 644, ok at 600) and config-apply is not a warning"
}

assert_version() {
    local want=$1 got
    got=$(rigforge --version)
    [[ $got == "RigForge $want" ]] || die "rigforge --version is '$got', wanted 'RigForge $want'"
    ok "rigforge --version is $want"
}

mask_upgrade_unit() {
    if [[ -d /run/systemd/system ]]; then "${SUDO[@]}" systemctl mask rigforge-upgrade.service >/dev/null 2>&1 || true; fi
}

package_units() {
    sed -n 's/^UNITS="\(.*\)"$/\1/p' /var/lib/dpkg/info/rigforge.postrm
}

seed_state() {
    "${SUDO[@]}" cp /usr/lib/rigforge/config.minimal.json /var/lib/rigforge/config.json
    "${SUDO[@]}" chmod 600 /var/lib/rigforge/config.json
    "${SUDO[@]}" mkdir -p /etc/systemd/system
    local unit
    for unit in $(package_units); do
        case $unit in
        *.timer) printf '[Timer]\nOnCalendar=monthly\n' ;;
        *.path) printf '[Path]\nPathExists=/var/lib/rigforge/none\n' ;;
        *) printf '[Service]\nEnvironment=RIGFORGE_STATE=/var/lib/rigforge\nExecStart=/usr/lib/rigforge/rigforge.sh unit\n' ;;
        esac | "${SUDO[@]}" tee "/etc/systemd/system/$unit" >/dev/null
    done
    if [[ -d /run/systemd/system ]]; then "${SUDO[@]}" systemctl daemon-reload; fi
}

remove_and_purge() {
    if [[ -d /run/systemd/system ]]; then
        UNITS_SEEDED=$(package_units | tr ' ' '\n' | grep -vx rigforge-upgrade.service | tr '\n' ' ')
    else
        UNITS_SEEDED=$(package_units)
    fi
    apt_quiet remove rigforge >/dev/null
    [[ ! -e /usr/bin/rigforge && ! -e /usr/lib/rigforge ]] || die 'remove left the code installed'
    [[ -f /var/lib/rigforge/config.json ]] || die 'remove deleted /var/lib/rigforge/config.json'
    [[ -f /etc/systemd/system/xmrig.service ]] || die 'remove deleted a rendered unit'
    ok 'remove deletes the code and keeps /var/lib/rigforge/config.json'
    "${SUDO[@]}" systemctl unmask rigforge-upgrade.service >/dev/null 2>&1 || true
    apt_quiet purge rigforge >/dev/null
    local residue="" p
    for p in /var/lib/rigforge /usr/lib/rigforge $(for u in $UNITS_SEEDED; do printf '/etc/systemd/system/%s ' "$u"; done); do
        [[ ! -e $p && ! -L $p ]] || residue="$residue$p "
    done
    for p in /lib/systemd/system/rigforge-upgrade.service /usr/lib/systemd/system/rigforge-upgrade.service; do
        [[ ! -e $p ]] || residue="$residue$p "
    done
    [[ -z $residue ]] || die "purge left: $residue"
    if dpkg -s rigforge >/dev/null 2>&1; then die 'dpkg still knows rigforge after purge'; fi
    ok 'purge leaves nothing under /var/lib/rigforge, /usr/lib/rigforge or rendered units'
}

rerender_units() {
    local want=$1 root=/var/lib/rigforge/data/worker commit log=$SCRATCH/package-upgrade.log
    commit=$(sed -n 's/^XMRIG_COMMIT="${XMRIG_COMMIT:-\([0-9a-f]*\)}"$/\1/p' /usr/lib/rigforge/rigforge.sh)
    [[ $commit =~ ^[0-9a-f]{40}$ ]] || die 'could not read the pinned XMRig commit from the installed package'
    "${SUDO[@]}" mkdir -p "$root/xmrig/build"
    printf '#!/bin/sh\nexit 0\n' | "${SUDO[@]}" tee "$root/xmrig/build/xmrig" >/dev/null
    "${SUDO[@]}" chmod 755 "$root/xmrig/build/xmrig"
    printf '%s\n' "$commit" | "${SUDO[@]}" tee "$root/xmrig/.rigforge-commit" >/dev/null
    printf '0\n' | "${SUDO[@]}" tee "$root/xmrig/.rigforge-donate-min" >/dev/null
    printf '{"pools":[{"url":"localhost:3333"}]}\n' | "${SUDO[@]}" tee /var/lib/rigforge/config.json >/dev/null
    "${SUDO[@]}" chmod 600 /var/lib/rigforge/config.json
    grep -q 'ExecStart=/usr/lib/rigforge/rigforge.sh unit' /etc/systemd/system/xmrig.service || die 'the seeded unit is missing before the upgrade'
    if ! "${SUDO[@]}" rigforge package-upgrade >"$log" 2>&1; then
        die "rigforge package-upgrade failed: $(tail -n 25 "$log")"
    fi
    [[ ! -e /var/lib/rigforge/upgrade-pending ]] || die "package-upgrade left upgrade-pending behind: $(tail -n 25 "$log")"
    if grep -q 'ExecStart=/usr/lib/rigforge/rigforge.sh unit' /etc/systemd/system/xmrig.service; then
        die "package-upgrade did not re-render xmrig.service: $(tail -n 25 "$log")"
    fi
    grep -q "^ExecStart=$root/xmrig/build/xmrig --config=" /etc/systemd/system/xmrig.service ||
        die "the re-rendered xmrig.service does not run the worker under $root: $(grep -E '^(ExecStart|Environment)' /etc/systemd/system/xmrig.service)"
    ok "package-upgrade to $want ran, cleared the pending marker and re-rendered xmrig.service for the worker under $root"
}

lifecycle() {
    local want=$1 prev=${2:-} prev_source_fn=${3:-} cur_source_fn=$4
    ARMED=1
    if [[ -n $prev ]]; then
        "$prev_source_fn"
        mask_upgrade_unit
        apt_quiet install "rigforge=$prev" >/dev/null
        assert_version "$prev"
        seed_state
        "$cur_source_fn"
        apt_quiet install --only-upgrade rigforge >/dev/null
        assert_version "$want"
        [[ -f /var/lib/rigforge/config.json ]] || die "upgrade from $prev lost config.json"
        [[ $("${SUDO[@]}" cat /var/lib/rigforge/upgrade-pending 2>/dev/null) == "$want" ]] ||
            die "upgrade from $prev did not queue the package upgrade for $want"
        ok "upgrade $prev -> $want keeps config.json and queues the package upgrade"
        rerender_units "$want"
    else
        "$cur_source_fn"
        mask_upgrade_unit
        apt_quiet install rigforge >/dev/null
        assert_version "$want"
        seed_state
        printf 'note: no previous release to upgrade from; upgrade leg skipped\n'
    fi
    [[ $(cat /usr/lib/rigforge/.rigforge-package) == apt ]] || die 'the package marker is not apt'
    doctor_runs
    remove_and_purge
}

cmd_local() {
    [[ $# -ge 1 && $# -le 2 ]] || usage
    local deb=$1 prev_deb=${2:-}
    [[ -f $deb ]] || die "no such .deb: $deb"
    command -v apt-ftparchive >/dev/null || die 'apt-ftparchive is required (apt-utils)'
    local want prev=""
    want=$(deb_version "$deb")
    local_feed "$SCRATCH/current" "$deb"
    cur() { use_source "file:$SCRATCH/current/"; }
    prv() { use_source "file:$SCRATCH/previous/"; }
    if [[ -n $prev_deb ]]; then
        [[ -f $prev_deb ]] || die "no such previous .deb: $prev_deb"
        prev=$(deb_version "$prev_deb")
        local_feed "$SCRATCH/previous" "$prev_deb"
    fi
    lifecycle "$want" "$prev" prv cur
    printf '%s: local file:// feed lifecycle passed for %s\n' "$PROG" "$want"
}

cmd_selftest() {
    local root a b v stage
    root=$(cd "$HERE/.." && pwd)
    a=$(tr -d '[:space:]' <"$root/VERSION")
    b="${a%.*}.$((${a##*.} + 1))"
    mkdir -p "$SCRATCH/debs"
    for v in "$a" "$b"; do
        stage="$SCRATCH/rigforge-v$v"
        mkdir -p "$stage"
        (cd "$root" && cp -a rigforge.sh util systemd config.minimal.json config.reference.json README.md docs images LICENSE VERSION "$stage/")
        printf '%s\n' "$v" >"$stage/VERSION"
        tar -czf "$SCRATCH/rigforge-v$v.tar.gz" -C "$SCRATCH" "rigforge-v$v"
        (cd "$SCRATCH/debs" && bash "$HERE/build-deb.sh" "$SCRATCH/rigforge-v$v.tar.gz" "v$v" >/dev/null)
    done
    cmd_local "$SCRATCH/debs/rigforge_${b}_all.deb" "$SCRATCH/debs/rigforge_${a}_all.deb"
}

previous_deb() {
    [[ $# -eq 1 && -d $1 ]] || usage
    local dir=$1 deb
    deb=$(compgen -G "$dir/rigforge_*_all.deb" | head -n 1 || true)
    [[ -n $deb ]] || return 0
    [[ -f $dir/SHA256SUMS ]] || die "the previous release ships $(basename "$deb") without SHA256SUMS"
    (cd "$dir" && grep " $(basename "$deb")\$" SHA256SUMS | sha256sum -c - >/dev/null) ||
        die "the previous release's $(basename "$deb") does not match its SHA256SUMS"
    printf '%s\n' "$deb"
}

start_proxy() {
    command -v python3 >/dev/null || die 'python3 is required for the SOCKS5 proxy'
    : >"$SCRATCH/proxy.log"
    python3 -I "$HERE/socks5-proxy.py" "$PROXY_PORT" "$SCRATCH/proxy.log" &
    PROXY_PID=$!
    for _ in 1 2 3 4 5 6 7 8 9 10; do
        (exec 3<>"/dev/tcp/127.0.0.1/$PROXY_PORT") 2>/dev/null && return 0
        sleep 0.5
    done
    die 'the SOCKS5 proxy did not start'
}

block_direct_egress() {
    command -v nft >/dev/null || apt_quiet install nftables >/dev/null
    local apt_uid
    apt_uid=$(id -u _apt)
    "${SUDO[@]}" nft -f - <<NFT
table inet $NFT_TABLE {
  chain out {
    type filter hook output priority 0; policy accept;
    oifname "lo" accept
    meta skuid 0 drop
    meta skuid $apt_uid drop
  }
}
NFT
    BLOCKED=1
    if "${SUDO[@]}" curl -sS -o /dev/null --max-time 8 https://github.com 2>/dev/null; then
        die 'direct egress as root is not blocked'
    fi
    local -a as_apt=(sudo -u _apt)
    [[ $(id -u) -ne 0 ]] || as_apt=(runuser -u _apt --)
    if "${as_apt[@]}" curl -sS -o /dev/null --max-time 8 "$PAGES_URL/apt/versions" 2>/dev/null; then
        die 'direct egress as _apt is not blocked'
    fi
    ok 'direct egress for root and apt is blocked'
}

check_key_file() {
    local asc=$1 fpr_file=$2 want home exported listing pubs first_fpr
    want=$(tr -d '[:space:]' <"$fpr_file" | tr '[:lower:]' '[:upper:]')
    [[ $want =~ ^[0-9A-F]{40}$ ]] || die "the committed fingerprint is not a 40-hex fingerprint: $want"
    [[ -f $asc ]] || die "no such key file: $asc"
    home=$(mktemp -d "$SCRATCH/keyring.XXXXXX")
    chmod 700 "$home"
    GNUPGHOME=$home gpg --batch --quiet --import "$asc" >/dev/null 2>&1 ||
        die "the served key file does not import as a usable keyring"
    exported="$SCRATCH/exported.asc"
    GNUPGHOME=$home gpg --batch --armor --export "$want" >"$exported" 2>/dev/null ||
        die "the served key file does not hold the committed fingerprint $want"
    [[ -s $exported ]] || die "exporting the committed fingerprint $want produced nothing"
    listing=$(GNUPGHOME=$home gpg --batch --with-colons --show-keys "$exported" 2>/dev/null) ||
        die "the export of the committed fingerprint $want does not list as a key"
    pubs=$(printf '%s\n' "$listing" | awk -F: '$1 == "pub" { n++ } END { print n + 0 }')
    [[ $pubs -eq 1 ]] || die "the export of $want holds $pubs public keys, not exactly one"
    first_fpr=$(printf '%s\n' "$listing" | awk -F: '$1 == "fpr" { print $10; exit }')
    [[ $first_fpr == "$want" ]] ||
        die "the exported key's primary fingerprint $first_fpr differs from the committed fingerprint $want"
    cmp -s "$exported" "$asc" ||
        die "the served key file differs from the export of the committed fingerprint $want"
    cat "$exported"
}

install_real_key() {
    local fpr_file=$1
    curl_real "$PAGES_URL/apt/rigforge.asc" "$SCRATCH/rigforge.asc"
    check_key_file "$SCRATCH/rigforge.asc" "$fpr_file" >"$SCRATCH/pinned.asc"
    "${SUDO[@]}" install -d -m 0755 /etc/apt/keyrings
    "${SUDO[@]}" install -m 0644 "$SCRATCH/pinned.asc" "$KEYRING"
    ok "the key in $KEYRING is exactly the committed key"
}

CURL_PROXY=()
curl_real() {
    curl -fsSL --retry 3 --max-time 60 "${CURL_PROXY[@]}" -o "$2" "$1"
}

cmd_real() {
    [[ $# -ge 2 && $# -le 3 ]] || usage
    local tag=$1 fpr_file=$2 tor=0
    [[ ${3:-} == --tor ]] && tor=1
    [[ -z ${3:-} || $tor -eq 1 ]] || usage
    [[ $tag =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "tag must be a stable vX.Y.Z version: $tag"
    [[ -f $fpr_file ]] || die "no such fingerprint file: $fpr_file"
    local want=${tag#v}
    ARMED=1
    if [[ $tor -eq 1 ]]; then
        start_proxy
        CURL_PROXY=(--proxy "socks5h://127.0.0.1:$PROXY_PORT")
        printf 'Acquire::http::Proxy "socks5h://127.0.0.1:%s";\nAcquire::https::Proxy "socks5h://127.0.0.1:%s";\n' "$PROXY_PORT" "$PROXY_PORT" |
            "${SUDO[@]}" tee "$PROXY_CONF" >/dev/null
        block_direct_egress
    fi
    install_real_key "$fpr_file"
    local attempt
    for attempt in $(seq 1 30); do
        curl_real "$PAGES_URL/apt/versions" "$SCRATCH/versions" || true
        if awk -v v="$want" '$1 == v { found = 1 } END { exit !found }' "$SCRATCH/versions" 2>/dev/null; then break; fi
        [[ $attempt -lt 30 ]] || die "the published feed does not list $want after 5 minutes"
        sleep 10
    done
    local prev
    prev=$(awk '{ print $1 }' "$SCRATCH/versions" | sort -V | awk -v v="$want" '$1 == v { print last; exit } { last = $1 }')
    cur() { use_source "$PAGES_URL/apt/" "$KEYRING"; }
    prv() { use_source "$PAGES_URL/apt/$prev/" "$KEYRING"; }
    lifecycle "$want" "$prev" prv cur
    if [[ $tor -eq 1 ]]; then
        local host=${PAGES_URL#https://}
        grep -q "CONNECT ${host%%/*}:443" "$SCRATCH/proxy.log" || die 'the SOCKS5 proxy saw no connection to the feed host'
        ok "the SOCKS5 proxy carried $(wc -l <"$SCRATCH/proxy.log" | tr -d ' ') connections"
    fi
    printf '%s: real feed lifecycle%s passed for %s\n' "$PROG" "$([[ $tor -eq 1 ]] && printf ' behind SOCKS5')" "$tag"
}

[[ $# -ge 1 ]] || usage
sub=$1
shift
case $sub in
local) cmd_local "$@" ;;
selftest) cmd_selftest ;;
doctor-assert) assert_doctor_json "$@" ;;
key-check) check_key_file "$@" ;;
previous-deb) previous_deb "$@" ;;
real) cmd_real "$@" ;;
*) usage ;;
esac
