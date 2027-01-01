#!/usr/bin/env bash
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FAIL=0
check() {
    local want="$1" label="$2"
    shift 2
    "$@" >/dev/null 2>&1
    local got=$?
    if [ "$got" = "$want" ]; then
        echo "PASS: $label"
    else
        echo "FAIL: $label (exit $got, want $want)"
        FAIL=1
    fi
}

BIN="$(mktemp -d)"
trap 'rm -rf "$BIN"' EXIT
for t in bash sed dirname cat; do ln -s "$(command -v "$t")" "$BIN/$t"; done

for s in linux isolation; do
    check 1 "$s.sh exits 1 when the container runtime is missing" env PATH="$BIN" "$BIN/bash" "$ROOT/tests/e2e/$s.sh"
done
mkdir "$BIN/dead"
printf '#!/bin/sh\n[ "$1" != info ]\n' >"$BIN/dead/docker"
chmod +x "$BIN/dead/docker"
check 1 "linux.sh exits 1 when the container daemon is unreachable" env PATH="$BIN/dead:$BIN" "$BIN/bash" "$ROOT/tests/e2e/linux.sh" deploy
check 1 "isolation.sh exits 1 when the container daemon is unreachable" env PATH="$BIN/dead:$BIN" "$BIN/bash" "$ROOT/tests/e2e/isolation.sh"
check 0 "linux.sh names the unreachable daemon" bash -c '"$@" 2>&1 | grep -q "daemon not reachable"' _ env PATH="$BIN/dead:$BIN" "$BIN/bash" "$ROOT/tests/e2e/linux.sh" deploy
check 0 "isolation.sh names the unreachable daemon" bash -c '"$@" 2>&1 | grep -q "daemon not reachable"' _ env PATH="$BIN/dead:$BIN" "$BIN/bash" "$ROOT/tests/e2e/isolation.sh"
check 2 "linux.sh rejects an unknown mode" env PATH="$BIN" "$BIN/bash" "$ROOT/tests/e2e/linux.sh" bogus
check 2 "linux.sh rejects an empty mode" env PATH="$BIN" "$BIN/bash" "$ROOT/tests/e2e/linux.sh" ""
check 2 "linux.sh rejects extra arguments" env PATH="$BIN" "$BIN/bash" "$ROOT/tests/e2e/linux.sh" deploy extra

mkdir -p "$BIN/live" "$BIN/root/tests/e2e" "$BIN/root/tests/e2e-24"
cp "$ROOT/tests/e2e/linux.sh" "$ROOT/tests/e2e/images.sh" "$BIN/root/tests/e2e/"
echo 'FROM img24' >"$BIN/root/tests/e2e-24/Dockerfile"
echo 'FROM img26' >"$BIN/root/tests/e2e/Dockerfile"
printf '#!/bin/sh\necho "isolation@$1"\n[ "$1" != "${FAKE_FAIL-}" ]\n' >"$BIN/root/tests/e2e/isolation.sh"
cat >"$BIN/live/docker" <<'EOF'
#!/bin/sh
[ "$1" = run ] || exit 0
pass=deploy
case "$*" in *RIGFORGE_APPLIANCE=1*) pass=appliance ;; esac
image=
for a in "$@"; do
    [ "$a" = bash ] && break
    image="$a"
done
echo "$pass@$image"
[ "$image" != "${FAKE_FAIL-}" ]
EOF
chmod +x "$BIN/live/docker"
ran() {
    env PATH="$BIN/live:$BIN" "$BIN/bash" "$BIN/root/tests/e2e/linux.sh" "$@" | grep -xE '(deploy|appliance|isolation)@img2[46]' | tr '\n' ' '
}
check 0 "linux.sh deploy runs only the deploy pass, on 24.04 then 26.04" test "$(ran deploy)" = "deploy@img24 deploy@img26 "
check 0 "linux.sh appliance runs only the appliance pass, on 24.04 then 26.04" test "$(ran appliance)" = "appliance@img24 appliance@img26 "
check 0 "linux.sh isolation runs only the isolation pass, on 24.04 then 26.04" test "$(ran isolation)" = "isolation@img24 isolation@img26 "
ALL="deploy@img24 deploy@img26 appliance@img24 appliance@img26 isolation@img24 isolation@img26 "
check 0 "linux.sh all runs every pass in order on both images" test "$(ran all)" = "$ALL"
check 0 "linux.sh runs every pass on both images by default" test "$(ran)" = "$ALL"
for m in deploy appliance isolation; do
    for img in img24 img26; do
        check 1 "linux.sh $m fails when only its $img pass fails" env FAKE_FAIL="$img" PATH="$BIN/live:$BIN" "$BIN/bash" "$BIN/root/tests/e2e/linux.sh" "$m"
    done
