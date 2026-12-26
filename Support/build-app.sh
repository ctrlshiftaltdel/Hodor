#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."

swift build -c release \
  --disable-sandbox \
  --cache-path .build/cache \
  --config-path .build/config \
  --security-path .build/security

DAEMON_BIN=".build/release/hodor"
APP_BIN=".build/release/HodorApp"
APP_BUNDLE=".build/release/Hodor.app"

rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS"
mkdir -p "$APP_BUNDLE/Contents/Helpers"

cp "$APP_BIN" "$APP_BUNDLE/Contents/MacOS/Hodor"
cp "$DAEMON_BIN" "$APP_BUNDLE/Contents/Helpers/com.hodor.daemon"
cp "Support/Info.plist" "$APP_BUNDLE/Contents/Info.plist"

chmod 755 "$APP_BUNDLE/Contents/MacOS/Hodor"
chmod 755 "$APP_BUNDLE/Contents/Helpers/com.hodor.daemon"

codesign --force --sign - --options runtime "$DAEMON_BIN"
codesign --force --sign - --options runtime "$APP_BUNDLE/Contents/Helpers/com.hodor.daemon"
codesign --force --sign - --options runtime "$APP_BUNDLE/Contents/MacOS/Hodor"
codesign --force --sign - --options runtime "$APP_BUNDLE"

echo "Built and ad-hoc signed:"
echo "  CLI/Daemon: $DAEMON_BIN"
echo "  App Bundle: $APP_BUNDLE"
echo ""
echo "Install daemon: sudo $DAEMON_BIN install"
echo "Launch app:     open $APP_BUNDLE"
