#!/bin/bash
set -e

# CommandLineTools alone doesn't ship the SwiftUI macro plugin for the
# current beta SDK — build with Xcode-beta's toolchain instead.
export DEVELOPER_DIR="/Applications/Xcode-beta.app/Contents/Developer"

PROJ_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_NAME="MindPalace"
BUNDLE="$HOME/Applications/${APP_NAME}.app"
BINARY_NAME="MindPalaceApp"

echo "==> Building release binary..."
cd "$PROJ_DIR"
swift build -c release

echo "==> Assembling ${APP_NAME}.app bundle..."
rm -rf "$BUNDLE"
mkdir -p "$BUNDLE/Contents/MacOS"
mkdir -p "$BUNDLE/Contents/Resources"

cp ".build/release/$BINARY_NAME"       "$BUNDLE/Contents/MacOS/$BINARY_NAME"
cp "Support/Info.plist"                "$BUNDLE/Contents/Info.plist"
cp "Support/AppIcon.icns"              "$BUNDLE/Contents/Resources/AppIcon.icns"

# Copy web resources so Bundle.main can find them at runtime
for f in index.html sw.js manifest.json icon.png home.png home_portrait.png apple-touch-icon.png; do
    cp "Sources/MindPalaceApp/Resources/$f" "$BUNDLE/Contents/Resources/"
done

# Touch to invalidate Finder's icon cache for this path
touch "$BUNDLE"

echo "==> Signing ${APP_NAME}.app with Developer ID..."
codesign --sign "Developer ID Application: Doug Metz (Y3XL2RD4XW)" \
  --options runtime \
  --entitlements "Support/MindPalace.entitlements" \
  --force --deep \
  "$BUNDLE"

echo "==> Notarizing ${APP_NAME}.app..."
ZIP="$HOME/Applications/${APP_NAME}.zip"
ditto -c -k --keepParent "$BUNDLE" "$ZIP"
xcrun notarytool submit "$ZIP" \
  --keychain-profile "mindpalace-notary" \
  --wait
rm -f "$ZIP"

echo "==> Stapling notarization ticket..."
xcrun stapler staple "$BUNDLE"

echo "==> Done. $BUNDLE is signed, notarized, and stapled."
echo ""
echo "NOTE: If this is your first time using the .app bundle, you must grant"
echo "Full Disk Access to MindPalace in:"
echo "  System Settings → Privacy & Security → Full Disk Access"
echo ""
echo "Remove any old 'MindPalaceApp' bare-binary entry from that list first."
