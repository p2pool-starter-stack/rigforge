#!/usr/bin/env bash
# shellcheck disable=SC1090,SC2034
set -uo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TMP=$(mktemp -d) || exit 1
trap 'rm -rf "$TMP"' EXIT
PASS=0
FAIL=0

check() {
    if [ "$2" = "$3" ]; then
        PASS=$((PASS + 1))
        printf 'PASS: %s\n' "$1"
    else
        FAIL=$((FAIL + 1))
        printf 'FAIL: %s\n  got:  %s\n  want: %s\n' "$1" "$2" "$3" >&2
    fi
}

mkdir -p "$TMP/bin" "$TMP/ln-blocked"
cat >"$TMP/bin/id" <<'EOF'
#!/usr/bin/env bash
[ "$1" = -u ] && printf '%s\n' "${STUB_UID:-0}"
EOF
cat >"$TMP/bin/chown" <<'EOF'
#!/usr/bin/env bash
printf 'chown %s\n' "$*" >>"$CHOWN_LOG"
[ -z "${CHOWN_REFUSE:-}" ] || exit 1
EOF
cat >"$TMP/bin/sudo" <<'EOF'
#!/usr/bin/env bash
[ -z "${READ_REFUSE:-}" ] || exit 1
EOF
cat >"$TMP/ln-blocked/ln" <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
chmod +x "$TMP/bin/id" "$TMP/bin/chown" "$TMP/bin/sudo" "$TMP/ln-blocked/ln"

publish() {
    local uid="$1" sudo_user="$2" ln_blocked="$3"
    local src="$TMP/$4-src" dest="$TMP/$4.tar.gz"
    local refuse="${5:-}"
    printf 'payload\n' >"$src"
    chmod 600 "$src"
    : >"$TMP/chown.log"
    (
        export PATH="${ln_blocked:+$TMP/ln-blocked:}$TMP/bin:$PATH"
        export CHOWN_LOG="$TMP/chown.log" STUB_UID="$uid" CHOWN_REFUSE="$refuse"
        if [ "$sudo_user" = UNSET ]; then unset SUDO_USER; else export SUDO_USER="$sudo_user"; fi
        source "$ROOT/util/doctor-report.sh"
        _bundle_publish "$src" "$dest"
    ) >/dev/null 2>"$TMP/$4.err"
    local rc=$?
    local mode
    mode=$(stat -c '%a' "$dest" 2>/dev/null || stat -f '%Lp' "$dest" 2>/dev/null || echo missing)
    printf '%s|%s|%s|%s\n' "$rc" "$mode" "$(cat "$TMP/chown.log")" "$dest"
}

check "root with SUDO_USER: archive handed over, mode preserved" "$(publish 0 rfop "" sudo)" "0|600|chown -h rfop $TMP/sudo.tar.gz|$TMP/sudo.tar.gz"
check "root with SUDO_USER, ln blocked: mv fallback hands over" "$(publish 0 rfop x mv)" "0|600|chown -h rfop $TMP/mv.tar.gz|$TMP/mv.tar.gz"
check "root without SUDO_USER: ownership untouched" "$(publish 0 UNSET "" nosudo)" "0|600||$TMP/nosudo.tar.gz"
check "root with SUDO_USER=root: ownership untouched" "$(publish 0 root "" root)" "0|600||$TMP/root.tar.gz"
check "non-root with SUDO_USER: ownership untouched" "$(publish 1000 rfop "" nonroot)" "0|600||$TMP/nonroot.tar.gz"
check "root with SUDO_USER, chown refused: publish still succeeds" "$(publish 0 rfop "" refused 1)" "0|600|chown -h rfop $TMP/refused.tar.gz|$TMP/refused.tar.gz"
check "root with SUDO_USER, chown refused: the hand-over is reported" "$(grep -c '^warning: could not hand ' "$TMP/refused.err")" "1"
check "ln blocked and chown refused: mv fallback still succeeds" "$(publish 0 rfop x mvrefused 1)" "0|600|chown -h rfop $TMP/mvrefused.tar.gz|$TMP/mvrefused.tar.gz"
check "root with SUDO_USER: a successful hand-over is silent" "$(cat "$TMP/sudo.err")" ""

backups_mode() {
    local uid="$1" state="$TMP/$2"
    mkdir -p "$state"
    if [ "${3:-}" = link ]; then
        mkdir -m 700 "$state-elsewhere" && ln -s "$state-elsewhere" "$state/backups"
    elif [ "${3:-}" = closed ]; then
        mkdir -m 700 "$state/backups"
    fi
    (
        export PATH="$TMP/bin:$PATH" STUB_UID="$uid" SUDO_USER=rfop
        source "$ROOT/util/doctor-report.sh"
        set -e
        umask 077
        _bundle_backups_dir "$state"
    ) >/dev/null 2>&1
    local rc=$? mode
    mode=$(stat -L -c '%a' "$state/backups" 2>/dev/null || stat -L -f '%Lp' "$state/backups")
    printf '%s|%s\n' "$rc" "$mode"
}

check "root with SUDO_USER: a new backups folder is opened despite umask 077" "$(backups_mode 0 fresh)" "0|755"
check "root with SUDO_USER: a closed backups folder is opened" "$(backups_mode 0 shut closed)" "0|755"
check "root with SUDO_USER: a linked backups folder is left closed" "$(backups_mode 0 linked link)" "0|700"
check "non-root: the backups folder keeps its mode" "$(backups_mode 1000 plain closed)" "0|700"

READ_REFUSE=1 publish 0 rfop "" unreadable >/dev/null
check "handed over but unreadable by the user: reported" "$(grep -c '^warning: rfop cannot read ' "$TMP/unreadable.err")" "1"

if [ "$FAIL" -gt 0 ]; then exit 1; fi
printf '%d passed\n' "$PASS"
