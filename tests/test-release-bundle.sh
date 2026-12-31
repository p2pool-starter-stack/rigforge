#!/usr/bin/env bash
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
BUILD="$ROOT/scripts/build-release-bundle.sh"
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT

fail() {
    printf 'FAIL: %s\n' "$1" >&2
    exit 1
}

cd "$T"
x86=rigforge-v1.2.3-x86_64-unknown-linux-musl
arm=rigforge-v1.2.3-aarch64-unknown-linux-musl
printf 'x86-binary\n' >"$x86"
printf 'arm-binary\n' >"$arm"
chmod +x "$x86" "$arm"

bash "$BUILD" v1.2.3 "$x86" "$arm" >/dev/null || fail "bundling two binaries failed"
[ -f rigforge-v1.2.3.zip ] && [ -f rigforge-v1.2.3.tar.gz ] || fail "archives missing"
printf 'PASS: zip and tar.gz are written\n'

tarlist=$(tar -tzf rigforge-v1.2.3.tar.gz)
ziplist=$(unzip -l rigforge-v1.2.3.zip)
grep -qx "rigforge-v1.2.3/bin/$x86" <<<"$tarlist" ||
    fail "tarball has no bin/$x86"
grep -qx "rigforge-v1.2.3/bin/$arm" <<<"$tarlist" ||
    fail "tarball has no bin/$arm"
grep -qx "rigforge-v1.2.3/rigforge.sh" <<<"$tarlist" ||
    fail "tarball lost the deploy tree"
grep -q '^rigforge-v1.2.3/tests/' <<<"$tarlist" &&
    fail "tarball ships tests/"
[ "$(tar -xzf rigforge-v1.2.3.tar.gz -O "rigforge-v1.2.3/bin/$x86")" = "x86-binary" ] ||
    fail "staged binary differs from the asset"
printf 'PASS: both binaries land under bin/ beside the deploy tree\n'

grep -q "rigforge-v1.2.3/bin/$arm" <<<"$ziplist" ||
    fail "zip has no bin/$arm"
printf 'PASS: the zip mirrors the tar.gz layout\n'

[ "$(grep -c . SHA256SUMS)" -eq 4 ] || fail "SHA256SUMS must list exactly four assets"
for want in rigforge-v1.2.3.zip rigforge-v1.2.3.tar.gz "$x86" "$arm"; do
    grep -q "  $want$" SHA256SUMS || fail "SHA256SUMS misses $want"
done
if command -v sha256sum >/dev/null 2>&1; then
    sha256sum -c SHA256SUMS >/dev/null || fail "SHA256SUMS does not verify the built files"
else
    shasum -a 256 -c SHA256SUMS >/dev/null || fail "SHA256SUMS does not verify the built files"
fi
printf 'PASS: SHA256SUMS covers the archives and every binary\n'

rm -f "$arm" rigforge-v1.2.3.tar.gz
mkdir -p dl && cp rigforge-v1.2.3.zip "$x86" dl/
if command -v sha256sum >/dev/null 2>&1; then
    (cd dl && sha256sum -c --ignore-missing ../SHA256SUMS >/dev/null) ||
        fail "a zip-plus-one-binary download cannot be verified"
fi
printf 'PASS: a partial download verifies with --ignore-missing\n'
rm -rf dl
rm -f "$x86" rigforge-v1.2.3.* SHA256SUMS

refused() {
    local want="$1" rc=0 out
    shift
    out=$(bash "$BUILD" "$@" 2>&1) || rc=$?
    [[ $rc = 1 && $out == *"$want"* ]] || fail "expected a refusal with '$want', got rc $rc: $out"
}
misnamed=rigforge-v1.2.3-x86_64-unknown-linux-gnu
mkdir -p a b
for f in "$x86" "$misnamed" "a/$x86" "b/$x86"; do
    printf 'x\n' >"$f"
    chmod +x "$f"
