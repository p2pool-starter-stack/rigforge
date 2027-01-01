#!/usr/bin/env bash
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
SCRIPT="${XMRIG_BUMP_SCRIPT:-$ROOT/scripts/xmrig-bump.sh}"
WF="$ROOT/.github/workflows/xmrig-bump.yml"
SCRATCH=$(mktemp -d)
trap 'rm -rf "$SCRATCH"' EXIT
fail() {
    printf 'FAIL: %s\n' "$1" >&2
    exit 1
}

newer() { bash "$SCRIPT" newer "$1" "$2"; }
newer v6.26.0 v6.26.1 || fail "a newer upstream release must be bumped to"
newer v6.26.0 v6.27.0 || fail "a newer minor release must be bumped to"
newer v6.9.0 v6.10.0 || fail "versions must compare numerically, not as text"
! newer v6.26.0 v6.26.0 || fail "an equal pin must not open a bump"
! newer v6.26.0 v6.25.9 || fail "a pulled or older upstream release must not open a downgrade PR"
! newer v6.26.0 v6.9.0 || fail "v6.9.0 is older than v6.26.0"

mkdir "$SCRATCH/bin"
cat >"$SCRATCH/bin/gh" <<'GH'
#!/usr/bin/env bash
[ -z "${STUB_FAIL:-}" ] || exit 1
case "$4" in
open) printf '%s\n' "$STUB_OPEN" ;;
closed) printf '%s\n' "$STUB_CLOSED" ;;
esac | jq -r "${10}"
GH
chmod +x "$SCRATCH/bin/gh"
own='[{"number":1,"headRepositoryOwner":{"login":"o"}}]'
fork='[{"number":2,"headRepositoryOwner":{"login":"evil"}}]'
pr_state() { PATH="$SCRATCH/bin:$PATH" GITHUB_REPOSITORY_OWNER=o STUB_OPEN=$1 STUB_CLOSED=$2 bash "$SCRIPT" state bot/x; }
[ "$(pr_state '[]' "$own")" = declined ] || fail "a closed bump PR with none open is a human decline and must stay declined"
[ "$(pr_state '[]' '[]')" = none ] || fail "no PR at all is not a decline"
[ "$(pr_state "$own" "$own")" = open ] || fail "an open bump PR is not a decline"
[ "$(pr_state "$fork" '[]')" = none ] || fail "a fork PR squatting on the bot branch name must not suppress the bump"
[ "$(pr_state '[]' "$fork")" = none ] || fail "a closed fork PR must not read as a decline"
! PATH="$SCRATCH/bin:$PATH" GITHUB_REPOSITORY_OWNER=o STUB_FAIL=1 STUB_OPEN='[]' STUB_CLOSED='[]' bash "$SCRIPT" state bot/x >/dev/null 2>&1 ||
    fail "a failed gh query must fail the run, not read as no PR or a decline"

OLD=$(printf 'a%.0s' $(seq 40))
NEW=$(printf 'b%.0s' $(seq 40))
BR=bot/xmrig-v1.1.0
MSG="chore: bump the XMRig pin to v1.1.0 (bot, build-verified)"
git init -q --bare "$SCRATCH/origin.git"
git init -q -b trunk "$SCRATCH/work"
cd "$SCRATCH/work"
git config user.name t
git config user.email t@t
# shellcheck disable=SC2016
printf 'XMRIG_VERSION="${XMRIG_VERSION:-v1.0.0}"\nXMRIG_COMMIT="${XMRIG_COMMIT:-%s}"\n' "$OLD" >rigforge.sh
printf 'orig\n' >other.txt
git add -A
git commit -qm base
git remote add origin "$SCRATCH/origin.git"
git push -q origin trunk
export ORIGIN_URL="$SCRATCH/origin.git"
remote() { git -C "$SCRATCH/origin.git" "$@"; }

