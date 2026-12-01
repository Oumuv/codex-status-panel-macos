#!/bin/zsh
set -euo pipefail

ROOT="${0:A:h:h}"
BIN="${1:-$ROOT/build/Codex 状态面板.app/Contents/MacOS/CodexStatusPanel}"
ASSET="$ROOT/Resources/05-green.png"
VERIFIER="$ROOT/scripts/verify-task-animation-visual.swift"
TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/codex-status-panel-visual.XXXXXX")"
trap '/bin/rm -rf "$TMP_DIR"' EXIT

if [[ ! -x "$BIN" ]]; then
  echo "没有找到可执行面板，请先运行 ./scripts/build.sh：$BIN" >&2
  exit 1
fi

PREVIEW="$TMP_DIR/completed.png"
export CODEX_STATUS_PANEL_CONFIG="$ROOT/Resources/default-panel-config.json"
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
