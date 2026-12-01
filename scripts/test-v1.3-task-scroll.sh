#!/bin/zsh
set -euo pipefail

ROOT="${0:A:h:h}"
BIN="$ROOT/build/Codex 状态面板.app/Contents/MacOS/CodexStatusPanel"
OUTPUT="$ROOT/build/task-scroll-previews"
# Both CLI paths explicitly initialize display preferences, never UserDefaults.standard.
export CODEX_STATUS_PANEL_CONFIG="$ROOT/Resources/default-panel-config.json"

if [[ ! -x "$BIN" ]]; then
  echo "Build the worktree app before running this offline test: $BIN" >&2
  exit 1
fi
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
