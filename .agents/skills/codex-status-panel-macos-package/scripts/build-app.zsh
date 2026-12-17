#!/bin/zsh
set -euo pipefail

ROOT="${1:A}"
source "${0:A:h:h:h:h:h}/scripts/release-policy.zsh"
require_release_workspace "${0:A:h:h:h:h:h}"
require_release_source "$ROOT"
if (( $# != 1 )); then
  [[ $# == 3 && "$2" == --require-signing-identity && ${3:A} == "$RELEASE_ROOT"/dist/.package.*/Codex状态面板-macOS/panel ]] ||
    release_error '打包构建只允许写入主工作区的临时打包目录。'
fi
SIGNING_FILES="${0:A:h:h}/signing/local"
SIGNING_IDENTITY="${CODEX_STATUS_PANEL_SIGNING_IDENTITY:-}"
SIGNING_OPTIONS=()
if [[ -z "$SIGNING_IDENTITY" && -f "$SIGNING_FILES/identity.txt" ]]; then
  SIGNING_IDENTITY=$(<"$SIGNING_FILES/identity.txt")
  if [[ -z "$SIGNING_IDENTITY" || "$SIGNING_IDENTITY" == *$'\n'* ]]; then
    echo "签名身份文件必须包含一行证书名称或指纹：$SIGNING_FILES/identity.txt" >&2
    exit 1
  fi
fi
if [[ -z "$SIGNING_IDENTITY" && "${2:-}" == --require-signing-identity ]]; then
  echo "打包需要固定签名身份。请按 Skill 的 references/signing.md 配置 $SIGNING_FILES/identity.txt。" >&2
  exit 1
fi
SIGNING_IDENTITY="${SIGNING_IDENTITY:--}"
if [[ "$SIGNING_IDENTITY" != - && -f "$SIGNING_FILES/signing.keychain-db" ]]; then
  SIGNING_OPTIONS=(--keychain "$SIGNING_FILES/signing.keychain-db")
fi

supports_universal_swift() {
  local compiler compatibility_library
  compiler=$(/usr/bin/xcrun --find swiftc) || return 1
  compatibility_library="${compiler:h:h}/lib/swift/macosx/libswiftCompatibility56.a"
  /usr/bin/lipo "$compatibility_library" -verify_arch arm64 2>/dev/null && \
    /usr/bin/lipo "$compatibility_library" -verify_arch x86_64 2>/dev/null
}

if [[ -z "${DEVELOPER_DIR:-}" ]] && ! supports_universal_swift; then
  for XCODE_APP in /Applications/Xcode*.app(N/); do
    if DEVELOPER_DIR="$XCODE_APP/Contents/Developer" supports_universal_swift; then
      export DEVELOPER_DIR="$XCODE_APP/Contents/Developer"
      break
    fi
  done
fi

APP="${3:-$ROOT/build}/Codex 状态面板.app"
CONTENTS="$APP/Contents"
MACOS="$CONTENTS/MacOS"
RESOURCES="$CONTENTS/Resources"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
SDK="$(/usr/bin/xcrun --sdk macosx --show-sdk-path)"
SWIFT_SOURCES=("$ROOT"/Sources/CodexStatusPanel/**/*.swift(N))

if (( ${#SWIFT_SOURCES[@]} == 0 )); then
  echo "没有找到 Swift 源文件：$ROOT/Sources/CodexStatusPanel" >&2
  exit 1
fi

if [[ -n "${3:-}" ]]; then
  /bin/mkdir -p "${APP:h}"
  /bin/mkdir "$APP"
else
  /bin/rm -rf "$APP"
fi
/bin/mkdir -p "$MACOS" "$RESOURCES"
/usr/bin/ditto "$ROOT/Resources" "$RESOURCES"
/bin/mv "$RESOURCES/Info.plist" "$CONTENTS/Info.plist"

for ARCH in arm64 x86_64; do
  /usr/bin/swiftc \
    -swift-version 5 \
    -O \
    -target "$ARCH-apple-macos12.3" \
    -sdk "$SDK" \
    -framework AppKit \
    -framework CoreGraphics \
    -framework QuartzCore \
    "${SWIFT_SOURCES[@]}" \
    -o "$TMP_DIR/CodexStatusPanel-$ARCH"
done

/usr/bin/lipo -create \
  "$TMP_DIR/CodexStatusPanel-arm64" \
  "$TMP_DIR/CodexStatusPanel-x86_64" \
  -output "$MACOS/CodexStatusPanel"

/usr/bin/codesign --force --deep "${SIGNING_OPTIONS[@]}" --sign "$SIGNING_IDENTITY" "$APP"
/usr/bin/codesign --verify --deep --strict "$APP"
echo "$APP"
