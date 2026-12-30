#!/usr/bin/env bash
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)

doctor_runs() {
    local rc
    set +e
    out=$("${2:-rigforge}" doctor 2>&1)
    rc=$?
    set -e
    printf '%s\n' "$out" | sed 's/^/  doctor| /'
    case "$rc" in
    0 | 1) ;;
    *)
        echo "FAIL: doctor exited $rc ($1)"
        return 1
        ;;
    esac
    grep -q "Checking the worker" <<<"$out" || {
        echo "FAIL: doctor did not run its checks ($1)"
        return 1
    }
    echo "ok: doctor runs its checks from the packaged tree ($1, exit $rc)"
}

guest() {
    local a=$1 b=$2
    export DEBIAN_FRONTEND=noninteractive
    # shellcheck source=tests/apt-retry.sh
    . /apt-retry.sh
    apt_retry update -qq
    apt_retry install -y -qq "/debs/rigforge_${a}_all.deb" >/dev/null
    [ "$(rigforge --version)" = "RigForge $a" ] || {
        echo "FAIL: rigforge --version after install"
        return 1
    }
    echo "ok: apt install ./rigforge_${a}_all.deb, rigforge --version is $a"
    [ "$(cat /usr/lib/rigforge/.rigforge-package)" = apt ] || {
        echo "FAIL: package marker"
        return 1
    }
    echo "ok: package marker reads apt"
    lib_before=$(find /usr/lib/rigforge -printf '%p %s %T@\n' | sort | sha256sum)
    doctor_runs "no config yet"
    grep -q "no config.json" <<<"$out" || {
        echo "FAIL: doctor found a config before setup"
        return 1
    }
    cp /usr/lib/rigforge/config.minimal.json /var/lib/rigforge/config.json
    doctor_runs "config in /var/lib/rigforge"
    if grep -q "no config.json" <<<"$out"; then
        echo "FAIL: doctor did not read /var/lib/rigforge/config.json"
        return 1
    fi
    echo "ok: rigforge reads its config from RIGFORGE_STATE"
    doctor_runs "direct /usr/lib/rigforge/rigforge.sh" /usr/lib/rigforge/rigforge.sh
    if grep -q "no config.json" <<<"$out"; then
        echo "FAIL: running /usr/lib/rigforge/rigforge.sh directly did not use /var/lib/rigforge"
        return 1
    fi
    echo "ok: running /usr/lib/rigforge/rigforge.sh directly uses the package layout too"
    [ "$(find /usr/lib/rigforge -printf '%p %s %T@\n' | sort | sha256sum)" = "$lib_before" ] || {
        echo "FAIL: running rigforge wrote under /usr/lib/rigforge"
        return 1
    }
    echo "ok: nothing was written under /usr/lib/rigforge"
    echo kept >/var/lib/rigforge/state-probe
    mkdir -p /etc/systemd/system
    printf '[Service]\nEnvironment=RIGFORGE_STATE=/var/lib/rigforge\nExecStart=/var/lib/rigforge/data/worker/xmrig/build/xmrig\n' >/etc/systemd/system/xmrig.service
    printf '[Timer]\nOnCalendar=monthly\n' >/etc/systemd/system/rigforge-autotune.timer
    printf '[Service]\nExecStart=/usr/lib/rigforge/rigforge.sh autotune\n' >/etc/systemd/system/rigforge-autotune.service
    apt_retry install -y -qq "/debs/rigforge_${b}_all.deb" >/dev/null
    [ "$(rigforge --version)" = "RigForge $b" ] || {
        echo "FAIL: rigforge --version after upgrade"
        return 1
    }
    [ -f /var/lib/rigforge/config.json ] && [ -f /var/lib/rigforge/state-probe ] || {
        echo "FAIL: upgrade lost config or state"
        return 1
    }
    [ "$(cat /var/lib/rigforge/upgrade-pending 2>/dev/null)" = "$b" ] || {
        echo "FAIL: upgrade of a configured host did not queue the package upgrade"
        return 1
    }
    echo "ok: upgrade to $b keeps config and state and queues the package upgrade"
    apt-get remove -y -qq rigforge >/dev/null
    [ ! -e /usr/bin/rigforge ] && [ ! -e /usr/lib/rigforge ] || {
        echo "FAIL: remove left the code"
        return 1
    }
    [ -f /var/lib/rigforge/config.json ] && [ -f /var/lib/rigforge/state-probe ] && [ -f /etc/systemd/system/xmrig.service ] || {
        echo "FAIL: remove dropped config, state or the rendered unit"
        return 1
    }
    echo "ok: remove deletes the code and keeps config and state"
    apt-get purge -y -qq rigforge >/dev/null
    [ ! -e /var/lib/rigforge ] && [ ! -e /etc/systemd/system/xmrig.service ] && [ ! -e /etc/systemd/system/rigforge-autotune.timer ] && [ ! -e /etc/systemd/system/rigforge-autotune.service ] || {
        echo "FAIL: purge left residue"
        return 1
    }
    if dpkg -s rigforge >/dev/null 2>&1; then
        echo "FAIL: dpkg still knows rigforge after purge"
        return 1
    fi
    echo "ok: purge leaves no rigforge residue"
}

if [ "${1:-}" = --guest ]; then
    guest "$2" "$3"
    exit
fi

if ! command -v docker >/dev/null 2>&1 || ! docker info >/dev/null 2>&1 || ! command -v dpkg-deb >/dev/null 2>&1; then
    if [ -n "${CI:-}" ]; then
        echo "FAIL: CI needs docker and dpkg-deb for the package install test"
        exit 1
    fi
    echo "SKIP: package install test needs docker and dpkg-deb"
    exit 0
fi

IMAGES=$(bash "$ROOT/tests/e2e/images.sh")
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
A=$(tr -d '[:space:]' <"$ROOT/VERSION")
B="${A%.*}.$((${A##*.} + 1))"
mkdir -p "$WORK/debs"
for v in "$A" "$B"; do
    stage="$WORK/rigforge-v$v"
    mkdir -p "$stage"
    (cd "$ROOT" && cp -a rigforge.sh util systemd config.minimal.json config.reference.json README.md docs images LICENSE VERSION "$stage/")
    printf '%s\n' "$v" >"$stage/VERSION"
    tar -czf "$WORK/rigforge-v$v.tar.gz" -C "$WORK" "rigforge-v$v"
    (cd "$WORK/debs" && bash "$ROOT/scripts/build-deb.sh" "$WORK/rigforge-v$v.tar.gz" "v$v" >/dev/null)
done
STATUS=0
for image in $IMAGES; do
    echo "=================== deb install: $image ==================="
    docker run --rm -v "$WORK/debs:/debs:ro" -v "$ROOT/tests/test-deb-install.sh:/t.sh:ro" -v "$ROOT/tests/apt-retry.sh:/apt-retry.sh:ro" "$image" bash /t.sh --guest "$A" "$B" || STATUS=1
done
[ "$STATUS" = 0 ] || {
    echo "deb install: FAILED (see the failing image above)"
    exit 1
}
echo "deb install: all checks passed on $IMAGES"
