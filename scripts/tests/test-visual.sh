#!/bin/zsh
set -euo pipefail

ROOT="${0:A:h:h:h}"
BIN="${1:-$ROOT/build/Codex 状态面板.app/Contents/MacOS/CodexStatusPanel}"
ASSET="$ROOT/Resources/05-green.png"
VERIFIER="$ROOT/scripts/tests/verify-visual.swift"

if [[ ! -x "$BIN" ]]; then
  echo "没有找到可执行面板，请先在主工作区 release 运行 ./scripts/build.sh：$BIN" >&2
  exit 1
fi

/bin/mkdir -p "$ROOT/build"
TMP_DIR="$(mktemp -d "$ROOT/build/task-animation-visual.XXXXXX")"
trap '/bin/rm -rf "$TMP_DIR"' EXIT
PREVIEW="$TMP_DIR/completed.png"
mkdir -p "$TMP_DIR/home" "$TMP_DIR/tmp" "$TMP_DIR/codex" "$TMP_DIR/pi"
export HOME="$TMP_DIR/home" ZDOTDIR="$TMP_DIR/home" TMPDIR="$TMP_DIR/tmp/"
export CODEX_HOME="$TMP_DIR/codex" CODEX_STATUS_PANEL_PI_STATE_DIR="$TMP_DIR/pi"
export CODEX_STATUS_PANEL_STATE_FILE="$TMP_DIR/state.json" CODEX_PANEL_STATE_FILE="$TMP_DIR/state.json"
export CODEX_STATUS_PANEL_HEALTH_FILE="$TMP_DIR/health.json" CODEX_PANEL_HEALTH_FILE="$TMP_DIR/health.json"
export CODEX_STATUS_PANEL_TASK_ROLLOUT_FILE="$TMP_DIR/none.jsonl"
unset CODEX_PANEL_CONFIG CODEX_STATUS_PANEL_SHOW_MARKET_PRICES CODEX_STATUS_PANEL_SHOW_STOCK_PRICES CODEX_BIN
/bin/cp "$ROOT/Resources/default-panel-config.json" "$TMP_DIR/panel-config.json"
export CODEX_STATUS_PANEL_CONFIG="$TMP_DIR/panel-config.json"
"$BIN" --render-preview "$PREVIEW" --preview-task completed >/dev/null

/usr/bin/xcrun swift "$VERIFIER" \
  --asset "$ASSET" \
  --preview "$PREVIEW" \
  --logical-panel-width 232 \
  --max-center-error-pt 0.5 \
  --max-circle-delta-pt 0.5

REFERENCE_PREVIEW="$TMP_DIR/idle.png"
"$BIN" --render-preview "$REFERENCE_PREVIEW" --preview-task idle >/dev/null
for KIND in reading running waiting failed completed; do
  ENERGY_PREVIEW="$TMP_DIR/energy-$KIND.png"
  "$BIN" --render-preview "$ENERGY_PREVIEW" --preview-task "$KIND" >/dev/null
  /usr/bin/xcrun swift "$VERIFIER" \
    --asset "$ASSET" \
    --preview "$ENERGY_PREVIEW" \
    --energy-kind "$KIND" \
    --reference-preview "$REFERENCE_PREVIEW" \
    --logical-panel-width 232 \
    --max-center-error-pt 0.5
done

for MOTION in normal reduced; do
  EXTRA_ARGS=()
  [[ "$MOTION" == reduced ]] && EXTRA_ARGS+=(--preview-reduce-motion)
  for KIND in reading running waitingForInput failed completed; do
    CLICK_PREVIEW="$TMP_DIR/click-$MOTION-$KIND.png"
    "$BIN" --render-preview "$CLICK_PREVIEW" --preview-task idle \
      --preview-ball-click "$KIND" "${EXTRA_ARGS[@]}" >/dev/null
    /usr/bin/xcrun swift "$VERIFIER" --asset "$ASSET" --preview "$CLICK_PREVIEW" \
      --reference-preview "$REFERENCE_PREVIEW" --click-kind "${KIND/waitingForInput/waiting}"
  done
done

for TIME in 0 1.1; do
  "$BIN" --render-preview "$TMP_DIR/click-endpoint-$TIME.png" --preview-task idle \
    --preview-ball-click running --preview-ball-click-time "$TIME" >/dev/null
  /usr/bin/cmp "$REFERENCE_PREVIEW" "$TMP_DIR/click-endpoint-$TIME.png"
done
for TIME in NaN -0.1 1.2; do
  if "$BIN" --render-preview "$TMP_DIR/invalid-time.png" --preview-task idle \
    --preview-ball-click running --preview-ball-click-time "$TIME" >/dev/null 2>&1; then
    echo "点击预览接受了无效时间：$TIME" >&2
    exit 1
  fi
done
echo "click_phase_checks: passed; endpoints=transparent; invalid-times=rejected"

if /usr/bin/xcrun swift "$VERIFIER" --asset "$ASSET" --preview "$REFERENCE_PREVIEW" \
  --reference-preview "$REFERENCE_PREVIEW" --click-kind running >/dev/null 2>&1; then
  echo "点击检查错误接受了没有反馈的图片" >&2
  exit 1
fi
if /usr/bin/xcrun swift "$VERIFIER" --asset "$ASSET" --preview "$TMP_DIR/click-normal-running.png" \
  --reference-preview "$REFERENCE_PREVIEW" --click-kind failed >/dev/null 2>&1; then
  echo "点击检查错误接受了不对应的状态球" >&2
  exit 1
