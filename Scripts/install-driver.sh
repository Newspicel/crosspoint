#!/bin/bash
# Builds the Crosspoint audio driver and installs it for all users:
#   /Library/Audio/Plug-Ins/HAL/CrosspointDriver.driver
#
# Asks for the administrator password (sudo). Set CODESIGN_IDENTITY to sign the driver with a
# signing identity instead of ad-hoc.
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUNDLE="$REPO_DIR/build/CrosspointDriver.driver"
HAL_DIR="/Library/Audio/Plug-Ins/HAL"
TARGET="$HAL_DIR/CrosspointDriver.driver"

if [[ "$(id -u)" -eq 0 ]]; then
    echo "Run this script as yourself, not with sudo: it asks for the password when it needs it," >&2
    echo "and the build should not leave root-owned files in the repository." >&2
    exit 1
fi

echo "==> Building the driver"
"$REPO_DIR/Driver/build.sh"

echo "==> Installing to $TARGET (administrator password required)"
sudo mkdir -p "$HAL_DIR"
if [[ -e "$TARGET" ]]; then
    echo "    Removing the existing copy"
    sudo rm -rf "$TARGET"
fi
sudo cp -R "$BUNDLE" "$TARGET"
sudo chown -R root:wheel "$TARGET"
sudo chmod -R u=rwX,go=rX "$TARGET"

if ! codesign --verify --strict "$TARGET"; then
    echo "The installed driver failed its code signature check; the audio server will not load it." >&2
    exit 1
fi

# The audio server only scans for drivers when it starts. launchd restarts it immediately; on
# current macOS this interrupts all audio for about a second.
echo "==> Restarting the audio server (all audio pauses for a moment)"
if ! sudo killall coreaudiod; then
    echo "    coreaudiod was not running; it loads the driver the next time it starts."
fi

echo
echo "Done. \"Crosspoint Mic\" and \"Crosspoint Mic 2\" should now be listed as input devices"
echo "(System Settings > Sound > Input). If they are missing, restart the Mac once."
echo "To remove the driver again, run Scripts/uninstall-driver.sh"
