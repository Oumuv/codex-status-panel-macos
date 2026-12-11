#!/bin/zsh
set -euo pipefail

ROOT="${0:A:h:h:h}"
RESEARCH="$ROOT/Research/orca-exact-tab-locator"
ARTIFACTS="$RESEARCH/.build/native-tests"
mkdir -p "$ARTIFACTS/tmp" "$ARTIFACTS/module-cache"
export TMPDIR="$ARTIFACTS/tmp"

for SOURCE in "$ROOT"/Resources/orca-exact-navigation/*.cjs; do
    env -u NODE_OPTIONS -u NODE_PATH node --check "$SOURCE"
done
env -u NODE_OPTIONS -u NODE_PATH node --test --test-reporter=dot "$RESEARCH"/InternalRuntime/*.test.cjs

# Compile only the new bridge, AppKit wrapper and synthetic fixture executable.
# This does not build/run/install the panel or call any Orca process or API.
/usr/bin/swiftc -swift-version 5 -module-cache-path "$ARTIFACTS/module-cache" \
    "$ROOT/Sources/CodexStatusPanel/BoundedNavigationCommandRunner.swift" \
    "$ROOT/Sources/CodexStatusPanel/OrcaExactNavigationClient.swift" \
    "$ROOT/Sources/CodexStatusPanel/OrcaExactTaskNavigation.swift" \
    "$ROOT/Sources/CodexStatusPanel/OrcaExactNavigationCommand.swift" \
    "$ROOT/Sources/CodexStatusPanel/OrcaExactFolderSidebar.swift" \
    "$ROOT/Sources/CodexStatusPanel/OrcaExactNavigationFeedback.swift" \
    "$RESEARCH/NativeTests/main.swift" -o "$ARTIFACTS/bridge-self-test"
"$ARTIFACTS/bridge-self-test"