done
AFTER="$(env FAKE_FAIL=img24 PATH="$BIN/live:$BIN" "$BIN/bash" "$BIN/root/tests/e2e/linux.sh" deploy | grep -xE 'deploy@img2[46]' | tr '\n' ' ')"
check 0 "linux.sh still runs the 26.04 pass after the 24.04 pass fails" test "$AFTER" = "deploy@img24 deploy@img26 "
rm "$BIN/root/tests/e2e-24/Dockerfile"
check 1 "linux.sh exits 1 when the 24.04 pin is unreadable" env PATH="$BIN/live:$BIN" "$BIN/bash" "$BIN/root/tests/e2e/linux.sh" deploy
check 0 "linux.sh names the unreadable 24.04 pin" bash -c '"$@" 2>&1 | grep -q "tests/e2e-24/Dockerfile"' _ env PATH="$BIN/live:$BIN" "$BIN/bash" "$BIN/root/tests/e2e/linux.sh" deploy
echo 'FROM img24' >"$BIN/root/tests/e2e-24/Dockerfile"
: >"$BIN/root/tests/e2e/Dockerfile"
check 1 "linux.sh exits 1 when the 26.04 pin is empty" env PATH="$BIN/live:$BIN" "$BIN/bash" "$BIN/root/tests/e2e/linux.sh" deploy
check 0 "the 24.04 e2e image is a digest-pinned ubuntu:24.04" grep -qE '^FROM ubuntu:24\.04@sha256:[0-9a-f]{64}$' "$ROOT/tests/e2e-24/Dockerfile"
check 0 "the 26.04 e2e image is a digest-pinned ubuntu:26.04" grep -qE '^FROM ubuntu:26\.04@sha256:[0-9a-f]{64}$' "$ROOT/tests/e2e/Dockerfile"

if [ "$(uname -s)" = Linux ]; then
    mkdir "$BIN/deb"
    printf '#!/bin/sh\nfor out; do :; done\n: >"$out"\n' >"$BIN/deb/dpkg-deb"
    chmod +x "$BIN/deb/dpkg-deb"
    read -r IMG24 IMG26 <<<"$(bash "$ROOT/tests/e2e/images.sh")"
    deb_run() {
        env FAKE_FAIL="$2" PATH="$BIN/live:$BIN/deb:$PATH" bash "$ROOT/tests/test-deb-install.sh" >"$BIN/deb-$1.log" 2>&1
        echo "$?" >"$BIN/deb-$1.rc"
    }
    deb_run none "" &
    deb_run img24 "$IMG24" &
    deb_run img26 "$IMG26" &
    wait
    check 0 "the deb install test passes when both images pass" grep -qx 0 "$BIN/deb-none.rc"
    for img in img24 img26; do
        check 0 "the deb install test fails when only its $img run fails" grep -qx 1 "$BIN/deb-$img.rc"
    done
    for run in none img24; do
        check 0 "the deb install test runs on 24.04 then 26.04 (failing: $run)" test "$(sed -n 's/^deploy@//p' "$BIN/deb-$run.log" | tr '\n' ' ')" = "$IMG24 $IMG26 "
    done
else
    echo "SKIP: the deb install image loop needs the GNU tools the .deb builder uses"
fi

