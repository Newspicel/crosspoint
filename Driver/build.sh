#!/bin/bash
# Builds the Crosspoint audio driver bundle: <repo>/build/CrosspointDriver.driver
#
# Environment:
#   CODESIGN_IDENTITY  signing identity; ad-hoc signature if unset or empty
#   BUILD_DIR          output directory (default: <repo>/build)
#   EXTRA_CFLAGS       additional compiler flags (used by test/run.sh for the sanitizer build)
set -euo pipefail

DRIVER_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$DRIVER_DIR/.." && pwd)"
BUILD_DIR="${BUILD_DIR:-$REPO_DIR/build}"
BUNDLE="$BUILD_DIR/CrosspointDriver.driver"

# EXTRA_CFLAGS is split on whitespace on purpose.
read -r -a EXTRA_FLAGS <<< "${EXTRA_CFLAGS:-}"

rm -rf "$BUNDLE"
mkdir -p "$BUNDLE/Contents/MacOS"

# -Wfunction-effects makes the compiler check that the realtime IO entry points (marked
# CA_REALTIME_API) call nothing that could block or allocate.
xcrun clang -bundle -arch arm64 -mmacosx-version-min=27.0 -O2 \
    -std=c11 -fvisibility=hidden \
    -Wall -Wextra -Werror -Wpedantic -Wconversion -Wshadow -Wfunction-effects \
    ${EXTRA_FLAGS[@]+"${EXTRA_FLAGS[@]}"} \
    -framework CoreAudio -framework CoreFoundation \
    -o "$BUNDLE/Contents/MacOS/CrosspointDriver" \
    "$DRIVER_DIR/CrosspointDriver.c"

cp "$DRIVER_DIR/Info.plist" "$BUNDLE/Contents/Info.plist"

if [[ -n "${CODESIGN_IDENTITY:-}" ]]; then
    codesign --force --options runtime --sign "$CODESIGN_IDENTITY" "$BUNDLE"
    echo "Signed with identity: $CODESIGN_IDENTITY"
else
    codesign --force --sign - "$BUNDLE"
    echo "Signed ad-hoc (set CODESIGN_IDENTITY to use a signing identity)"
fi

echo "Built $BUNDLE"
