#!/bin/zsh
emulate -L zsh
setopt ERR_EXIT NO_UNSET PIPE_FAIL
umask 077

if (( $# < 1 || $# > 2 )) || [[ -n "${2:-}" && "$2" != --working-tree ]]; then
    print -u2 '用法：package.zsh <repo> [--working-tree]'
    exit 2
fi

REPO=$(git -C "$1" rev-parse --show-toplevel)
REV=$(git -C "$REPO" rev-parse --verify HEAD)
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
trap '/bin/rm -rf "$SOURCE"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP
mkdir "$SOURCE"
print -u2 -r -- "构建记录 $RUN_DIR"
print -r -- "$REV" > "$RUN_DIR/source-commit.txt"
git -C "$REPO" archive "$REV" | /usr/bin/tar -xf - -C "$SOURCE"
if [[ "${2:-}" == --working-tree ]]; then
    git -C "$REPO" diff --check "$REV"
    git -C "$REPO" diff --binary --no-ext-diff --no-textconv "$REV" -- > "$RUN_DIR/working-tree.patch"
    if [[ -s "$RUN_DIR/working-tree.patch" ]]; then
        GIT_CEILING_DIRECTORIES="$RUN_DIR" git -C "$SOURCE" apply "$RUN_DIR/working-tree.patch"
    fi
fi

INFO="$SOURCE/Resources/Info.plist"
/usr/bin/plutil -lint "$INFO" >&2
VERSION=$(/usr/bin/plutil -extract CFBundleShortVersionString raw "$INFO")
BUILD=$(/usr/bin/plutil -extract CFBundleVersion raw "$INFO")
/usr/bin/grep -Fq "当前版本：\`$VERSION\`（build \`$BUILD\`）" "$SOURCE/README.md" || {
    print -u2 'README.md 的当前版本与 Info.plist 不一致。'
    exit 1
}

"${0:A:h}/assemble-package.zsh" "$SOURCE" "$REPO/dist"
