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
PLACEMENT_CONFIG="$ROOT/Resources/default-panel-config.json"
"$BIN" --print-panel-config --fixture-panel-config "$PLACEMENT_CONFIG" \
  --fixture-preferences '{"showsMarketPrices":true,"showsStockPrices":true}' \
  | /usr/bin/grep -q 'height=301 gap=14.0'
PLACEMENT_FAILURES=0
PLACEMENT_TOTAL=0
for GAP in -14 0 6 7 7.5 14 300; do
  PLACEMENT_CONFIG="$TMP_DIR/placement-gap-$GAP.json"
  /bin/cp "$ROOT/Resources/default-panel-config.json" "$PLACEMENT_CONFIG"
  /usr/bin/plutil -replace tracking.gapPoints -float "$GAP" "$PLACEMENT_CONFIG"
  /usr/bin/plutil -convert json -r "$PLACEMENT_CONFIG"
  PLACEMENT_CONFIG_SHA="$(/usr/bin/shasum -a 256 "$PLACEMENT_CONFIG" | /usr/bin/awk '{print $1}')"
  echo "placement-fixture: delta=tracking.gapPoints:14->$GAP; fixtureSHA256=$PLACEMENT_CONFIG_SHA"
  for MARKET in false true; do
    for STOCK in false true; do
      PREFERENCES="{\"showsMarketPrices\":$MARKET,\"showsStockPrices\":$STOCK}"
      PLACEMENT_ARGS=(--self-test-placement --fixture-panel-config "$PLACEMENT_CONFIG" \
        --fixture-preferences "$PREFERENCES")
      /usr/bin/printf 'placement-matrix: argv='
      printf ' %q' "$BIN" "${PLACEMENT_ARGS[@]}"
      echo "; fixtureSHA256=$PLACEMENT_CONFIG_SHA; preferences=$PREFERENCES"
      PLACEMENT_EXIT=0
      "$BIN" "${PLACEMENT_ARGS[@]}" || PLACEMENT_EXIT=$?
      echo "placement-matrix: gap=$GAP; market=$MARKET; stock=$STOCK; exit=$PLACEMENT_EXIT"
      PLACEMENT_TOTAL=$((PLACEMENT_TOTAL + 1))
      if (( PLACEMENT_EXIT != 0 )); then
        PLACEMENT_FAILURES=$((PLACEMENT_FAILURES + 1))
      fi
    done
  done
done
if (( PLACEMENT_FAILURES != 0 )); then
  echo "placement-matrix: failed=$PLACEMENT_FAILURES/$PLACEMENT_TOTAL" >&2
  exit 1
fi
echo "offline-fixtures-self-test: passed; sentinels=2/2; memory=3/3; priority=18/18; no-fallback=4/4; invalid-preferences=3/3; command-boundary=pass"
echo "placement-matrix: passed=$PLACEMENT_TOTAL/$PLACEMENT_TOTAL"