mkdir "$BIN/iso"
cat >"$BIN/iso/docker" <<'EOF'
#!/bin/sh
echo "$*" >>"$DOCKER_LOG"
[ "$1" != run ]
EOF
printf '#!/bin/sh\nexit 0\n' >"$BIN/iso/sleep"
chmod +x "$BIN/iso/docker" "$BIN/iso/sleep"
check 1 "isolation.sh fails when the image it is given cannot be prepared" env DOCKER_LOG="$BIN/iso.log" PATH="$BIN/iso:$BIN" "$BIN/bash" "$ROOT/tests/e2e/isolation.sh" img-given
check 0 "isolation.sh prepares the image it is given" grep -qE '^run .* img-given bash -c ' "$BIN/iso.log"
check 1 "isolation.sh prepares no other image" bash -c 'grep -E "^run " "$1" | grep -vqE " img-given bash -c "' _ "$BIN/iso.log"
check 1 "isolation.sh refuses to run without an image" env DOCKER_LOG="$BIN/iso-none.log" PATH="$BIN/iso:$BIN" "$BIN/bash" "$ROOT/tests/e2e/isolation.sh"
check 1 "isolation.sh without an image starts no container" grep -q '^run ' "$BIN/iso-none.log"

GATE_LINE="$(grep -F 'scripts/require-success.sh' "$ROOT/.github/workflows/ci.yml")"
for id in deploy appliance isolation allowlist; do
    check 0 "ci.yml gates the $id step" grep -qE "^ +id: assert_$id\$" "$ROOT/.github/workflows/ci.yml"
    var="$(printf '%s' "$id" | tr '[:lower:]' '[:upper:]')"
    check 0 "ci.yml maps $var to the $id outcome" grep -qE "^ +$var: \\$\\{\\{ steps\\.assert_$id\\.outcome \\}\\}\$" "$ROOT/.github/workflows/ci.yml"
    case "$id" in
    allowlist) run='run: docker run .* bash /src/tests/test-api-allowlist-linux\.sh' ;;
    *) run="run: bash tests/e2e/linux\\.sh $id" ;;
    esac
    check 0 "ci.yml runs the $id pass in the $id step" bash -c 'grep -A4 -E "^ +id: assert_$1\$" "$2" | grep -qE -- "^ +$3\$"' _ "$id" "$ROOT/.github/workflows/ci.yml" "$run"
    case "$id" in
    allowlist) cond=" \\&\\& steps\\.setup_allowlist_image\\.outcome == 'success'" ;;
    *) cond="" ;;
    esac
    check 0 "ci.yml runs the $id step after a failed sibling" bash -c 'grep -A1 -E "^ +id: assert_$1\$" "$2" | grep -qE "^ +if: \\\$\{\{ !cancelled\(\)$3 \}\}\$"' _ "$id" "$ROOT/.github/workflows/ci.yml" "$cond"
    case "$GATE_LINE" in
    *"\"$id=\$$var\""*) echo "PASS: gate line lists $id" ;;
    *)
        echo "FAIL: gate line lists $id"
        FAIL=1
        ;;
    esac
done
check 0 "ci.yml always runs the gate step" bash -c 'grep -A1 -E "^ +id: assert_docker_modes\$" "$1" | grep -qE "^ +if: \\\$\{\{ always\(\) \}\}\$"' _ "$ROOT/.github/workflows/ci.yml"
check 1 "ci.yml lets no step continue on error" grep -q 'continue-on-error' "$ROOT/.github/workflows/ci.yml"

G="$ROOT/scripts/require-success.sh"
check 0 "gate: all children success" bash "$G" a=success b=success
check 1 "gate: failure blocks" bash "$G" a=success b=failure
check 1 "gate: cancelled blocks" bash "$G" a=success b=cancelled
check 1 "gate: skipped blocks" bash "$G" a=success b=skipped
check 1 "gate: absent result blocks" bash "$G" a=success b=
check 1 "gate: no children blocks" bash "$G"
check 1 "gate: an argument without a name=result form blocks" bash "$G" success
check 1 "gate: a result without a name blocks" bash "$G" =success
exit "$FAIL"
