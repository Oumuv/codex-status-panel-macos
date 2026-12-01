#!/bin/zsh
set -euo pipefail

ROOT="${0:A:h:h}"
BIN="${1:-$ROOT/build/Codex 状态面板.app/Contents/MacOS/CodexStatusPanel}"
TMP_DIR="$(mktemp -d)"
trap '/bin/rm -rf "$TMP_DIR"' EXIT

if [[ ! -x "$BIN" ]]; then
  echo "请先构建 worktree App：$BIN" >&2
  exit 1
fi
for NAME in first second; do
  /bin/mkdir -p "$TMP_DIR/$NAME"
  /bin/cp "$ROOT/Resources/default-panel-config.json" "$TMP_DIR/$NAME/panel-config.json"
  /usr/bin/plutil -replace theme.id -string "fixture-$NAME" "$TMP_DIR/$NAME/panel-config.json"
done
FIRST="$TMP_DIR/first/panel-config.json"
SECOND="$TMP_DIR/second/panel-config.json"
/usr/bin/plutil -replace widgets.stockPrices -bool true "$FIRST"
/usr/bin/plutil -replace widgets.cryptoPrices -bool true "$SECOND"

# These deliberately disagree with the explicit fixture, and must never win.
export CODEX_STATUS_PANEL_CONFIG="$SECOND"
export CODEX_PANEL_CONFIG="$SECOND"
export CODEX_STATUS_PANEL_SHOW_MARKET_PRICES=true
export CODEX_STATUS_PANEL_SHOW_STOCK_PRICES=false

"$BIN" --self-test-panel-configuration --fixture-panel-config "$FIRST" \
  | /usr/bin/grep -q 'priority=18/18; preferences=memory'
"$BIN" --print-panel-config --fixture-panel-config "$FIRST" \
  | /usr/bin/grep -q 'theme=fixture-first marketPricesEnabled=false stockPricesEnabled=true'
"$BIN" --print-panel-config --fixture-panel-config "$SECOND" \
  | /usr/bin/grep -q 'theme=fixture-second marketPricesEnabled=true stockPricesEnabled=false'
"$BIN" --print-panel-config --fixture-panel-config "$FIRST" \
  --fixture-preferences '{"showsMarketPrices":true,"showsStockPrices":false}' \
  | /usr/bin/grep -q 'theme=fixture-first marketPricesEnabled=true stockPricesEnabled=false'
"$BIN" --print-panel-config --fixture-panel-config "$SECOND" \
  --fixture-preferences '{"showsMarketPrices":false,"showsStockPrices":true}' \
  | /usr/bin/grep -q 'theme=fixture-second marketPricesEnabled=false stockPricesEnabled=true'
"$BIN" --print-panel-config --fixture-panel-config "$FIRST" \
  --fixture-preferences '{"showsMarketPrices":true}' \
  | /usr/bin/grep -q 'marketPricesEnabled=true stockPricesEnabled=true'

/usr/bin/printf '{invalid' > "$TMP_DIR/invalid.json"
for CONFIG in "$TMP_DIR/missing.json" "$TMP_DIR/invalid.json"; do
  if "$BIN" --print-panel-config --fixture-panel-config "$CONFIG" \
    >"$TMP_DIR/output" 2>"$TMP_DIR/error"; then
    echo "坏 fixture 错误地回退到其他配置" >&2
    exit 1
  fi
  /usr/bin/grep -q 'panel-config-fixture:' "$TMP_DIR/error"
  [[ ! -s "$TMP_DIR/output" ]]
  if CODEX_STATUS_PANEL_CONFIG="$CONFIG" "$BIN" --self-test-panel-configuration \
    >"$TMP_DIR/output" 2>"$TMP_DIR/error"; then
    echo "坏环境配置 fixture 错误地回退到其他配置" >&2
    exit 1
  fi
  /usr/bin/grep -q 'panel-config-fixture:' "$TMP_DIR/error"
  [[ ! -s "$TMP_DIR/output" ]]
done
for PREFERENCES in invalid '{"showsMarketPrices":"true"}' '{"unknown":true}'; do
  if "$BIN" --print-panel-config --fixture-panel-config "$FIRST" \
    --fixture-preferences "$PREFERENCES" >"$TMP_DIR/output" 2>"$TMP_DIR/error"; then
    echo "坏内存偏好 fixture 未被拒绝" >&2
    exit 1
  fi
  /usr/bin/grep -q 'panel-config-fixture:' "$TMP_DIR/error"
done
if "$BIN" --print-panel-config --self-test-panel-configuration --fixture-panel-config "$FIRST" \
  >"$TMP_DIR/output" 2>"$TMP_DIR/error"; then
  echo "fixture 错误地允许了多个 CLI 命令" >&2
  exit 1
fi
/usr/bin/grep -q 'panel-config-fixture:' "$TMP_DIR/error"
echo "offline-fixtures-self-test: passed; sentinels=2/2; memory=3/3; priority=18/18; no-fallback=4/4; invalid-preferences=3/3; command-boundary=pass"
