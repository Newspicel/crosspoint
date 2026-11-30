#!/bin/bash
# Removes the Crosspoint audio driver from /Library/Audio/Plug-Ins/HAL.
#
# Asks for the administrator password (sudo).
set -euo pipefail

TARGET="/Library/Audio/Plug-Ins/HAL/CrosspointDriver.driver"

if [[ ! -e "$TARGET" ]]; then
    echo "The Crosspoint driver is not installed ($TARGET does not exist). Nothing to do."
    exit 0
fi

echo "==> Removing $TARGET (administrator password required)"
sudo rm -rf "$TARGET"

# The audio server keeps a loaded driver until it restarts. launchd restarts it immediately; on
# current macOS this interrupts all audio for about a second.
echo "==> Restarting the audio server (all audio pauses for a moment)"
if ! sudo killall coreaudiod; then
    echo "    coreaudiod was not running; nothing to restart."
fi

echo
echo "Done. The Crosspoint Mic devices are gone."