! bash "$SCRIPT" pushed "$BR" v1.1.0 "$NEW" || fail "pushed must fail before any run has pushed the bump branch"
printf 'tampered by the build\n' >other.txt
bash "$SCRIPT" prepare "$BR" v1.0.0 v1.1.0 "$NEW" >/dev/null 2>&1 || fail "prepare must succeed on a fresh bump"
bash "$SCRIPT" pushed "$BR" v1.1.0 "$NEW" || fail "pushed must succeed once a run has pushed the bump branch, so the next run skips the build"
! bash "$SCRIPT" pushed "$BR" v1.1.0 "$OLD" || fail "pushed must fail when the branch pins another commit, so a moved tag is rebuilt not relabelled"
! bash "$SCRIPT" pushed "$BR" v1.2.0 "$NEW" || fail "pushed must fail when the branch pins another tag, so a moved tag is rebuilt not relabelled"
[ "$(remote show "$BR:other.txt")" = orig ] ||
    fail "only rigforge.sh may be committed; a file the build touched must never ride along"
[ "$(remote diff --name-only trunk "$BR")" = rigforge.sh ] ||
    fail "the bump commit must change exactly rigforge.sh"
remote show "$BR:rigforge.sh" | grep -q "XMRIG_VERSION:-v1.1.0}" || fail "the version pin must be rewritten"
remote show "$BR:rigforge.sh" | grep -q "XMRIG_COMMIT:-$NEW}" || fail "the commit pin must be rewritten"

git checkout -q trunk
git branch -q -D "$BR"
git checkout -q -- .
bash "$SCRIPT" prepare "$BR" v1.0.0 v1.1.0 "$NEW" >/dev/null 2>&1 ||
    fail "a rerun after an interrupted run must reuse the pushed branch instead of failing on a non-fast-forward push"

git checkout -q trunk
git branch -q -D "$BR"
git push -q origin ":refs/heads/$BR"
git checkout -q -b stale
git commit -q --allow-empty -m interrupted
git push -q origin "stale:refs/heads/$BR"
git checkout -q trunk
bash "$SCRIPT" prepare "$BR" v1.0.0 v1.1.0 "$NEW" >/dev/null 2>&1 ||
    fail "a branch left behind by an interrupted run must be built on, not force-pushed over"
[ "$(remote log --format=%s -1 "$BR")" = "$MSG" ] || fail "the bump commit must sit on top of the reused branch"
[ "$(remote log --format=%s -2 "$BR" | tail -1)" = interrupted ] || fail "the interrupted run's commit must be kept"

git checkout -q trunk
git branch -q -D "$BR"
printf 'moved on\n' >other.txt
git commit -q -am "develop moves on"
bash "$SCRIPT" prepare "$BR" v1.0.0 v1.1.0 "$NEW" >/dev/null 2>&1 ||
    fail "a bump branch cut from an older develop must still be reusable"

git checkout -q trunk
git branch -q -D "$BR"
git push -q origin ":refs/heads/$BR"
git checkout -q -b smuggle
printf 'x\n' >smuggled.txt
git add smuggled.txt
git commit -q -m smuggle
git push -q origin "smuggle:refs/heads/$BR"
git checkout -q trunk
! bash "$SCRIPT" prepare "$BR" v1.0.0 v1.1.0 "$NEW" >/dev/null 2>&1 ||
    fail "a pre-existing branch carrying changes beyond rigforge.sh must not be built on"

grep -q 'group: xmrig-bump' "$WF" ||
    fail "overlapping runs (cron plus a manual dispatch) must be serialized by a concurrency group"
