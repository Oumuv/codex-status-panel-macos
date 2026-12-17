#!/bin/zsh
set -euo pipefail
umask 077

ROOT=${0:A:h:h}
TMP=$(mktemp -d)
trap '/bin/rm -rf "$TMP"' EXIT
export HOME="$TMP" GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR
export GIT_AUTHOR_NAME=test GIT_COMMITTER_NAME=test
export GIT_AUTHOR_EMAIL=test@localhost GIT_COMMITTER_EMAIL=test@localhost
git init -q --bare "$TMP/remote.git"
git init -q -b main "$TMP/primary repo"
cd "$TMP/primary repo"
mkdir scripts
cp "$ROOT"/scripts/release-{policy,hook}.zsh scripts/
print 'build/' > .gitignore
git add .
git commit -qm base
git remote add origin "$TMP/remote.git"
git switch -qc release
git switch -qc feature
print feature > feature
git add feature
git commit -qm feature
git switch -q release
git merge --ff-only -q feature
SHA=$(git rev-parse HEAD)
POLICY=$PWD/scripts/release-policy.zsh

reject() {
    local expected=$1
    shift
    if "$@" > "$TMP/log" 2>&1 || ! grep -Fq "$expected" "$TMP/log"; then
        print -u2 -r -- "Unexpected result for $*"
        cat "$TMP/log" >&2
        exit 1
    fi
}

zsh "$POLICY" check
print dirty > unexpected
reject '未提交改动' zsh "$POLICY" check
rm unexpected
mkdir -p build/package.test/source
print "$SHA" > build/package.test/source-commit.txt
zsh -c 'source "$1"; require_release_workspace "$PWD"; require_release_source "$PWD/build/package.test/source"' _ "$POLICY"
reject '隔离源码快照' zsh -c 'source "$1"; require_release_workspace "$PWD"; require_release_source "$PWD/build"' _ "$POLICY"
print stale > build/package.test/source-commit.txt
reject '来源提交' zsh -c 'source "$1"; require_release_workspace "$PWD"; require_release_source "$PWD/build/package.test/source"' _ "$POLICY"
git worktree add -q "$TMP/linked" feature
(
    cd "$TMP/linked"
    reject '主工作区' zsh scripts/release-policy.zsh check
    reject '主工作区' zsh "$POLICY" check
)
print existing > .git/hooks/pre-push
reject '未覆盖' zsh "$POLICY" enable-hooks
[[ "$(<.git/hooks/pre-push)" == existing && ! -e .git/hooks/reference-transaction ]]
rm .git/hooks/pre-push
zsh "$POLICY" enable-hooks
reject '完整提交 SHA' zsh "$POLICY" accept "$(git rev-parse main)"
reject '拒绝更新' git push origin release
reject '拒绝更新' git push origin feature:release
reject '拒绝更新' git push origin HEAD:refs/heads/other
reject '拒绝更新' git push origin HEAD:main
reject '尚未验收' zsh "$POLICY" merge-main
[[ $(git branch --show-current) == release && -z "$(git status --porcelain)" ]]
reject '拒绝更新' git update-ref refs/heads/main "$SHA" "$(git rev-parse main)"
[[ $(git rev-parse main) != "$SHA" ]]
git switch -q main
reject '切换到 release' zsh "$POLICY" check
reject '拒绝更新' git merge --ff-only release
[[ $(git rev-parse main) != "$SHA" ]]
# Git can stage the fixture files before the reference hook blocks the update.
if git ls-files --error-unmatch feature >/dev/null 2>&1; then
    git restore --staged --worktree -- feature
fi
git switch -q release
zsh "$POLICY" accept "$SHA"
git push -q origin release
zsh "$POLICY" merge-main
git push -q origin main
[[ $(git rev-parse main) == "$SHA" ]]
git switch -q release
git commit --allow-empty -qm followup
reject '拒绝更新' git push origin release
reject '拒绝更新' git update-ref refs/heads/main "$(git rev-parse release)" "$SHA"
[[ $(git rev-parse main) == "$SHA" && $(git rev-parse origin/release) == "$SHA" ]]
print 'release-policy: workspace, snapshot, hooks, acceptance, fast-forward and invalidation passed'
