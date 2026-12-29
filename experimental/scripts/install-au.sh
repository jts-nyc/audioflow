#!/bin/bash
# Opt-in user-local installer for the experimental AudioflowBridge AUv2 component (no sudo required).
set -euo pipefail
cd "$(dirname "$0")/../.."

BUNDLE="$PWD/dist/AudioflowBridge.component"
DEST_DIR="$HOME/Library/Audio/Plug-Ins/Components"
DEST="$DEST_DIR/AudioflowBridge.component"

if [[ -L "$BUNDLE" || ! -d "$BUNDLE" ]]; then
  echo "AU component missing or symlink at $BUNDLE. Build it first with ./experimental/scripts/build-tier2.sh" >&2
  exit 1
fi
codesign --verify --strict "$BUNDLE"

mkdir -p "$DEST_DIR"
rm -rf "$DEST"
ditto "$BUNDLE" "$DEST"
codesign --verify --strict "$DEST"
killall -9 AudioComponentRegistrar 2>/dev/null || true
echo "Installed $DEST. Verify with: auval -v aufx afbr AFlw"
