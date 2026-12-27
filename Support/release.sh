#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
ROOT_DIR="$(pwd)"

# Keep all subprocess temporary files strictly inside the project directory.
mkdir -p "$ROOT_DIR/.build/tmp"
export TMPDIR="$ROOT_DIR/.build/tmp"

ARCH="arm64"
OUTPUT_DIR="dist"
SKIP_TESTS=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --arch)
      [[ $# -ge 2 ]] || { echo "Error: --arch requires a value" >&2; exit 2; }
      ARCH="$2"
      shift 2
      ;;
    --output-dir)
      [[ $# -ge 2 ]] || { echo "Error: --output-dir requires a value" >&2; exit 2; }
      OUTPUT_DIR="$2"
      shift 2
      ;;
    --skip-tests)
      SKIP_TESTS=1
      shift
      ;;
    -h|--help)
      echo "Usage: ./Support/release.sh [--arch arm64] [--output-dir dist] [--skip-tests]"
      exit 0
      ;;
    *)
      echo "Error: unknown option '$1'" >&2
      exit 2
      ;;
  esac
done

if [[ "$SKIP_TESTS" -eq 0 ]]; then
  echo "==> Running unit tests..."
  swift test \
    --disable-sandbox \
    --cache-path .build/cache \
    --config-path .build/config \
    --security-path .build/security
fi

echo "==> Building release bundle (arch=${ARCH})..."
ARCH="$ARCH" ./Support/build-app.sh

VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Support/Info.plist)"
BIN_DIR="$(swift build -c release --arch "$ARCH" --disable-sandbox --cache-path .build/cache --config-path .build/config --security-path .build/security --show-bin-path)"
APP_BUNDLE="$BIN_DIR/Hodor.app"
DAEMON_BIN="$BIN_DIR/hodor"

if [[ ! -d "$APP_BUNDLE" || ! -x "$DAEMON_BIN" ]]; then
  echo "Error: built app bundle or daemon binary not found in $BIN_DIR" >&2
  exit 1
fi

mkdir -p "$OUTPUT_DIR" "$ROOT_DIR/.build"
ZIP_PATH="${OUTPUT_DIR}/Hodor-${VERSION}-${ARCH}.zip"

# Register cleanup trap BEFORE creating temporary directories; never touch existing ZIP_PATH until verified (P2-09).
WORK_TMP=""
PUBLISH_TMP=""
cleanup() {
  if [[ -n "$PUBLISH_TMP" && -e "$PUBLISH_TMP" ]]; then
    rm -f "$PUBLISH_TMP"
  fi
  if [[ -n "$WORK_TMP" && -d "$WORK_TMP" ]]; then
    rm -rf "$WORK_TMP"
  fi
}
trap cleanup EXIT

WORK_TMP="$(mktemp -d "$ROOT_DIR/.build/release-work.XXXXXX")"
STAGING_DIR="$WORK_TMP/staging"
VERIFY_UNZIP="$WORK_TMP/verify-unzip"
VERIFY_DITTO="$WORK_TMP/verify-ditto"
TEMP_ZIP="$WORK_TMP/Hodor-${VERSION}-${ARCH}.zip"
mkdir -p "$STAGING_DIR" "$VERIFY_UNZIP" "$VERIFY_DITTO"

cp -R "$APP_BUNDLE" "$STAGING_DIR/Hodor.app"
find "$STAGING_DIR" -name '.DS_Store' -delete
xattr -cr "$STAGING_DIR/Hodor.app"

echo "==> Packaging pure ZIP (staging): $TEMP_ZIP"
ditto -c -k --keepParent --norsrc --noextattr --noacl "$STAGING_DIR/Hodor.app" "$TEMP_ZIP"

echo "==> Verifying ZIP entries with unzip -Z1..."
# Capture complete listing first so non-zero unzip exit aborts immediately under set -euo pipefail (P2-09).
ZIP_ENTRIES="$(unzip -Z1 "$TEMP_ZIP")"
if [[ -z "$ZIP_ENTRIES" ]]; then
  echo "Gate failed: ZIP archive is empty" >&2
  exit 1
fi

ENTRY_COUNT=0
DUP_CHECK_FILE="$WORK_TMP/entries.txt"
: > "$DUP_CHECK_FILE"

while IFS= read -r entry; do
  [[ -n "$entry" ]] || { echo "Gate failed: blank entry in ZIP listing" >&2; exit 1; }
  ENTRY_COUNT=$((ENTRY_COUNT + 1))

  if [[ "$entry" != Hodor.app/* ]]; then
    echo "Gate failed: entry does not start with 'Hodor.app/': $entry" >&2
    exit 1
  fi
  if [[ "$entry" == /* || "$entry" == *".."* ]]; then
    echo "Gate failed: unsafe path traversal component in ZIP entry: $entry" >&2
    exit 1
  fi
  if [[ "$entry" == *".DS_Store"* || "$entry" == *"__MACOSX"* || "$entry" == ._* || "$entry" == */._* ]]; then
    echo "Gate failed: forbidden metadata entry found in ZIP: $entry" >&2
    exit 1
  fi
  printf '%s\n' "$entry" >> "$DUP_CHECK_FILE"
