#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
swift build -c release \
  --disable-sandbox \
  --cache-path .build/cache \
  --config-path .build/config \
  --security-path .build/security
BIN=".build/release/hodor"
codesign --force --sign - --options runtime "$BIN"
echo "Built and ad-hoc signed: $BIN"
echo "Next: sudo $BIN install"
