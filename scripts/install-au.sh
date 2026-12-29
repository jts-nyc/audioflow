#!/bin/bash
# Opt-in user-local installer for the AudioflowBridge AUv2 component (no sudo required).
set -euo pipefail
cd "$(dirname "$0")/.."

BUNDLE="$PWD/dist/AudioflowBridge.component"
DEST_DIR="$HOME/Library/Audio/Plug-Ins/Components"
DEST="$DEST_DIR/AudioflowBridge.component"

if [ ! -d "$BUNDLE" ]; then
  echo "AU component not found at $BUNDLE. Build it first with ./scripts/build-tier2.sh" >&2
  exit 1
fi

mkdir -p "$DEST_DIR"
rm -rf "$DEST"
cp -R "$BUNDLE" "$DEST"
codesign --verify --strict "$DEST"
killall -9 AudioComponentRegistrar 2>/dev/null || true
echo "Installed $DEST. Verify with: auval -v aufx afbr AFlw"
