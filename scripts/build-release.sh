#!/bin/zsh
set -euo pipefail

ROOT="${0:A:h:h}"
exec "$ROOT/.agents/skills/codex-status-panel-macos-package/scripts/assemble-package.zsh" "$ROOT"
