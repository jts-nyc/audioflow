#!/bin/bash
# Opt-in installer for the experimental Audioflow Core Audio HAL AudioServerPlugIn.
# Requires administrator privileges (sudo) and restarts coreaudiod.
# Never executed automatically by build.sh or test scripts.
set -euo pipefail
cd "$(dirname "$0")/../.."

BUNDLE="$PWD/dist/AudioflowDriver.driver"
DEST_DIR="/Library/Audio/Plug-Ins/HAL"
DEST="$DEST_DIR/AudioflowDriver.driver"

if [[ -L "$BUNDLE" || ! -d "$BUNDLE" ]]; then
  echo "Refusing to install: $BUNDLE is missing or a symlink. Build it first with ./experimental/scripts/build-tier2.sh" >&2
  exit 1
fi
if [[ -L "$DEST_DIR" || -L "$DEST" ]]; then
  echo "Refusing to install through symlink at $DEST" >&2
  exit 1
fi

# Verify code signature BEFORE invoking sudo.
codesign --verify --strict "$BUNDLE"

echo "Installing $BUNDLE -> $DEST (requires sudo)..."
STAGING="$DEST_DIR/.AudioflowDriver.staging.$$"
sudo rm -rf "$STAGING"
sudo ditto "$BUNDLE" "$STAGING"
sudo chown -R root:wheel "$STAGING"
sudo chmod -R go-w "$STAGING"
codesign --verify --strict "$STAGING"
sudo rm -rf "$DEST"
sudo mv "$STAGING" "$DEST"
codesign --verify --strict "$DEST"

echo "Restarting coreaudiod..."
sudo killall coreaudiod || true
echo "Installed AudioflowDriver.driver (experimental integration prototype)."
echo "Note: a sandboxed coreaudiod Mach broker is not yet wired, so input remains silent and output is discarded until broker attachment is added."
