#!/usr/bin/env bash
# Build Snap11 (Release) and copy Snap11.app into ./build/.
#
# Usage: ./build.sh
set -euo pipefail

cd "$(dirname "$0")"

if ! command -v xcodebuild >/dev/null 2>&1; then
    echo "error: xcodebuild not found." >&2
    echo "Install Xcode from the App Store, then run:" >&2
    echo "  sudo xcode-select -s /Applications/Xcode.app/Contents/Developer" >&2
    echo "(Command Line Tools alone are not enough for the .app bundle;" >&2
    echo " 'swift build' via Package.swift works with CLT only, but yields" >&2
    echo " a bare executable without LSUIElement / bundle identity.)" >&2
    exit 1
fi

# If xcodebuild exists but points at Command Line Tools, it fails with a
# confusing message; catch that up front.
if ! xcodebuild -version >/dev/null 2>&1; then
    echo "error: xcodebuild is present but not usable." >&2
    echo "Point xcode-select at a full Xcode install:" >&2
    echo "  sudo xcode-select -s /Applications/Xcode.app/Contents/Developer" >&2
    exit 1
fi

DERIVED_DATA="$(pwd)/build/DerivedData"
mkdir -p build

echo "==> Building Snap11 (Release, ad-hoc signed)..."
xcodebuild \
    -project Snap11.xcodeproj \
    -scheme Snap11 \
    -configuration Release \
    -derivedDataPath "$DERIVED_DATA" \
    build

APP_PATH="$DERIVED_DATA/Build/Products/Release/Snap11.app"
if [[ ! -d "$APP_PATH" ]]; then
    echo "error: build finished but Snap11.app not found at:" >&2
    echo "  $APP_PATH" >&2
    echo "Searching DerivedData for it..." >&2
    find "$DERIVED_DATA" -name "Snap11.app" -maxdepth 6 >&2 || true
    exit 1
fi

rm -rf build/Snap11.app
cp -R "$APP_PATH" build/Snap11.app

echo ""
echo "==> Done: $(pwd)/build/Snap11.app"
echo ""
echo "Run it:"
echo "  open build/Snap11.app"
echo "Snap11 is a menu-bar app (no Dock icon) — look for its icon in the"
echo "menu bar, top-right of the screen."
echo ""
echo "First-run permissions:"
echo "  1. Accessibility (REQUIRED — window moving/resizing, drag-to-edge,"
echo "     global hotkeys):"
echo "       System Settings > Privacy & Security > Accessibility"
echo "       Enable Snap11. If it is not listed, click +, add"
echo "       build/Snap11.app, then enable it. Quit and relaunch Snap11"
echo "       after granting."
echo "  2. Screen Recording (OPTIONAL — live window thumbnails in Snap"
echo "     Assist / Alt+Tab; without it you get app icons instead):"
echo "       System Settings > Privacy & Security > Screen Recording"
echo "       Enable Snap11, then quit and relaunch."
echo ""
echo "Note: the app is ad-hoc signed. Every rebuild changes its code"
echo "signature, so macOS may treat it as a new app and you may need to"
echo "re-grant the permissions above after rebuilding."
