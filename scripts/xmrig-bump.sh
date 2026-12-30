#!/usr/bin/env bash
set -Eeuo pipefail

own_prs() {
    local n
    n=$(gh pr list --state "$1" --head "$2" --json number,headRepositoryOwner \
        --jq "map(select(.headRepositoryOwner.login==\"${GITHUB_REPOSITORY_OWNER}\")) | length") || return 1
    printf '%s\n' "$n"
}

case "${1:-}" in
newer)
    [ "$2" != "$3" ] || exit 1
    [ "$(printf '%s\n%s\n' "${2#v}" "${3#v}" | sort -V | tail -1)" = "${3#v}" ]
    ;;
state)
    open=$(own_prs open "$2")
    closed=$(own_prs closed "$2")
    if [ "$open" != 0 ]; then
        echo open
    elif [ "$closed" != 0 ]; then
        echo declined
    else
        echo none
    fi
    ;;
pushed)
    [ -n "$(git ls-remote "$ORIGIN_URL" "refs/heads/${2}")" ] || exit 1
    git fetch -q "$ORIGIN_URL" "$2"
    pins=$(git show FETCH_HEAD:rigforge.sh)
    grep -q "XMRIG_VERSION:-${3}}" <<<"$pins" && grep -q "XMRIG_COMMIT:-${4}}" <<<"$pins"
    ;;
prepare)
    branch=$2 current=$3 tag=$4 commit=$5
    tip=$(git ls-remote "$ORIGIN_URL" "refs/heads/${branch}")
    if [ -n "$tip" ]; then
        git fetch "$ORIGIN_URL" "$branch"
        changed=$(git diff --name-only HEAD...FETCH_HEAD)
        if printf '%s\n' "$changed" | grep -qvx -e rigforge.sh -e ''; then
            echo "branch ${branch} carries changes beyond rigforge.sh; refusing to build on it" >&2
            exit 1
        fi
        git checkout -b "$branch" FETCH_HEAD
    else
        git checkout -b "$branch"
    fi
    sed -i.bak "s|XMRIG_VERSION:-${current}}|XMRIG_VERSION:-${tag}}|" rigforge.sh
    sed -i.bak "s|XMRIG_COMMIT:-[0-9a-f]\{40\}}|XMRIG_COMMIT:-${commit}}|" rigforge.sh
    rm -f rigforge.sh.bak
    grep -q "XMRIG_VERSION:-${tag}}" rigforge.sh
    grep -q "XMRIG_COMMIT:-${commit}}" rigforge.sh
    git config user.name "github-actions[bot]"
    git config user.email "41898282+github-actions[bot]@users.noreply.github.com"
    git add rigforge.sh
    if ! git diff --cached --quiet; then
        git commit -qm "chore: bump the XMRig pin to ${tag} (bot, build-verified)"
    fi
    git push "$ORIGIN_URL" "$branch"
    ;;
*)
    echo "usage: xmrig-bump.sh newer|state|pushed|prepare" >&2
    exit 2
    ;;
esac