done
chmod -x "$x86"
refused "binary is missing or not executable" v1.2.3 "$x86"
chmod +x "$x86"
refused "binary must be named" v1.2.3 "$misnamed"
refused "tag must be a stable" v1.2 "$x86"
refused "duplicate binary name" v1.2.3 "a/$x86" "b/$x86"
printf 'PASS: non-executable, misnamed and duplicate binaries fail\n'

arm9=rigforge-v9.9.9-aarch64-unknown-linux-musl
printf 'arm9-binary\n' >"$arm9"
chmod +x "$arm9"
bash "$BUILD" v9.9.9 "$arm9" >/dev/null || fail "an aarch64-only bundle failed"
tarlist=$(tar -tzf rigforge-v9.9.9.tar.gz)
grep -qx "rigforge-v9.9.9/bin/$arm9" <<<"$tarlist" ||
    fail "aarch64-only bundle has no bin/$arm9"
grep -q "x86_64" <<<"$tarlist" &&
    fail "aarch64-only bundle shipped an x86_64 binary"
printf 'PASS: an aarch64-only bundle ships just the aarch64 binary\n'

rm -f SHA256SUMS
bash "$BUILD" v3.2.1 >/dev/null || fail "a bundle without binaries failed"
tar -tzf rigforge-v3.2.1.tar.gz | sort >tar.list
unzip -Z1 rigforge-v3.2.1.zip | sort >zip.list
cmp -s tar.list zip.list || fail "the two archives hold different files"
grep -qx "rigforge-v3.2.1/rigforge.sh" tar.list || fail "the bundle without binaries lost the deploy tree"
grep -qx "rigforge-v3.2.1/docs/dev/rust-port/refresh-baseline.md" tar.list || fail "the bundle lost the benchmark summary"
grep -q "^rigforge-v3.2.1/bin" tar.list && fail "the bundle without binaries has a bin/"
grep -q "/results/" tar.list && fail "the bundle ships raw benchmark results"
if command -v sha256sum >/dev/null 2>&1; then
    sha256sum -c SHA256SUMS >/dev/null || fail "SHA256SUMS does not verify the bundle without binaries"
else
    shasum -a 256 -c SHA256SUMS >/dev/null || fail "SHA256SUMS does not verify the bundle without binaries"
fi
[ "$(cut -d' ' -f3 SHA256SUMS | tr '\n' ' ')" = "rigforge-v3.2.1.zip rigforge-v3.2.1.tar.gz " ] ||
    fail "SHA256SUMS lists more than the two archives"
printf 'PASS: a bundle without binaries ships the deploy tree alone\n'

[ "$(grep -F build-release-bundle.sh "$ROOT/.github/workflows/release.yml")" = "          bash scripts/build-release-bundle.sh \"\$TAG\"" ] ||
    fail "the release ships a Rust binary before #709"
[ "$(grep -F assets "$ROOT/.github/workflows/release.yml" | sed 's/^ *//')" = 'assets=("rigforge-$TAG.zip" "rigforge-$TAG.tar.gz" "rigforge_${TAG#v}_all.deb" SHA256SUMS rigforge.rb)
"${assets[@]}"' ] || fail "the release attaches something else than the archives, the package, the formula and the checksums"
[ "$(grep -cE 'gh release (create|upload)|action-gh-release' "$ROOT/.github/workflows/release.yml")" = 1 ] || fail "the release attaches files in a second step"
grep -qiE 'cargo|rust|musl|unknown-linux|download-artifact' "$ROOT/.github/workflows/release.yml" && fail "the release workflow builds or fetches a Rust binary"
printf 'PASS: the release workflow ships no Rust binary\n'

rm -f SHA256SUMS
mkdir src
cp -a "$ROOT"/{rigforge.sh,util,systemd,config.minimal.json,config.reference.json,README.md,docs,images,LICENSE,VERSION,scripts} src/
rm -rf src/docs/dev/rust-port/results
bash src/scripts/build-release-bundle.sh v4.5.6 >/dev/null || fail "a tree without raw benchmark results cannot be bundled"
printf 'PASS: a tree without raw benchmark results is bundled\n'

printf 'PASS: all release-bundle checks passed\n'
