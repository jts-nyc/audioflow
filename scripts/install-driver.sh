#!/bin/bash
# Opt-in installer for the optional Audioflow Core Audio HAL AudioServerPlugIn.
# Requires administrator privileges (sudo) and restarts coreaudiod.
# Never executed automatically by build.sh or test scripts.
set -euo pipefail
cd "$(dirname "$0")/.."

BUNDLE="$PWD/dist/AudioflowDriver.driver"
DEST="/Library/Audio/Plug-Ins/HAL/AudioflowDriver.driver"

if [ ! -d "$BUNDLE" ]; then
  echo "Driver bundle not found at $BUNDLE. Build it first with ./scripts/build-tier2.sh" >&2
  exit 1
fi

echo "Installing $BUNDLE -> $DEST (requires sudo)..."
sudo rm -rf "$DEST"
sudo cp -R "$BUNDLE" "$DEST"
sudo chown -R root:wheel "$DEST"
sudo chmod -R go-w "$DEST"
codesign --verify --strict "$DEST"

echo "Restarting coreaudiod..."
sudo killall coreaudiod || true
echo "Installed AudioflowDriver.driver (integration prototype)."
echo "Note: this bundle currently links AFTransport for HAL compliance and harness testing."
echo "AFSwitch/AFPLL are standalone C modules, and a sandboxed coreaudiod Mach broker is not yet wired, so input remains silent and output is discarded until broker attachment is added."
