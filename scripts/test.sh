#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

EXTRA_ARGS=(--disable-xctest --enable-swift-testing)

# Command Line Tools without full Xcode needs the TestingMacros plugin path explicitly.
CLT_TESTING_PLUGIN="/Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing"
if [[ -d "$CLT_TESTING_PLUGIN" ]]; then
  EXTRA_ARGS+=(-Xswiftc -plugin-path -Xswiftc "$CLT_TESTING_PLUGIN")
fi

exec swift test "${EXTRA_ARGS[@]}" "$@"
