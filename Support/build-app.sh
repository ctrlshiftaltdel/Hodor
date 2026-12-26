#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
ROOT_DIR="$(pwd)"

# Keep all subprocess temporary files strictly inside the project directory.
mkdir -p "$ROOT_DIR/.build/tmp"
export TMPDIR="$ROOT_DIR/.build/tmp"

ARCH="${ARCH:-arm64}"
HODOR_SIGN_IDENTITY="${HODOR_SIGN_IDENTITY:--}"

PLIST_PATH="Support/Info.plist"
ICON_PATH="Support/AppIcon.icns"
VERSION_SWIFT="Sources/HodorCore/Version.swift"

if [[ ! -f "$PLIST_PATH" ]]; then
  echo "Error: missing $PLIST_PATH" >&2
  exit 1
fi
if [[ ! -f "$ICON_PATH" ]]; then
  echo "Error: missing $ICON_PATH" >&2
  exit 1
fi
if [[ ! -f "$VERSION_SWIFT" ]]; then
  echo "Error: missing $VERSION_SWIFT" >&2
  exit 1
fi

PLIST_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$PLIST_PATH")"
PLIST_BUILD="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$PLIST_PATH")"

# Anchor version parsing strictly to active declarations (ignoring comments), requiring exactly one match.
VERSION_LINES="$(grep -E '^[[:space:]]*public[[:space:]]+static[[:space:]]+let[[:space:]]+marketingVersion[[:space:]]*=[[:space:]]*"[^"]+"[[:space:]]*$' "$VERSION_SWIFT" || true)"
BUILD_LINES="$(grep -E '^[[:space:]]*public[[:space:]]+static[[:space:]]+let[[:space:]]+buildNumber[[:space:]]*=[[:space:]]*"[^"]+"[[:space:]]*$' "$VERSION_SWIFT" || true)"

VERSION_COUNT="$(printf '%s\n' "$VERSION_LINES" | sed '/^$/d' | wc -l | tr -d ' ')"
BUILD_COUNT="$(printf '%s\n' "$BUILD_LINES" | sed '/^$/d' | wc -l | tr -d ' ')"

if [[ "$VERSION_COUNT" -ne 1 || "$BUILD_COUNT" -ne 1 ]]; then
  echo "Error: expected exactly one active marketingVersion and buildNumber declaration in $VERSION_SWIFT (found $VERSION_COUNT and $BUILD_COUNT)" >&2
  exit 1
fi

SWIFT_VERSION="$(printf '%s\n' "$VERSION_LINES" | sed -nE 's/^[[:space:]]*public[[:space:]]+static[[:space:]]+let[[:space:]]+marketingVersion[[:space:]]*=[[:space:]]*"([^"]+)"[[:space:]]*$/\1/p')"
SWIFT_BUILD="$(printf '%s\n' "$BUILD_LINES" | sed -nE 's/^[[:space:]]*public[[:space:]]+static[[:space:]]+let[[:space:]]+buildNumber[[:space:]]*=[[:space:]]*"([^"]+)"[[:space:]]*$/\1/p')"

if [[ -z "$PLIST_VERSION" || -z "$PLIST_BUILD" || -z "$SWIFT_VERSION" || -z "$SWIFT_BUILD" ]]; then
  echo "Error: failed to parse version/build from Info.plist or Version.swift" >&2
  exit 1
fi

if [[ "$PLIST_VERSION" != "$SWIFT_VERSION" ]]; then
  echo "Error: version mismatch — Info.plist ($PLIST_VERSION) != HodorVersion.marketingVersion ($SWIFT_VERSION)" >&2
  exit 1
fi

if [[ "$PLIST_BUILD" != "$SWIFT_BUILD" ]]; then
  echo "Error: build number mismatch — Info.plist ($PLIST_BUILD) != HodorVersion.buildNumber ($SWIFT_BUILD)" >&2
  exit 1
fi

BUILD_FLAGS=(
  -c release
  --arch "$ARCH"
  --disable-sandbox
  --cache-path .build/cache
  --config-path .build/config
  --security-path .build/security
)

swift build "${BUILD_FLAGS[@]}"

BIN_DIR="$(swift build "${BUILD_FLAGS[@]}" --show-bin-path)"
DAEMON_BIN="$BIN_DIR/hodor"
APP_BIN="$BIN_DIR/HodorApp"
APP_BUNDLE="$BIN_DIR/Hodor.app"

if [[ ! -x "$DAEMON_BIN" || ! -x "$APP_BIN" ]]; then
  echo "Error: expected release binaries not found in $BIN_DIR" >&2
  exit 1
fi

# Sign the standalone daemon/CLI binary ONCE with a stable explicit identifier (P1-05),
# then copy those exact signed bytes into Hodor.app so CLI and bundled helper share identical SHA-256.
xattr -cr "$DAEMON_BIN"
codesign --force --sign "$HODOR_SIGN_IDENTITY" --identifier "com.hodor.daemon" --options runtime "$DAEMON_BIN"
codesign --verify --strict "$DAEMON_BIN"

HELPER_SHA256="$(shasum -a 256 "$DAEMON_BIN" | awk '{print $1}')"

rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS"
mkdir -p "$APP_BUNDLE/Contents/Helpers"
mkdir -p "$APP_BUNDLE/Contents/Resources"

cp "$APP_BIN" "$APP_BUNDLE/Contents/MacOS/Hodor"
cp "$DAEMON_BIN" "$APP_BUNDLE/Contents/Helpers/com.hodor.daemon"
cp "$PLIST_PATH" "$APP_BUNDLE/Contents/Info.plist"
cp "$ICON_PATH" "$APP_BUNDLE/Contents/Resources/AppIcon.icns"

chmod 755 "$APP_BUNDLE/Contents/MacOS/Hodor"
chmod 755 "$APP_BUNDLE/Contents/Helpers/com.hodor.daemon"
chmod 644 "$APP_BUNDLE/Contents/Info.plist"
chmod 644 "$APP_BUNDLE/Contents/Resources/AppIcon.icns"

# Seal the exact helper SHA-256 into Info.plist BEFORE signing Hodor.app (P0-01).
/usr/libexec/PlistBuddy -c "Delete :HodorBundledHelperSHA256" "$APP_BUNDLE/Contents/Info.plist" >/dev/null 2>&1 || true
/usr/libexec/PlistBuddy -c "Add :HodorBundledHelperSHA256 string $HELPER_SHA256" "$APP_BUNDLE/Contents/Info.plist"

# Strip Finder metadata and extended attributes prior to signing.
find "$APP_BUNDLE" -name '.DS_Store' -delete
xattr -cr "$APP_BUNDLE"

# Sign strictly inside-out: helper is already signed -> main app executable -> outer .app bundle (no --deep so helper bytes stay identical).
codesign --force --sign "$HODOR_SIGN_IDENTITY" --identifier "com.hodor.app" --options runtime "$APP_BUNDLE/Contents/MacOS/Hodor"
codesign --force --sign "$HODOR_SIGN_IDENTITY" --identifier "com.hodor.app" --options runtime "$APP_BUNDLE"

# Assert byte-for-byte identity between standalone CLI and bundled helper after all signing operations (P1-05).
if ! cmp -s "$DAEMON_BIN" "$APP_BUNDLE/Contents/Helpers/com.hodor.daemon"; then
  echo "Error: standalone CLI and bundled helper bytes diverged after signing!" >&2
  exit 1
fi

codesign --verify --strict "$DAEMON_BIN"
codesign --verify --deep --strict "$APP_BUNDLE"

echo "Built and signed Hodor v${PLIST_VERSION} (${PLIST_BUILD}) [${ARCH}]:"
echo "  Identity:      $HODOR_SIGN_IDENTITY"
echo "  Helper SHA256: $HELPER_SHA256"
echo "  CLI/Daemon:    $DAEMON_BIN"
echo "  App Bundle:    $APP_BUNDLE"
