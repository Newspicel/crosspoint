#!/bin/bash
# Builds build/Crosspoint.app: the menu bar app with the browser bridge,
# the virtual microphone driver and the browser extension inside.
#
#   Scripts/build-app.sh            release build
#   Scripts/build-app.sh debug      debug build
#
# Signing: set CODESIGN_IDENTITY to choose a certificate. Without it the
# first "Apple Development" certificate is used, or an ad-hoc signature if
# there is none. A real certificate keeps macOS privacy permissions across
# rebuilds; ad-hoc signatures make macOS ask again after every build.
set -euo pipefail

cd "$(dirname "$0")/.."
CONFIG="${1:-release}"
APP="build/Crosspoint.app"

IDENTITY="${CODESIGN_IDENTITY:-}"
if [[ -z "$IDENTITY" ]]; then
    IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null \
        | awk '/Apple Development/ { print $2; exit }' || true)"
fi
IDENTITY="${IDENTITY:--}"

echo "==> Building ($CONFIG)"
swift build -c "$CONFIG" --product Crosspoint
swift build -c "$CONFIG" --product CrosspointBridge
BIN="$(swift build -c "$CONFIG" --show-bin-path)"

echo "==> Building driver"
CODESIGN_IDENTITY="$IDENTITY" Driver/build.sh

echo "==> Assembling $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN/Crosspoint" "$BIN/CrosspointBridge" "$APP/Contents/MacOS/"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp -R build/CrosspointDriver.driver "$APP/Contents/Resources/"
mkdir -p "$APP/Contents/Resources/Extension"
rsync -a --exclude '*.pem' --exclude '.DS_Store' --exclude 'test' Extension/ "$APP/Contents/Resources/Extension/"

if [[ ! -f build/AppIcon.icns || Scripts/make-icon.swift -nt build/AppIcon.icns ]]; then
    echo "==> Drawing icon"
    swift Scripts/make-icon.swift build/AppIcon.icns
fi
cp build/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

echo "==> Signing with ${IDENTITY/#-/ad-hoc signature}"
codesign --force --sign "$IDENTITY" --timestamp=none --options runtime \
    "$APP/Contents/Resources/CrosspointDriver.driver"
codesign --force --sign "$IDENTITY" --timestamp=none --options runtime "$APP/Contents/MacOS/CrosspointBridge"
codesign --force --sign "$IDENTITY" --timestamp=none --options runtime \
    --entitlements Resources/Crosspoint.entitlements "$APP"
codesign --verify --deep --strict "$APP"

echo "==> Done: $APP"
