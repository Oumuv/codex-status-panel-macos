#!/bin/zsh
set -euo pipefail

TOOLS="${0:A:h}"
ROOT="${1:A}"
APP="$ROOT/build/Codex 状态面板.app"
STAGE_ROOT="$ROOT/build/release"
STAGE="$STAGE_ROOT/Codex状态面板-macOS"
LABEL="io.github.mayday-materials.codex-status-panel"

VERSION="$(
  /usr/bin/plutil -extract CFBundleShortVersionString raw \
    "$ROOT/Resources/Info.plist"
)"
[[ -n "$VERSION" ]] || {
  echo "构建产物缺少 CFBundleShortVersionString" >&2
  exit 1
}
OUT="$ROOT/dist/Codex-Status-Panel-macOS-Universal-v$VERSION.zip"
if [[ -e "$OUT" || -L "$OUT" ]]; then
  echo "同版本安装包已存在：$OUT" >&2
  exit 1
fi

"$TOOLS/build-app.zsh" "$ROOT" --require-signing-identity >/dev/null
for ARCH in arm64 x86_64; do
  /usr/bin/lipo "$APP/Contents/MacOS/CodexStatusPanel" -verify_arch "$ARCH"
done

/bin/rm -rf "$STAGE"
/bin/mkdir -p "$STAGE/panel" "$ROOT/dist"

/usr/bin/ditto "$APP" "$STAGE/panel/Codex 状态面板.app"
/bin/cp "$ROOT/Resources/$LABEL.plist.in" "$STAGE/panel/$LABEL.plist.in"
/bin/cp "$ROOT/Resources/default-panel-config.json" "$STAGE/panel/default-panel-config.json"
/bin/cp "$ROOT/Resources/pi-status-bridge.ts" "$STAGE/panel/pi-status-bridge.ts"
/bin/cp "$ROOT/README.md" "$STAGE/README.md"
/usr/bin/ditto "$ROOT/Research/orca-exact-tab-locator/FolderOpenPlugin" "$STAGE/OrcaFolderOpenPlugin"
/usr/bin/printf 'Codex Status Panel macOS Universal v%s\n' "$VERSION" > "$STAGE/VERSION.txt"
/bin/cp "$ROOT/LICENSE" "$ROOT/PRIVACY.md" "$ROOT/ASSET-NOTICE.md" "$STAGE/"
/bin/cp "$ROOT/package/安装Codex状态面板.command" "$STAGE/安装Codex状态面板.command"
/bin/cp "$ROOT/package/检查Codex状态面板.command" "$STAGE/检查Codex状态面板.command"
/bin/cp "$ROOT/package/卸载Codex状态面板.command" "$STAGE/卸载Codex状态面板.command"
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

TEMP_OUTPUT=$(mktemp -d "$ROOT/dist/.package.XXXXXXXX")
trap '/bin/rm -rf "$TEMP_OUTPUT"' EXIT
/usr/bin/ditto -c -k --norsrc --keepParent "$STAGE" "$TEMP_OUTPUT/panel.zip"
"$TOOLS/install.zsh" "$TEMP_OUTPUT/panel.zip" --verify-only >&2
/bin/ln "$TEMP_OUTPUT/panel.zip" "$OUT"
printf '%s\n' "$OUT"