grep -q 'xmrig-bump.sh newer' "$WF" || fail "the workflow must use the version-order guard"
grep -q 'xmrig-bump.sh state' "$WF" || fail "the workflow must honour a declined bump"
grep -q 'fetch-depth: 0' "$WF" || fail "the reuse check compares with the common ancestor, so the checkout needs the full history"
grep -q 'xmrig-bump.sh prepare' "$WF" || fail "the workflow must prepare the branch through the tested script"
grep -q 'xmrig-bump.sh pushed' "$WF" || fail "the workflow must detect an already-pushed bump branch"
grep -q 'actions/create-github-app-token@acaece7d8da19e4b5d04e168913c70a76932682e' "$WF" || fail "the bump PR must be opened with an app token, not the workflow token"
grep -q 'app-id: ${{ vars.FORMULA_BOT_APP_ID }}' "$WF" || fail "the app token must come from the configured bot app"
grep -q 'private-key: ${{ secrets.FORMULA_BOT_PRIVATE_KEY }}' "$WF" || fail "the app token must come from the configured bot app key"
grep -q 'GH_TOKEN: ${{ steps.app.outputs.token }}' "$WF" || fail "the PR-open step must use the app token"
! grep -q 'gh workflow run' "$WF" || fail "an app-token PR triggers pull_request checks by itself; manual dispatch must go"
grep -q "steps.detect.outputs.prepared != 'true'" "$WF" || fail "the build-verify step must be skipped when a prior run already pushed the branch"
grep -q 'echo "prepared=true" >>"$GITHUB_OUTPUT"' "$WF" || fail "the detect step must write the prepared output the build step reads"
grep -q 'steps.detect.outputs.prepared' "$WF" || fail "the build gate and the PR body must read the same prepared output"
grep -q 'PREPARED: ${{ steps.detect.outputs.prepared }}' "$WF" || fail "the PR body must read the prepared output through env, not inline in the run block"
grep -q 'if \[ "$PREPARED" = true \]' "$WF" || fail "the PR body must branch on the PREPARED env value"
! grep -q 'if \[ "${{ steps.detect.outputs.prepared }}" = true \]' "$WF" || fail "no template expansion may appear inside a run block"
grep -q 'Push the bump branch with the workflow token' "$WF" ||
    fail "the bump branch must be pushed in its own step with the workflow token, so a run that cannot mint the app token still leaves the verified branch behind"
[ "$(grep -c 'xmrig-bump.sh prepare' "$WF")" = 1 ] ||
    fail "the branch must be prepared and pushed in exactly one step"
notes_line=$(grep -n 'Flag security wording' "$WF" | cut -d: -f1)
guard_line=$(grep -n 'Require the bot app credentials' "$WF" | cut -d: -f1)
build_line=$(grep -n 'Build-verify the new pin' "$WF" | cut -d: -f1)
push_line=$(grep -n 'Push the bump branch with the workflow token' "$WF" | cut -d: -f1)
prepare_line=$(grep -n 'xmrig-bump.sh prepare' "$WF" | cut -d: -f1)
app_line=$(grep -n 'id: app' "$WF" | cut -d: -f1)
open_line=$(grep -n 'Open the bump PR' "$WF" | cut -d: -f1)
[ "$notes_line" -lt "$guard_line" ] && [ "$guard_line" -lt "$build_line" ] && [ "$build_line" -lt "$push_line" ] && [ "$push_line" -lt "$app_line" ] && [ "$app_line" -lt "$open_line" ] ||
    fail "the notes step must precede the app guard, the guard must precede the build, the branch must be pushed after the build and before the app token is minted, and the PR must be opened last"
[ "$prepare_line" -gt "$push_line" ] && [ "$prepare_line" -lt "$app_line" ] ||
    fail "the push step must prepare the branch, so the pushed branch exists before the app token is minted"
push_block=$(sed -n "${push_line},${app_line}p" "$WF")
grep -qF 'GH_TOKEN: ${{ github.token }}' <<<"$push_block" ||
    fail "the branch push must authenticate with the workflow token; the app token is minted only to open the PR"
grep -qxF "        if: steps.detect.outputs.stale == 'true'" <<<"$push_block" ||
    fail "the branch push must run for every stale bump, so a run whose app token fails still leaves the verified branch behind"
! grep -q 'continue-on-error' "$WF" ||
    fail "a failed app token or PR step must end the run red, not pass with continue-on-error"

printf 'PASS: xmrig bump guards\n'
