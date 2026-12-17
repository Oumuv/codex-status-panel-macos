#!/bin/zsh
emulate -L zsh
setopt ERR_EXIT NO_UNSET PIPE_FAIL
umask 077

if (( $# != 1 )); then
    print -u2 '用法：package.zsh <主工作区>'
    exit 2
fi

REPO=${0:A:h:h:h:h:h}
source "$REPO/scripts/release-policy.zsh"
require_release_workspace "$REPO"
[[ ${1:A} == "$REPO" ]] || release_error '目标必须是当前主工作区。'
REV=$RELEASE_SHA
git -C "$REPO" cat-file -e "${REV}:package/安装Codex状态面板.command"
SIGNING_LOCAL=.agents/skills/codex-status-panel-macos-package/signing/local
if [[ -n "$(git -C "$REPO" ls-tree -r --name-only "$REV" -- "$SIGNING_LOCAL")" || \
      -n "$(git -C "$REPO" ls-files -- "$SIGNING_LOCAL")" ]]; then
    print -u2 '签名材料目录须保留在本地，请先移除 Git 中的签名材料。'
    exit 1
fi

mkdir -p "$REPO/build"
RUN_DIR=$(mktemp -d "$REPO/build/package.XXXXXXXX")
SOURCE="$RUN_DIR/source"
TEMP_OUTPUT=''
cleanup() {
    /bin/rm -rf "$SOURCE"
    if [[ -n "$TEMP_OUTPUT" ]]; then /bin/rm -rf "$TEMP_OUTPUT"; fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP
mkdir "$SOURCE"
print -u2 -r -- "构建记录 $RUN_DIR"
print -r -- "$REV" > "$RUN_DIR/source-commit.txt"
git -C "$REPO" archive "$REV" | /usr/bin/tar -xf - -C "$SOURCE"

INFO="$SOURCE/Resources/Info.plist"
/usr/bin/plutil -lint "$INFO" >&2
VERSION=$(/usr/bin/plutil -extract CFBundleShortVersionString raw "$INFO")
BUILD=$(/usr/bin/plutil -extract CFBundleVersion raw "$INFO")
/usr/bin/grep -Fq "当前版本：\`$VERSION\`（build \`$BUILD\`）" "$SOURCE/README.md" || {
    print -u2 'README.md 的当前版本与 Info.plist 不一致。'
    exit 1
}

TOOLS="${0:A:h}"
DIST="$REPO/dist"
LABEL="io.github.mayday-materials.codex-status-panel"
[[ -n "$VERSION" ]] || release_error '构建产物缺少版本号。'
OUT="$DIST/Codex-Status-Panel-macOS-Universal-v$VERSION.zip"
if [[ -e "$OUT" || -L "$OUT" ]]; then
  echo "同版本安装包已存在：$OUT" >&2
  exit 1
fi

/bin/mkdir -p "$DIST"
TEMP_OUTPUT=$(mktemp -d "$DIST/.package.XXXXXXXX")
STAGE="$TEMP_OUTPUT/Codex状态面板-macOS"
APP="$STAGE/panel/Codex 状态面板.app"
"$TOOLS/build-app.zsh" "$SOURCE" --require-signing-identity "$STAGE/panel" >/dev/null
for ARCH in arm64 x86_64; do
  /usr/bin/lipo "$APP/Contents/MacOS/CodexStatusPanel" -verify_arch "$ARCH"
done

/bin/cp "$SOURCE/Resources/$LABEL.plist.in" "$STAGE/panel/$LABEL.plist.in"
/bin/cp "$SOURCE/Resources/default-panel-config.json" "$STAGE/panel/default-panel-config.json"
/bin/cp "$SOURCE/Resources/pi-status-bridge.ts" "$STAGE/panel/pi-status-bridge.ts"
/bin/cp "$SOURCE/README.md" "$STAGE/README.md"
/usr/bin/ditto "$SOURCE/Research/orca-exact-tab-locator/FolderOpenPlugin" "$STAGE/OrcaFolderOpenPlugin"
/usr/bin/printf 'Codex Status Panel macOS Universal v%s\n' "$VERSION" > "$STAGE/VERSION.txt"
print -r -- "$REV" > "$STAGE/SOURCE-COMMIT.txt"
/bin/cp "$SOURCE/LICENSE" "$SOURCE/PRIVACY.md" "$SOURCE/ASSET-NOTICE.md" "$STAGE/"
/bin/cp "$SOURCE/package/安装Codex状态面板.command" "$STAGE/安装Codex状态面板.command"
/bin/cp "$SOURCE/package/检查Codex状态面板.command" "$STAGE/检查Codex状态面板.command"
/bin/cp "$SOURCE/package/卸载Codex状态面板.command" "$STAGE/卸载Codex状态面板.command"
/bin/chmod +x "$STAGE"/*.command

for forbidden in pet preview shared CODEX-ONLY.txt; do
  if [[ -e "$STAGE/$forbidden" ]]; then
    echo "Forbidden stage entry exists: $forbidden" >&2
    exit 1
  fi
done

(
  cd "$STAGE"
  export LC_ALL=C
  find . -type f ! -name CHECKSUMS-SHA256.txt -print | sort |
    while IFS= read -r file; do /usr/bin/shasum -a 256 "$file"; done > CHECKSUMS-SHA256.txt
)

/usr/bin/ditto -c -k --norsrc --keepParent "$STAGE" "$TEMP_OUTPUT/panel.zip"
"$TOOLS/install.zsh" "$TEMP_OUTPUT/panel.zip" --verify-only >&2
require_release_workspace "$REPO"
require_release_source "$SOURCE"
/bin/ln "$TEMP_OUTPUT/panel.zip" "$OUT"
printf '%s\n' "$OUT"
