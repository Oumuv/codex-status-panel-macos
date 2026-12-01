#!/bin/zsh
set -euo pipefail

ROOT="${0:A:h:h}"
node --test "$ROOT/scripts/test-pi-status-bridge.mjs"