done <<< "$ZIP_ENTRIES"

UNIQUE_COUNT="$(sort -u "$DUP_CHECK_FILE" | wc -l | tr -d ' ')"
if [[ "$UNIQUE_COUNT" -ne "$ENTRY_COUNT" ]]; then
  echo "Gate failed: duplicate entries detected in ZIP ($ENTRY_COUNT total vs $UNIQUE_COUNT unique)" >&2
  exit 1
fi

EXPECTED_HELPER_SHA="$(shasum -a 256 "$DAEMON_BIN" | awk '{print $1}')"

verify_extracted_tree() {
  local label="$1"
  local dir="$2"
  local top_entries
  top_entries="$(ls -A "$dir")"
  if [[ "$top_entries" != "Hodor.app" ]]; then
    echo "Gate failed ($label): expected only 'Hodor.app' at top level, got:" >&2
    echo "$top_entries" >&2
    exit 1
  fi

  local app_exec="$dir/Hodor.app/Contents/MacOS/Hodor"
  local helper_exec="$dir/Hodor.app/Contents/Helpers/com.hodor.daemon"
  local plist_file="$dir/Hodor.app/Contents/Info.plist"

  if [[ ! -x "$app_exec" ]]; then
    echo "Gate failed ($label): missing or non-executable $app_exec" >&2
    exit 1
  fi
  if [[ ! -x "$helper_exec" ]]; then
    echo "Gate failed ($label): missing or non-executable $helper_exec" >&2
    exit 1
  fi

  local app_archs helper_archs
  app_archs="$(lipo -archs "$app_exec")"
  helper_archs="$(lipo -archs "$helper_exec")"
  if [[ " $app_archs " != *" $ARCH "* ]]; then
    echo "Gate failed ($label): Hodor binary archs '$app_archs' missing '$ARCH'" >&2
    exit 1
  fi
  if [[ " $helper_archs " != *" $ARCH "* ]]; then
    echo "Gate failed ($label): helper binary archs '$helper_archs' missing '$ARCH'" >&2
    exit 1
  fi

  # Assert byte-for-byte identity with standalone CLI and Info.plist sealed SHA-256 (P1-05, P0-01).
  if ! cmp -s "$DAEMON_BIN" "$helper_exec"; then
    echo "Gate failed ($label): extracted helper bytes differ from standalone CLI binary" >&2
    exit 1
  fi
  local sealed_sha extracted_sha
  sealed_sha="$(/usr/libexec/PlistBuddy -c 'Print :HodorBundledHelperSHA256' "$plist_file")"
  extracted_sha="$(shasum -a 256 "$helper_exec" | awk '{print $1}')"
  if [[ "$sealed_sha" != "$EXPECTED_HELPER_SHA" || "$extracted_sha" != "$EXPECTED_HELPER_SHA" ]]; then
    echo "Gate failed ($label): helper SHA-256 mismatch (sealed=$sealed_sha extracted=$extracted_sha expected=$EXPECTED_HELPER_SHA)" >&2
    exit 1
  fi

  codesign --verify --deep --strict "$dir/Hodor.app"
}

echo "==> Verifying extraction with unzip..."
unzip -q "$TEMP_ZIP" -d "$VERIFY_UNZIP"
verify_extracted_tree "unzip" "$VERIFY_UNZIP"

echo "==> Verifying extraction with ditto -x -k..."
ditto -x -k "$TEMP_ZIP" "$VERIFY_DITTO"
verify_extracted_tree "ditto" "$VERIFY_DITTO"

# All verification gates passed — stage on the destination filesystem and rename atomically (P2-09, P2-02).
PUBLISH_TMP="$(mktemp "$OUTPUT_DIR/.Hodor-${VERSION}-${ARCH}.zip.XXXXXX")"
cp -f "$TEMP_ZIP" "$PUBLISH_TMP"
chmod 644 "$PUBLISH_TMP"
mv -f "$PUBLISH_TMP" "$ZIP_PATH"
PUBLISH_TMP=""

SIZE_BYTES="$(stat -f%z "$ZIP_PATH")"
SIZE_HUMAN="$(du -h "$ZIP_PATH" | awk '{print $1}')"
SHA256_LINE="$(shasum -a 256 "$ZIP_PATH")"

echo ""
echo "Release ZIP verified and ready:"
echo "  File:    $ZIP_PATH"
echo "  Entries: $ENTRY_COUNT"
echo "  Size:    ${SIZE_HUMAN} (${SIZE_BYTES} bytes)"
echo "  SHA-256: $SHA256_LINE"
