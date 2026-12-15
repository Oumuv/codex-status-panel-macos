#!/bin/zsh
set -euo pipefail
umask 077

ROOT="${0:A:h:h}"
TOOLS="$ROOT/.agents/skills/codex-status-panel-macos-package/scripts"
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

# Run the snapshot entry point against an isolated output tree, without a signing identity.
mkdir "$TEST_DIR/snapshot" "$TEST_DIR/tools"
cp "$TOOLS"/*.zsh "$TEST_DIR/tools/"
if GIT_DIR=$(git -C "$ROOT" rev-parse --absolute-git-dir) GIT_WORK_TREE="$TEST_DIR/snapshot" CODEX_STATUS_PANEL_SIGNING_IDENTITY='' \
    "$TEST_DIR/tools/package.zsh" "$TEST_DIR/snapshot" 2> "$TEST_DIR/signing-error"; then exit 1; fi
grep -q '打包需要固定签名身份' "$TEST_DIR/signing-error"
RECORDS=("$TEST_DIR/snapshot/build/"package.*/source-commit.txt(N))
[[ ${#RECORDS} == 1 && "$(<"$RECORDS[1]")" == "$(git -C "$ROOT" rev-parse HEAD)" ]]
[[ -z "$(find "$TEST_DIR/snapshot" -name source -o -name '.package.*' -o -name '*.app')" ]]

# Only the copy under TEST_DIR accepts the test signature and skips launchctl.
sed -e 's|/bin/launchctl|/usr/bin/false|g' -e 's|/usr/bin/getconf DARWIN_USER_TEMP_DIR|print -r -- "$TMPDIR/"|' \
    "$TOOLS/install.zsh" > "$TEST_DIR/preflight.zsh"
sed 's/^SIGNATURE=.*/SIGNATURE=test/' "$TEST_DIR/preflight.zsh" > "$TEST_DIR/install.zsh"
if grep -q '/bin/launchctl' "$TEST_DIR/install.zsh"; then exit 1; fi
ZIP=$("$TOOLS/assemble-package.zsh" "$FIXTURE")
[[ -s "$ZIP" && -z "$(find "$FIXTURE" -name '*.app' -o -name '.package.*')" ]]
if "$TOOLS/assemble-package.zsh" "$FIXTURE"; then exit 1; fi
if /bin/zsh "$TEST_DIR/preflight.zsh" "$ZIP"; then exit 1; fi
[[ -z "$(find "$FIXTURE" -name '*.app')" ]]

for EXPECTED in original updated; do
    /bin/zsh "$TEST_DIR/install.zsh" "$ZIP" --migrate-signing
    [[ -z "$(find "$FIXTURE" -name '*.app' -o -name backup)" ]]
    [[ "$(ls -A "$BACKUPS")" == previous.zip ]]
    /usr/bin/ditto -x -k "$BACKUPS/previous.zip" "$TEST_DIR/$EXPECTED"
    [[ "$(<"$TEST_DIR/$EXPECTED/backup/Codex 状态面板.app/Contents/MacOS/CodexStatusPanel")" == "$EXPECTED" ]]
    cmp "$CONFIG" "$TEST_DIR/$EXPECTED/backup/panel-config.json"
    print updated > "$APP/Contents/MacOS/CodexStatusPanel"
done

cp "$BACKUPS/previous.zip" "$TEST_DIR/last.zip"
print rollback > "$APP/Contents/MacOS/CodexStatusPanel"
if FAIL_PREVIEW=1 /bin/zsh "$TEST_DIR/install.zsh" "$ZIP" --migrate-signing; then exit 1; fi
[[ "$(<"$APP/Contents/MacOS/CodexStatusPanel")" == rollback && "$(<"$CONFIG")" == fixture ]]
cmp "$BACKUPS/previous.zip" "$TEST_DIR/last.zip"
[[ -z "$(find "$FIXTURE" -name '*.app' -o -name backup)" ]]

sed 's|/usr/bin/ditto "$BACKUP/$APP_NAME" "$APP"|/usr/bin/false|' "$TEST_DIR/install.zsh" > "$TEST_DIR/fail-restore.zsh"
if FAIL_PREVIEW=1 /bin/zsh "$TEST_DIR/fail-restore.zsh" "$ZIP" --migrate-signing; then exit 1; fi
SAVED=("$FIXTURE"/dist/install.*/backup/"Codex 状态面板.app/Contents/MacOS/CodexStatusPanel"(N))
[[ ${#SAVED} == 1 && "$(<"$SAVED[1]")" == rollback ]]
cmp "$BACKUPS/previous.zip" "$TEST_DIR/last.zip"
print '打包清理、同版本保护、备份轮换、预览失败回滚和恢复失败保护通过。'
