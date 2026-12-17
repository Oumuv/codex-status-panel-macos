#!/bin/zsh
emulate -L zsh
setopt ERR_EXIT NO_UNSET PIPE_FAIL
umask 077

MODE=${2:-}
if (( $# < 1 || $# > 2 )) || [[ -n "$MODE" && "$MODE" != --verify-only && "$MODE" != --migrate-signing ]]; then
    print -u2 '用法：install.zsh <本机生成的 ZIP> [--verify-only | --migrate-signing]'
    exit 2
fi

ARCHIVE=${1:A}
if [[ "$MODE" != --verify-only ]]; then
    source "${0:A:h:h:h:h:h}/scripts/release-policy.zsh"
    require_release_workspace "${0:A:h:h:h:h:h}"
    [[ ${ARCHIVE:h} == "$RELEASE_ROOT/dist" ]] || release_error '请使用主工作区 dist 中的安装包。'
fi
[[ -f "$ARCHIVE" ]]
if [[ "$MODE" == --verify-only ]]; then
    RUN_DIR=$(mktemp -d)
else
    RUN_DIR=$(mktemp -d "${ARCHIVE:h}/install.XXXXXXXX")
    print -r -- "安装记录 $RUN_DIR"
fi

PACKAGE_NAME=Codex状态面板-macOS
PACKAGE="$RUN_DIR/$PACKAGE_NAME"
if [[ "$MODE" == --verify-only ]]; then
    trap '/bin/rm -rf "$RUN_DIR"' EXIT
else
    trap '/bin/rm -rf "$PACKAGE"' EXIT
fi
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP
APP_NAME='Codex 状态面板.app'
BINARY='Contents/MacOS/CodexStatusPanel'
PACKAGE_APP="$PACKAGE/panel/$APP_NAME"
LABEL=io.github.mayday-materials.codex-status-panel
DEFAULT_CONFIG="$PACKAGE/panel/default-panel-config.json"
INSTALLER="$PACKAGE/安装Codex状态面板.command"
UNINSTALLER="$PACKAGE/卸载Codex状态面板.command"
CHECKER="$PACKAGE/检查Codex状态面板.command"

/usr/bin/tar -tf "$ARCHIVE" > "$RUN_DIR/package-files.txt"
if /usr/bin/grep -v "^$PACKAGE_NAME/" "$RUN_DIR/package-files.txt" >&2 || \
    /usr/bin/grep -Ei '(^|/)(\.\.|\.env[^/]*|panel-config\.json|panel-health\.json|[^/]+\.log|__MACOSX)(/|$)' "$RUN_DIR/package-files.txt" >&2; then
    print -u2 '安装包含有意外路径。'
    exit 1
fi
/usr/bin/ditto -x -k "$ARCHIVE" "$RUN_DIR"
(cd "$PACKAGE" && /usr/bin/shasum -a 256 --quiet -c CHECKSUMS-SHA256.txt)
/usr/bin/codesign --verify --deep --strict "$PACKAGE_APP"
/usr/bin/lipo "$PACKAGE_APP/$BINARY" -verify_arch "$(/usr/bin/uname -m)"
/usr/bin/plutil -lint "$PACKAGE/panel/$LABEL.plist.in" >/dev/null
[[ -s "$DEFAULT_CONFIG" && -x "$INSTALLER" && -x "$UNINSTALLER" && -x "$CHECKER" ]]
print -r -- "安装包校验通过：$(/usr/bin/lipo -archs "$PACKAGE_APP/$BINARY")"
[[ "$MODE" != --verify-only ]] || exit 0
require_release_commit "$PACKAGE/SOURCE-COMMIT.txt"

SIGNATURE=$(/usr/bin/codesign -dv "$PACKAGE_APP" 2>&1)
if [[ "$SIGNATURE" == *'Signature=adhoc'* ]]; then
    print -u2 '此包使用临时签名，重装可能丢失辅助功能授权。请配置固定签名并重新打包。'
    exit 1
fi
PACKAGE_BUNDLE_ID=$(/usr/bin/plutil -extract CFBundleIdentifier raw "$PACKAGE_APP/Contents/Info.plist")
if [[ "$PACKAGE_BUNDLE_ID" != "$LABEL" ]]; then
    print -u2 '安装包的 Bundle ID 与面板安装项不一致。'
    exit 1
fi

# The last quota probe in the project checker connects to the configured provider.
/usr/bin/sed 's/if "\$BIN" --print-quota; then/if true; then/' "$CHECKER" > "$RUN_DIR/check-offline.zsh"
if /usr/bin/grep -q -- '--print-quota' "$RUN_DIR/check-offline.zsh"; then
    print -u2 '安装检查脚本的额度查询方式有变化，请核对离线检查入口。'
    exit 1
fi
for PREVIEW in multiple completed; do
    "$PACKAGE_APP/$BINARY" --render-preview "$RUN_DIR/package-$PREVIEW.png" --preview-task "$PREVIEW" --fixture-panel-config "$DEFAULT_CONFIG" >/dev/null
done

APP="$HOME/Applications/$APP_NAME"
AGENT_DIR="$HOME/Library/LaunchAgents"
CONFIG_DIR="$HOME/Library/Application Support/$LABEL"
CONFIG="$CONFIG_DIR/panel-config.json"
HEALTH="$HOME/Library/Caches/$LABEL/panel-health.json"
DOMAIN="gui/$(/usr/bin/id -u)"
PI_AGENT_DIR="${PI_CODING_AGENT_DIR:-$HOME/.pi/agent}"
if [[ "$PI_AGENT_DIR" == '~/'* ]]; then
    PI_AGENT_DIR="$HOME/${PI_AGENT_DIR#\~/}"
fi
PI_EXTENSION="$PI_AGENT_DIR/extensions/$LABEL.ts"
PI_STATE="$CONFIG_DIR/pi-sessions"
BACKUP="$RUN_DIR/backup"
ROLLBACK_DIR="$HOME/Library/Application Support/CodexStatusPanelBackups/package-skill"
ROLLBACK_ZIP="$ROLLBACK_DIR/previous.zip"
PENDING=''
LOCK="$(/usr/bin/getconf DARWIN_USER_TEMP_DIR)$LABEL.install.lock"
INSTALL_OPTIONS=()
PI_STATE_EXISTED=false
STARTED_INSTALL=false

sha256() {
    /usr/bin/shasum -a 256 < "$1" | /usr/bin/awk '{print $1}'
}

restore_installation() {
    /bin/launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null || true
    if [[ -e "$APP" ]]; then
        /bin/mv "$APP" "$RUN_DIR/failed-install.app" || return 1
    fi
    if [[ -d "$BACKUP/$APP_NAME" ]]; then
        /usr/bin/ditto "$BACKUP/$APP_NAME" "$APP" || return 1
    fi
    /bin/rm -f "$AGENT_DIR/$LABEL.plist" || return 1
    for saved_plist in "$BACKUP/LaunchAgents"/*.plist(N); do
        /bin/cp -p "$saved_plist" "$AGENT_DIR/" || return 1
    done
    if [[ -f "$BACKUP/panel-config.json" ]]; then
        if ! /usr/bin/cmp -s "$BACKUP/panel-config.json" "$CONFIG"; then
            if [[ -f "$CONFIG" ]]; then
                /bin/mv "$CONFIG" "$RUN_DIR/panel-config-after-failure.json" || return 1
            fi
            /bin/cp -p "$BACKUP/panel-config.json" "$CONFIG" || return 1
        fi
    elif [[ -f "$CONFIG" ]]; then
        /bin/mv "$CONFIG" "$RUN_DIR/panel-config-after-failure.json" || return 1
    fi
    if [[ -f "$BACKUP/panel-health.json" ]]; then
        /bin/cp -p "$BACKUP/panel-health.json" "$HEALTH" || return 1
    else
        /bin/rm -f "$HEALTH" || return 1
    fi
    if (( ${#INSTALL_OPTIONS} == 0 )); then
        if [[ -f "$BACKUP/pi-extension.ts" ]]; then
            /bin/cp -p "$BACKUP/pi-extension.ts" "$PI_EXTENSION" || return 1
        else
            /bin/rm -f "$PI_EXTENSION" || return 1
        fi
        if [[ "$PI_STATE_EXISTED" == false && -d "$PI_STATE" ]]; then
            /bin/rmdir "$PI_STATE" 2>/dev/null || true
        fi
    fi
    while IFS= read -r saved_plist; do
        /bin/launchctl bootstrap "$DOMAIN" "$AGENT_DIR/$saved_plist" || return 1
    done < "$BACKUP/loaded-agents.txt"
}

finish() {
    local result=$1
    trap '' INT TERM HUP
    if (( result != 0 )) && [[ "$STARTED_INSTALL" == true ]]; then
        if restore_installation; then
            print -u2 '安装失败，已恢复安装前的文件和启动项。'
        else
            print -u2 -r -- "自动恢复未完成，备份位于 $BACKUP"
            /bin/rmdir "$LOCK"
            return "$result"
        fi
    fi
    /bin/rm -rf "$PACKAGE" "$BACKUP" "$RUN_DIR/failed-install.app" "$RUN_DIR/verify-backup"
    if [[ -n "$PENDING" ]]; then /bin/rm -rf "$PENDING"; fi
    /bin/rmdir "$LOCK"
    return "$result"
}

mkdir "$LOCK" || {
    print -u2 -r -- "已有安装操作占用 $LOCK"
    exit 1
}
trap 'finish "$?"' EXIT
if [[ -d "$APP" ]]; then
    OLD_REQUIREMENT=$(
        /usr/bin/codesign -d -r- "$APP" 2>&1 | /usr/bin/sed -n 's/^[# ]*designated => //p'
    ) || OLD_REQUIREMENT=''
    if [[ -n "$OLD_REQUIREMENT" ]] && /usr/bin/codesign --verify --strict -R "=$OLD_REQUIREMENT" "$PACKAGE_APP" 2>/dev/null; then
        print -r -- '新版满足现装版的签名身份要求。'
    elif [[ "$MODE" == --migrate-signing ]]; then
        print -u2 '正在迁移签名身份。安装后请在系统设置中重新授予面板辅助功能权限。'
    else
        print -u2 '新版无法匹配现装版的签名身份，已停止安装。请检查签名配置。首次迁移固定签名时使用 --migrate-signing。'
        exit 1
    fi
fi
mkdir -p "$BACKUP/LaunchAgents"
: > "$BACKUP/loaded-agents.txt"
if [[ -d "$APP" ]]; then
    /usr/bin/ditto "$APP" "$BACKUP/$APP_NAME"
    /usr/bin/cmp "$APP/$BINARY" "$BACKUP/$APP_NAME/$BINARY"
fi
for PLIST in "$AGENT_DIR"/*.plist(N); do
    OLD_LABEL=$(/usr/bin/plutil -extract Label raw "$PLIST" 2>/dev/null || true)
    OLD_BIN=$(/usr/bin/plutil -extract ProgramArguments.0 raw "$PLIST" 2>/dev/null || true)
    if [[ "$OLD_LABEL" == "$LABEL" || "$OLD_BIN" == *"$APP_NAME/$BINARY" ]]; then
        /bin/cp -p "$PLIST" "$BACKUP/LaunchAgents/"
        if [[ -n "$OLD_LABEL" ]] && /bin/launchctl print "$DOMAIN/$OLD_LABEL" >/dev/null 2>&1; then
            print -r -- "${PLIST:t}" >> "$BACKUP/loaded-agents.txt"
        fi
    fi
done
if [[ -f "$HEALTH" ]]; then /bin/cp -p "$HEALTH" "$BACKUP/panel-health.json"; fi
CONFIG_BEFORE=absent
EXPECTED_CONFIG=$(sha256 "$DEFAULT_CONFIG")
if [[ -f "$CONFIG" ]]; then
    CONFIG_BEFORE=$(sha256 "$CONFIG")
    EXPECTED_CONFIG=$CONFIG_BEFORE
    /bin/cp -p "$CONFIG" "$BACKUP/panel-config.json"
    [[ "$(sha256 "$BACKUP/panel-config.json")" == "$CONFIG_BEFORE" ]]
fi
if [[ -d "$PI_STATE" ]]; then PI_STATE_EXISTED=true; fi
if [[ -f "$PI_EXTENSION" ]]; then
    /bin/cp -p "$PI_EXTENSION" "$BACKUP/pi-extension.ts"
    if [[ "$PI_STATE_EXISTED" == true ]] && /usr/bin/grep -Fq 'pi.on("agent_settled"' "$PI_EXTENSION"; then
        INSTALL_OPTIONS=(--preserve-pi)
    fi
fi
PACKAGE_SHA=$(sha256 "$PACKAGE_APP/$BINARY")
printf '%s\n' "config_before=$CONFIG_BEFORE" "package_binary=$PACKAGE_SHA" > "$RUN_DIR/checksums.txt"
if [[ -d "$BACKUP/$APP_NAME" ]]; then
    # Check the archive before uninstalling. Publish it only after acceptance.
    /bin/mkdir -p "$ROLLBACK_DIR"
    [[ ! -L "$ROLLBACK_DIR" && ! -L "$ROLLBACK_ZIP" && ! -d "$ROLLBACK_ZIP" ]]
    PENDING=$(mktemp -d "$ROLLBACK_DIR/.pending.XXXXXXXX")
    /usr/bin/ditto -c -k --sequesterRsrc --keepParent "$BACKUP" "$PENDING/previous.zip"
    /usr/bin/ditto -x -k "$PENDING/previous.zip" "$RUN_DIR/verify-backup"
    /usr/bin/diff -rq "$BACKUP" "$RUN_DIR/verify-backup/backup"
    /bin/rm -rf "$RUN_DIR/verify-backup"
fi
require_release_workspace "${0:A:h:h:h:h:h}"
require_release_commit "$PACKAGE/SOURCE-COMMIT.txt"
STARTED_INSTALL=true
"$UNINSTALLER" --preserve-pi </dev/null > "$RUN_DIR/uninstall.log" 2>&1
[[ ! -e "$APP" && ! -e "$AGENT_DIR/$LABEL.plist" ]]
if [[ "$CONFIG_BEFORE" != absent ]]; then [[ "$(sha256 "$CONFIG")" == "$CONFIG_BEFORE" ]]; fi
"$INSTALLER" "${INSTALL_OPTIONS[@]}" </dev/null > "$RUN_DIR/install.log" 2>&1
CONFIG_AFTER=$(sha256 "$CONFIG")
INSTALLED_SHA=$(sha256 "$APP/$BINARY")
printf '%s\n' "config_after=$CONFIG_AFTER" "installed_binary=$INSTALLED_SHA" >> "$RUN_DIR/checksums.txt"
[[ "$CONFIG_AFTER" == "$EXPECTED_CONFIG" && "$INSTALLED_SHA" == "$PACKAGE_SHA" ]]
if [[ -d "$PACKAGE_APP/Contents/Resources/orca-exact-navigation" ]]; then
    /usr/bin/diff -rq "$PACKAGE_APP/Contents/Resources/orca-exact-navigation" "$APP/Contents/Resources/orca-exact-navigation"
fi
if (( ${#INSTALL_OPTIONS} != 0 )); then /usr/bin/cmp "$PI_EXTENSION" "$BACKUP/pi-extension.ts"; fi

if ! /bin/zsh "$RUN_DIR/check-offline.zsh" </dev/null > "$RUN_DIR/install-check.log" 2>&1; then
    /usr/bin/grep -E '^[✓✗]' "$RUN_DIR/install-check.log" >&2 || true
    exit 1
fi
for PREVIEW in multiple completed; do
    "$APP/$BINARY" --render-preview "$RUN_DIR/installed-$PREVIEW.png" --preview-task "$PREVIEW" --fixture-panel-config "$DEFAULT_CONFIG" >/dev/null
    /usr/bin/cmp "$RUN_DIR/package-$PREVIEW.png" "$RUN_DIR/installed-$PREVIEW.png"
done
if [[ -n "$PENDING" ]]; then
    /bin/mv -f "$PENDING/previous.zip" "$ROLLBACK_ZIP"
    print -r -- "安装前备份 $ROLLBACK_ZIP"
fi
STARTED_INSTALL=false
print -r -- '安装检查、配置和二进制 SHA-256、预览对比均已通过。'
