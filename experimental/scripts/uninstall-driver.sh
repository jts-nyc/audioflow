#!/bin/bash
# Opt-in uninstaller for AudioflowDriver.driver.
set -euo pipefail
DEST="/Library/Audio/Plug-Ins/HAL/AudioflowDriver.driver"
if [ -d "$DEST" ]; then
  echo "Removing $DEST (requires sudo)..."
  sudo rm -rf "$DEST"
  echo "Restarting coreaudiod..."
  sudo killall coreaudiod || true
  echo "Removed AudioflowDriver.driver."
else
  echo "AudioflowDriver.driver is not installed at $DEST."
fi
