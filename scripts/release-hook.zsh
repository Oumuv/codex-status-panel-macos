#!/bin/zsh
# Installed as pre-push and reference-transaction in the shared Git directory.
set -euo pipefail

require_accepted_release() {
    local target=$1 accepted release
    accepted=$(git config --local --get panel.acceptedRelease || true)
    release=$(git rev-parse --verify -q refs/heads/release || true)
    if [[ -z "$release" || "$target" != "$release" || "$target" != "$accepted" ]]; then
        print -u2 '拒绝更新。只有已明确验收的当前 release 提交可以推送或快进合入 main。'
        exit 1
    fi
}

case ${0:t} in
    pre-push)
        candidate=$(git rev-parse --verify -q refs/heads/release || true)
        while read -r local_ref sha remote_ref old; do
            if [[ "$sha" == "$candidate" || "$local_ref" == refs/heads/release || "$remote_ref" == refs/heads/release ||
                  "$remote_ref" == refs/heads/main ]]; then
                require_accepted_release "$sha"
            fi
        done
        ;;
    reference-transaction)
        # A fast-forward does not run pre-merge-commit.
        [[ $1 == prepared ]] || exit 0
        while read -r old sha ref; do
            [[ "$ref" == refs/heads/main && "$old" != "$sha" ]] || continue
            require_accepted_release "$sha"
            git merge-base --is-ancestor "$old" "$sha" || exit 1
        done
        ;;
esac
