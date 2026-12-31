#!/usr/bin/env bash
# Package riptide-macos-driver into a macOS .app bundle so TCC permissions
# (Accessibility, Post Event & Screen Recording) bind cleanly to
# com.ghchinoy.riptide-macos-driver.
#
# Environment variables:
#   VERSION        Bundle version (default: 0.1.0; leading 'v' stripped)
#   OUT_DIR        Output directory (default: <repo>/dist)
#   ARCH           "native" (default), "arm64", "x86_64", or "universal"
#   SIGN_IDENTITY  "auto" (default: first local Apple Development / Developer ID cert,
#                  falling back to ad-hoc "-"), "-" (force ad-hoc), or an explicit
#                  certificate SHA-1 / common name.
#   ARCHIVE        Set to "1" to also produce a release .tar.gz and .sha256 in OUT_DIR.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="RiptideMacOSDriver.app"
BUNDLE_ID="com.ghchinoy.riptide-macos-driver"
RAW_VERSION="${VERSION:-0.2.1}"
CLEAN_VERSION="${RAW_VERSION#v}"
OUT_DIR="${OUT_DIR:-$ROOT_DIR/dist}"
APP_DIR="$OUT_DIR/$APP_NAME"
ARCH="${ARCH:-native}"
SIGN_IDENTITY="${SIGN_IDENTITY:-auto}"
ARCHIVE="${ARCHIVE:-0}"

BUILD_ARGS=(--package-path "$ROOT_DIR" -c release)
case "$ARCH" in
  native)
    ARCH_LABEL="$(uname -m)"
    ;;
  arm64|x86_64)
    BUILD_ARGS+=(--arch "$ARCH")
    ARCH_LABEL="$ARCH"
    ;;
  universal)
    BUILD_ARGS+=(--arch arm64 --arch x86_64)
    ARCH_LABEL="universal"
    ;;
  *)
    echo "Unsupported ARCH='$ARCH' (expected: native, arm64, x86_64, universal)" >&2
    exit 1
    ;;
esac

echo "Building release binary (arch: $ARCH_LABEL)..."
swift build "${BUILD_ARGS[@]}"

BIN_DIR="$(swift build "${BUILD_ARGS[@]}" --show-bin-path)"
BIN_PATH="$BIN_DIR/riptide-macos-driver"
if [[ ! -x "$BIN_PATH" ]]; then
  echo "Expected binary not found at $BIN_PATH" >&2
  exit 1
fi

rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources"
cp "$BIN_PATH" "$APP_DIR/Contents/MacOS/riptide-macos-driver"

cat > "$APP_DIR/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleExecutable</key>
    <string>riptide-macos-driver</string>
    <key>CFBundleIdentifier</key>
    <string>${BUNDLE_ID}</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>RiptideMacOSDriver</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${CLEAN_VERSION}</string>
    <key>CFBundleVersion</key>
    <string>${CLEAN_VERSION}</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSAppleEventsUsageDescription</key>
    <string>Riptide macOS Driver activates target windows to execute automated desktop test actions.</string>
</dict>
</plist>
EOF

resolve_auto_identity() {
  local identities
  identities="$(security find-identity -v -p codesigning 2>/dev/null || true)"
  # Prefer Apple Development for local dev stability, then Developer ID Application, then any valid local cert.
  local hash
  hash="$(printf '%s\n' "$identities" | awk '/Apple Development:/ {print $2; exit}')"
  if [[ -z "$hash" ]]; then
    hash="$(printf '%s\n' "$identities" | awk '/Developer ID Application:/ {print $2; exit}')"
  fi
  if [[ -z "$hash" ]]; then
    hash="$(printf '%s\n' "$identities" | awk '/^[[:space:]]*[0-9]+\)/ {print $2; exit}')"
  fi
  printf '%s' "$hash"
}

RESOLVED_IDENTITY="$SIGN_IDENTITY"
USED_AUTO=0
if [[ "$SIGN_IDENTITY" == "auto" ]]; then
  USED_AUTO=1
  AUTO_HASH="$(resolve_auto_identity)"
  if [[ -n "$AUTO_HASH" ]]; then
    RESOLVED_IDENTITY="$AUTO_HASH"
  else
    RESOLVED_IDENTITY="-"
  fi
fi

sign_bundle() {
  local identity="$1"
  if [[ "$identity" == "-" ]]; then
    codesign --force --deep --sign - "$APP_DIR"
  else
    codesign --force --deep --options runtime --sign "$identity" "$APP_DIR"
  fi
}

if [[ "$RESOLVED_IDENTITY" == "-" ]]; then
  echo "Signing bundle with ad-hoc identity (-)..."
  sign_bundle "-"
else
  echo "Signing bundle with identity $RESOLVED_IDENTITY..."
  if ! sign_bundle "$RESOLVED_IDENTITY"; then
    if [[ "$USED_AUTO" == "1" ]]; then
      echo "Warning: auto-detected signing identity failed; falling back to ad-hoc signing (-)." >&2
      sign_bundle "-"
    else
      exit 1
    fi
  fi
fi

codesign --verify --deep --strict "$APP_DIR"
SIGN_SUMMARY="$(codesign -dvv "$APP_DIR" 2>&1 | grep -E '^(Identifier|Authority|Signature)=' | tr '\n' ' ')"

echo "Bundled: $APP_DIR"
echo "Binary:  $APP_DIR/Contents/MacOS/riptide-macos-driver"
echo "Signed:  $SIGN_SUMMARY"

if [[ "$ARCHIVE" == "1" ]]; then
  ARCHIVE_NAME="riptide-macos-driver_${CLEAN_VERSION}_darwin_${ARCH_LABEL}.tar.gz"
  ARCHIVE_PATH="$OUT_DIR/$ARCHIVE_NAME"
  rm -f "$ARCHIVE_PATH" "$ARCHIVE_PATH.sha256"
  COPYFILE_DISABLE=1 tar -C "$OUT_DIR" -czf "$ARCHIVE_PATH" "$APP_NAME"
  (cd "$OUT_DIR" && shasum -a 256 "$ARCHIVE_NAME" > "$ARCHIVE_NAME.sha256")
  echo "Archive: $ARCHIVE_PATH"
  cat "$ARCHIVE_PATH.sha256"
fi