fi
echo "click_visual_negative_checks: passed; missing-feedback=rejected; wrong-ball=rejected"

/bin/cp "$ROOT/Resources/default-panel-config.json" "$TMP_DIR/custom-theme.json"
/usr/bin/plutil -replace theme.backgroundImage -string custom-theme.png "$TMP_DIR/custom-theme.json"
for MODE in custom collapsed; do
  EXTRA_ARGS=(--fixture-panel-config "$TMP_DIR/custom-theme.json")
  [[ "$MODE" == collapsed ]] && EXTRA_ARGS=(--collapsed)
  "$BIN" --render-preview "$TMP_DIR/$MODE-idle.png" --preview-task idle "${EXTRA_ARGS[@]}" >/dev/null
  "$BIN" --render-preview "$TMP_DIR/$MODE-click.png" --preview-task idle --preview-ball-click running "${EXTRA_ARGS[@]}" >/dev/null
  /usr/bin/cmp "$TMP_DIR/$MODE-idle.png" "$TMP_DIR/$MODE-click.png"
done
echo "click_visual_disabled_checks: passed; custom-theme=clean; collapsed=clean"

for MOTION in normal reduced; do
  EXTRA_ARGS=()
  [[ "$MOTION" == reduced ]] && EXTRA_ARGS+=(--preview-reduce-motion)
  BASE="$TMP_DIR/interaction-$MOTION.png"
  HOVER="$TMP_DIR/interaction-$MOTION-hover.png"
  "$BIN" --render-preview "$BASE" --preview-task showcase "${EXTRA_ARGS[@]}" >/dev/null
  "$BIN" --render-preview "$HOVER" --preview-task showcase --preview-hover "${EXTRA_ARGS[@]}" >/dev/null
  if /usr/bin/cmp -s "$BASE" "$HOVER"; then
    echo "悬停反馈未出现在 $MOTION 预览中" >&2
    exit 1
  fi
done
"$BIN" --render-preview "$TMP_DIR/tasks-top.png" --preview-task multiple >/dev/null
"$BIN" --render-preview "$TMP_DIR/tasks-scrolled.png" --preview-task multiple-scrolled >/dev/null
if /usr/bin/cmp -s "$TMP_DIR/tasks-top.png" "$TMP_DIR/tasks-scrolled.png"; then
  echo "滚动后任务列表没有变化" >&2
  exit 1
fi
echo "task_scroll_visual_check: passed; rows=5; overflow=scrollable"
"$BIN" --render-preview "$TMP_DIR/collapsed.png" --collapsed >/dev/null
"$BIN" --render-preview "$TMP_DIR/collapsed-hover.png" --collapsed --preview-hover >/dev/null
/usr/bin/cmp "$TMP_DIR/collapsed.png" "$TMP_DIR/collapsed-hover.png"
echo "interaction_visual_check: passed; hover=visible; reduced-motion=static; collapsed=clean"

# Validate fractional offsets and retain scroll previews for inspection.
OUTPUT="$ROOT/build/task-scroll-previews"
/bin/mkdir -p "$OUTPUT"
"$BIN" --self-test-task-scroll
for OFFSET in 0 5.75 11.5 17.25 23 34.5 40.25 46; do
  "$BIN" --render-preview "$OUTPUT/scroll-$OFFSET.png" \
    --preview-task multiple --preview-scroll-offset "$OFFSET" >/dev/null
done
"$BIN" --render-preview "$OUTPUT/scroll-hover.png" --preview-task multiple \
  --preview-scroll-offset 17.25 --preview-hover >/dev/null
"$BIN" --render-preview "$OUTPUT/scroll-reduced.png" --preview-task multiple \
  --preview-scroll-offset 17.25 --preview-reduce-motion >/dev/null

/usr/bin/xcrun swift -e '
import AppKit
import Foundation
let root = URL(fileURLWithPath: CommandLine.arguments[1])
func image(_ name: String) -> NSBitmapImageRep {
    guard let rep = NSBitmapImageRep(data: try! Data(contentsOf: root.appendingPathComponent(name))) else {
        fatalError("Missing preview: \(name)")
    }
    return rep
}
let baseline = image("scroll-0.png")
func require(_ passed: Bool, _ message: String) {
    if !passed { fputs("task-scroll-visual: \(message)\n", stderr); exit(1) }
}
for offset in ["5.75", "11.5", "17.25", "23", "34.5", "40.25", "46"] {
    let candidate = image("scroll-\(offset).png")
    require(candidate.pixelsWide == baseline.pixelsWide
            && candidate.pixelsHigh == baseline.pixelsHigh, "Panel resized")
    var changed = 0
    for y in 0..<baseline.pixelsHigh {
        for x in 0..<baseline.pixelsWide {
            if baseline.colorAt(x: x, y: y) != candidate.colorAt(x: x, y: y) {
                // AppKit antialiases the 2x clipping edge over one pixel.
                require(y >= 193 && y < 425 && x >= 33 && x < 431,
                        "Scroll escaped task viewport: \(x),\(y)")
                changed += 1
            }
        }
    }
    require(changed > 0, "No fractional scroll rendering at \(offset)")
}
print("task-scroll-visual: passed; positions=8; clipping=pass; market-layout=unchanged")
' "$OUTPUT"
echo "Offline previews retained at: $OUTPUT"
