#!/usr/bin/env bash
# Package riptide-macos-driver into a macOS .app bundle so TCC permissions
# (Accessibility & Screen Recording) bind cleanly to com.ghchinoy.riptide-macos-driver.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="RiptideMacOSDriver.app"
BUNDLE_ID="com.ghchinoy.riptide-macos-driver"
VERSION="${VERSION:-0.1.0}"
OUT_DIR="${OUT_DIR:-$ROOT_DIR/dist}"
APP_DIR="$OUT_DIR/$APP_NAME"

echo "Building release binary..."
swift build --package-path "$ROOT_DIR" -c release

BIN_PATH="$ROOT_DIR/.build/release/riptide-macos-driver"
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
    <string>${VERSION}</string>
    <key>CFBundleVersion</key>
    <string>${VERSION}</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSAppleEventsUsageDescription</key>
    <string>Riptide macOS Driver activates target windows to execute automated desktop test actions.</string>
</dict>
</plist>
EOF

# Ad-hoc sign locally so macOS TCC retains a stable code signature across rebuilds
# (override SIGN_IDENTITY with a Developer ID Application identity for distribution).
SIGN_IDENTITY="${SIGN_IDENTITY:--}"
codesign --force --sign "$SIGN_IDENTITY" "$APP_DIR"

echo "Bundled: $APP_DIR"
echo "Binary:  $APP_DIR/Contents/MacOS/riptide-macos-driver"
