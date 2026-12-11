#!/bin/zsh
emulate -L zsh
setopt ERR_EXIT PIPE_FAIL NO_UNSET

PRESERVE_PI=false
if (( $# > 0 )); then
  if (( $# != 1 )) || [[ "$1" != --preserve-pi ]]; then
    print -u2 '用法：安装Codex状态面板.command [--preserve-pi]'
    exit 2
  fi
  PRESERVE_PI=true
fi

ROOT="${0:A:h}"
APP_SOURCE="$ROOT/panel/Codex 状态面板.app"
APP_INFO_PLIST="$APP_SOURCE/Contents/Info.plist"
APP_SOURCE_BINARY="$APP_SOURCE/Contents/MacOS/CodexStatusPanel"
APP_DEST="$HOME/Applications/Codex 状态面板.app"
APP_BINARY="$APP_DEST/Contents/MacOS/CodexStatusPanel"
LABEL="io.github.mayday-materials.codex-status-panel"
PLIST_SOURCE="$ROOT/panel/$LABEL.plist.in"
PLIST_DEST="$HOME/Library/LaunchAgents/$LABEL.plist"
CONFIG_SOURCE="$ROOT/panel/default-panel-config.json"
CONFIG_DIR="$HOME/Library/Application Support/io.github.mayday-materials.codex-status-panel"
CONFIG_PATH="$CONFIG_DIR/panel-config.json"
PI_EXTENSION_SOURCE="$ROOT/panel/pi-status-bridge.ts"
PI_AGENT_DIR="${PI_CODING_AGENT_DIR:-$HOME/.pi/agent}"
if [[ "$PI_AGENT_DIR" == '~/'* ]]; then
  PI_AGENT_DIR="$HOME/${PI_AGENT_DIR#\~/}"
fi
PI_EXTENSION_DIR="$PI_AGENT_DIR/extensions"
PI_EXTENSION_DEST="$PI_EXTENSION_DIR/io.github.mayday-materials.codex-status-panel.ts"
PI_STATE_DIR="$CONFIG_DIR/pi-sessions"
LOG_PATH="$HOME/Library/Logs/Codex 状态面板.log"
HEALTH_DIR="$HOME/Library/Caches/io.github.mayday-materials.codex-status-panel"
HEALTH_PATH="$HEALTH_DIR/panel-health.json"
USER_ID="$(/usr/bin/id -u)"
DOMAIN="gui/$USER_ID"

pause_before_exit() {
  if [[ -t 0 ]]; then
    echo ""
    read -k 1 "?按任意键关闭…"
    echo ""
  fi
}

fail() {
  echo ""
  echo "安装失败：$1"
  if [[ -s "$LOG_PATH" ]]; then
    echo ""
    echo "面板日志最后 12 行："
    /usr/bin/tail -n 12 "$LOG_PATH" 2>/dev/null || true
  fi
  pause_before_exit
  exit 1
}

panel_service_has_pid() {
  /bin/launchctl print "$DOMAIN/$LABEL" 2>/dev/null \
    | /usr/bin/grep -Eq '^[[:space:]]*pid = [0-9]+'
}

panel_health_is_current() {
  [[ -s "$HEALTH_PATH" ]] \
    && /usr/bin/grep -q '"version":"'"$PANEL_VERSION"'"' "$HEALTH_PATH" 2>/dev/null \
    && /usr/bin/grep -Eq '"marketPricesEnabled":(true|false)' "$HEALTH_PATH" 2>/dev/null \
    && /usr/bin/grep -Eq '"stockPricesEnabled":(true|false)' "$HEALTH_PATH" 2>/dev/null
}

wait_for_panel_health() {
  local attempt
  for attempt in {1..80}; do
    if panel_service_has_pid && panel_health_is_current; then
      return 0
    fi
    /bin/sleep 0.1
  done
  return 1
}

PANEL_PROCESS_PIDS=""

load_panel_process_pids() {
  local pgrep_status
  if PANEL_PROCESS_PIDS="$(
    /usr/bin/pgrep -U "$USER_ID" -f '/Contents/MacOS/CodexStatusPanel([[:space:]]|$)' 2>/dev/null
  )"; then
    return 0
  else
    pgrep_status="$?"
  fi

  if [[ "$pgrep_status" -eq 1 ]]; then
    PANEL_PROCESS_PIDS=""
    return 0
  fi
  fail "无法枚举旧版面板进程（pgrep 状态码 $pgrep_status），已停止覆盖安装。"
}

wait_for_panel_process_exit() {
  local attempt
  for attempt in {1..30}; do
    load_panel_process_pids
    [[ -z "$PANEL_PROCESS_PIDS" ]] && return 0
    /bin/sleep 0.1
  done
  return 1
}

terminate_existing_panel_processes() {
  local pid
  local pid_output

  load_panel_process_pids
  pid_output="$PANEL_PROCESS_PIDS"
  [[ -z "$pid_output" ]] && return 0

  echo "正在终止旧版面板实例…"
  while IFS= read -r pid; do
    [[ "$pid" == <-> ]] || continue
    /bin/kill -TERM "$pid" 2>/dev/null || true
  done <<< "$pid_output"

  wait_for_panel_process_exit && return 0

  load_panel_process_pids
  pid_output="$PANEL_PROCESS_PIDS"
  while IFS= read -r pid; do
    [[ "$pid" == <-> ]] || continue
    /bin/kill -KILL "$pid" 2>/dev/null || true
  done <<< "$pid_output"

  wait_for_panel_process_exit \
    || fail "旧版面板进程无法终止，已停止覆盖安装以避免产生重复实例。"
}

MACOS_VERSION="$(/usr/bin/sw_vers -productVersion)"
MACOS_MAJOR="${MACOS_VERSION%%.*}"
MACOS_REMAINDER="${MACOS_VERSION#*.}"
MACOS_MINOR="${MACOS_REMAINDER%%.*}"
if (( MACOS_MAJOR < 12 || (MACOS_MAJOR == 12 && MACOS_MINOR < 3) )); then
  fail "需要 macOS 12.3 或更高版本，当前版本为 $MACOS_VERSION。"
fi

[[ -d "$APP_SOURCE" && -x "$APP_SOURCE_BINARY" \
      && -f "$APP_INFO_PLIST" ]] \
  || fail "面板 App 文件不完整，请重新解压整个分享包。"
[[ -f "$PLIST_SOURCE" && -f "$CONFIG_SOURCE" && -f "$PI_EXTENSION_SOURCE" ]] \
  || fail "启动项模板、默认配置或 Pi 桥接扩展缺失，请重新解压整个分享包。"
PANEL_VERSION="$(
  /usr/bin/plutil -extract CFBundleShortVersionString raw \
    "$APP_INFO_PLIST" 2>/dev/null
)" || fail "无法读取面板 App 的版本信息，请重新下载分享包。"
[[ -n "$PANEL_VERSION" ]] \
  || fail "面板 App 的版本信息为空，请重新下载分享包。"

echo "正在安装 Codex 状态面板（macOS Universal 开源版 $PANEL_VERSION）…"

ARCH="$(/usr/bin/uname -m)"
[[ "$ARCH" == "arm64" || "$ARCH" == "x86_64" ]] \
  || fail "不支持当前 Mac 架构：$ARCH。"
/usr/bin/lipo "$APP_SOURCE_BINARY" -verify_arch "$ARCH" \
  || fail "面板不包含 $ARCH 架构。"
/usr/bin/plutil -lint "$PLIST_SOURCE" >/dev/null \
  || fail "启动项模板格式异常，请重新下载分享包。"
/usr/bin/codesign --verify --deep --strict "$APP_SOURCE" \
  || fail "面板签名校验失败，请重新下载分享包。"

mkdir -p "$HOME/Applications" \
  "$HOME/Library/LaunchAgents" \
  "$HOME/Library/Logs" \
  "$HEALTH_DIR" \
  "$CONFIG_DIR"

for EXISTING_PLIST in "$HOME/Library/LaunchAgents"/*.plist(N); do
  EXISTING_LABEL="$(/usr/bin/plutil -extract Label raw "$EXISTING_PLIST" 2>/dev/null || true)"
  EXISTING_EXECUTABLE="$(/usr/bin/plutil -extract ProgramArguments.0 raw "$EXISTING_PLIST" 2>/dev/null || true)"
  if [[ "$EXISTING_LABEL" == "$LABEL" \
        || "$EXISTING_EXECUTABLE" == *"Codex 状态面板.app/Contents/MacOS/CodexStatusPanel"* ]]; then
    /bin/launchctl bootout "$DOMAIN" "$EXISTING_PLIST" 2>/dev/null || true
    /bin/rm -f "$EXISTING_PLIST"
  fi
done
/bin/launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null || true
for _ in {1..20}; do
  /bin/launchctl print "$DOMAIN/$LABEL" >/dev/null 2>&1 || break
  /bin/sleep 0.1
done
terminate_existing_panel_processes

/bin/rm -rf "$APP_DEST"
/usr/bin/ditto "$APP_SOURCE" "$APP_DEST"
/usr/bin/xattr -dr com.apple.quarantine "$APP_DEST" 2>/dev/null || true
# 保留构建产物的代码签名，使 macOS 能按同一签名身份识别更新。
/usr/bin/codesign --verify --deep --strict "$APP_DEST" \
  || fail "已复制的面板签名校验失败，请重新解压整个分享包。"
/usr/bin/cmp -s "$APP_SOURCE_BINARY" "$APP_BINARY" \
  || fail "已复制的面板二进制与安装包不一致。"
/bin/rm -f "$HEALTH_PATH"

if [[ ! -f "$CONFIG_PATH" ]]; then
  /bin/cp "$CONFIG_SOURCE" "$CONFIG_PATH"
  echo "已创建默认配置：$CONFIG_PATH"
else
  echo "保留已有配置：$CONFIG_PATH"
fi

if [[ "$PRESERVE_PI" == true ]]; then
  echo "保留 Pi CLI 状态桥接和运行状态。"
else
  mkdir -p "$PI_EXTENSION_DIR" "$PI_STATE_DIR"
  /bin/cp "$PI_EXTENSION_SOURCE" "$PI_EXTENSION_DEST"
  /bin/chmod 600 "$PI_EXTENSION_DEST"
  /bin/chmod 700 "$PI_STATE_DIR"
  echo "已安装 Pi CLI 状态桥接：$PI_EXTENSION_DEST"
fi

/bin/cp "$PLIST_SOURCE" "$PLIST_DEST"
/usr/bin/plutil -replace ProgramArguments.0 -string "$APP_BINARY" "$PLIST_DEST"
/usr/bin/plutil -replace EnvironmentVariables.CODEX_STATUS_PANEL_CONFIG -string "$CONFIG_PATH" "$PLIST_DEST"
/usr/bin/plutil -replace EnvironmentVariables.CODEX_STATUS_PANEL_HEALTH_FILE -string "$HEALTH_PATH" "$PLIST_DEST"
/usr/bin/plutil -replace EnvironmentVariables.CODEX_STATUS_PANEL_SHOW_MARKET_PRICES -string false "$PLIST_DEST"
/usr/bin/plutil -replace EnvironmentVariables.CODEX_STATUS_PANEL_SHOW_STOCK_PRICES -string false "$PLIST_DEST"
/usr/bin/plutil -replace KeepAlive.SuccessfulExit -bool false "$PLIST_DEST"
/usr/bin/plutil -replace StandardErrorPath -string "$LOG_PATH" "$PLIST_DEST"
/usr/bin/plutil -replace StandardOutPath -string "$LOG_PATH" "$PLIST_DEST"
/usr/bin/plutil -lint "$PLIST_DEST" >/dev/null

if ! /bin/launchctl bootstrap "$DOMAIN" "$PLIST_DEST"; then
  /bin/sleep 1
  /bin/launchctl bootstrap "$DOMAIN" "$PLIST_DEST" \
    || fail "无法注册面板登录启动项。"
fi
/bin/launchctl kickstart -k "$DOMAIN/$LABEL" \
  || fail "面板启动请求失败。"

if ! wait_for_panel_health; then
  echo "首次启动未通过自检，正在自动重试…"
  /bin/launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null || true
  /bin/sleep 0.5
  /bin/launchctl bootstrap "$DOMAIN" "$PLIST_DEST" \
    || fail "面板重试注册失败。"
  /bin/launchctl kickstart -k "$DOMAIN/$LABEL" \
    || fail "面板重试启动失败。"
  wait_for_panel_health \
    || fail "面板进程没有保持运行。请把上面的日志发给维护者。"
fi

echo ""
echo "安装完成："
echo "  ✓ Codex 状态面板"
echo "  ✓ 可编辑配置文件"
echo "  ✓ 随登录自动启动"
echo "  ✓ Pi CLI 会话状态桥接"
echo ""
echo "配置文件：$CONFIG_PATH"
echo "日志文件：$LOG_PATH"
echo "额度读取使用本机 Codex 登录状态，不需要 API Key。"
echo "已打开的 Pi CLI 请执行 /reload 或重新启动，以加载状态桥接。"
pause_before_exit
