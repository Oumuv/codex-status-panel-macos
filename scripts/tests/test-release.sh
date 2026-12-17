#!/bin/zsh
set -euo pipefail
umask 077

ROOT=${0:A:h:h:h}

if (( $# > 1 )) || [[ -n "${1:-}" && "$1" != --package ]]; then
    print -u2 '用法：zsh scripts/tests/test-release.sh [--package]'
    exit 2
fi

# Default to the offline Git checks. The package fixture builds an app.
if [[ ${1:-} != --package ]]; then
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
    exit 0
fi

source "$ROOT/scripts/release-policy.zsh"
require_release_workspace "$ROOT"
TOOLS_REL=.agents/skills/codex-status-panel-macos-package/scripts
TEST_DIR=$(mktemp -d)
trap '/bin/rm -rf "$TEST_DIR"' EXIT
export HOME="$TEST_DIR/test home" TMPDIR="$TEST_DIR/tmp" CODEX_STATUS_PANEL_SIGNING_IDENTITY=-
export PI_CODING_AGENT_DIR="$HOME/.pi/agent"
FIXTURE="$TEST_DIR/fixture"
APP="$HOME/Applications/Codex 状态面板.app"
BACKUPS="$HOME/Library/Application Support/CodexStatusPanelBackups/package-skill"
CONFIG="$HOME/Library/Application Support/io.github.mayday-materials.codex-status-panel/panel-config.json"
mkdir -p "$TMPDIR" "$FIXTURE/Sources/CodexStatusPanel" "$FIXTURE/package" "${CONFIG:h}" "$APP/Contents/MacOS"
git -C "$ROOT" archive HEAD Resources README.md LICENSE PRIVACY.md ASSET-NOTICE.md Research/orca-exact-tab-locator/FolderOpenPlugin | tar -xf - -C "$FIXTURE"
print 'import Foundation
let args = CommandLine.arguments
let fail = ProcessInfo.processInfo.environment["FAIL_PREVIEW"] != nil && args[2].contains("installed-")
try (fail ? "different" : "preview").write(toFile: args[2], atomically: true, encoding: .utf8)' > "$FIXTURE/Sources/CodexStatusPanel/main.swift"
print '#!/bin/zsh
set -eu
/usr/bin/ditto "${0:A:h}/panel/Codex 状态面板.app" "$HOME/Applications/Codex 状态面板.app"' > "$FIXTURE/package/安装Codex状态面板.command"
print '#!/bin/zsh
set -eu
/bin/rm -rf "$HOME/Applications/Codex 状态面板.app"' > "$FIXTURE/package/卸载Codex状态面板.command"
print 'exit 0' > "$FIXTURE/package/检查Codex状态面板.command"
print original > "$APP/Contents/MacOS/CodexStatusPanel"
print fixture > "$CONFIG"

# Exercise the standard entry point in a disposable primary checkout.
TOOLS="$FIXTURE/$TOOLS_REL"
mkdir -p "$TOOLS" "$FIXTURE/scripts"
cp "$ROOT/$TOOLS_REL"/*.zsh "$TOOLS/"
cp "$ROOT/scripts/release-policy.zsh" "$FIXTURE/scripts/"
cd "$FIXTURE"
print 'build/\ndist/' > .gitignore
git init -q -b release
git add .
git -c user.name=test -c user.email=test@localhost commit -qm fixture
if CODEX_STATUS_PANEL_SIGNING_IDENTITY='' "$TOOLS/package.zsh" . 2> "$TEST_DIR/signing-error"; then exit 1; fi
grep -q '打包需要固定签名身份' "$TEST_DIR/signing-error"
RECORDS=("$FIXTURE/build/"package.*/source-commit.txt(N))
[[ ${#RECORDS} == 1 && "$(<"$RECORDS[1]")" == "$(git rev-parse HEAD)" ]]
[[ -z "$(find "$FIXTURE" -name source -o -name '.package.*' -o -name '*.app')" ]]

# Only the copy under TEST_DIR accepts the test signature and skips launchctl.
sed -e 's|/bin/launchctl|/usr/bin/false|g' -e 's|/usr/bin/getconf DARWIN_USER_TEMP_DIR|print -r -- "$TMPDIR/"|' \
    "$TOOLS/install.zsh" > "$TOOLS/preflight.zsh"
sed 's/^SIGNATURE=.*/SIGNATURE=test/' "$TOOLS/preflight.zsh" > "$TOOLS/test-install.zsh"
if grep -q '/bin/launchctl' "$TOOLS/test-install.zsh"; then exit 1; fi
sed 's|/usr/bin/ditto "$BACKUP/$APP_NAME" "$APP"|/usr/bin/false|' "$TOOLS/test-install.zsh" > "$TOOLS/fail-restore.zsh"
git add "$TOOLS"
git -c user.name=test -c user.email=test@localhost commit -qm 'isolate test installation'
ZIP=$("$TOOLS/package.zsh" .)
[[ -s "$ZIP" && -z "$(find "$FIXTURE" -name '*.app' -o -name '.package.*')" ]]
if "$TOOLS/package.zsh" .; then exit 1; fi
if /bin/zsh "$TOOLS/preflight.zsh" "$ZIP"; then exit 1; fi
[[ -z "$(find "$FIXTURE" -name '*.app')" ]]

for EXPECTED in original updated; do
    /bin/zsh "$TOOLS/test-install.zsh" "$ZIP" --migrate-signing
    [[ -z "$(find "$FIXTURE" -name '*.app' -o -name backup)" ]]
    [[ "$(ls -A "$BACKUPS")" == previous.zip ]]
    /usr/bin/ditto -x -k "$BACKUPS/previous.zip" "$TEST_DIR/$EXPECTED"
    [[ "$(<"$TEST_DIR/$EXPECTED/backup/Codex 状态面板.app/Contents/MacOS/CodexStatusPanel")" == "$EXPECTED" ]]
    cmp "$CONFIG" "$TEST_DIR/$EXPECTED/backup/panel-config.json"
    print updated > "$APP/Contents/MacOS/CodexStatusPanel"
done

cp "$BACKUPS/previous.zip" "$TEST_DIR/last.zip"
print rollback > "$APP/Contents/MacOS/CodexStatusPanel"
if FAIL_PREVIEW=1 /bin/zsh "$TOOLS/test-install.zsh" "$ZIP" --migrate-signing; then exit 1; fi
[[ "$(<"$APP/Contents/MacOS/CodexStatusPanel")" == rollback && "$(<"$CONFIG")" == fixture ]]
cmp "$BACKUPS/previous.zip" "$TEST_DIR/last.zip"
[[ -z "$(find "$FIXTURE" -name '*.app' -o -name backup)" ]]

if FAIL_PREVIEW=1 /bin/zsh "$TOOLS/fail-restore.zsh" "$ZIP" --migrate-signing; then exit 1; fi
SAVED=("$FIXTURE"/dist/install.*/backup/"Codex 状态面板.app/Contents/MacOS/CodexStatusPanel"(N))
[[ ${#SAVED} == 1 && "$(<"$SAVED[1]")" == rollback ]]
cmp "$BACKUPS/previous.zip" "$TEST_DIR/last.zip"
print '打包清理、同版本保护、备份轮换、预览失败回滚和恢复失败保护通过。'
