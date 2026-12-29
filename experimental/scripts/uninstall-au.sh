#!/bin/bash
# Opt-in user-local uninstaller for AudioflowBridge.component.
set -euo pipefail
DEST="$HOME/Library/Audio/Plug-Ins/Components/AudioflowBridge.component"
if [ -d "$DEST" ]; then
  rm -rf "$DEST"
  killall -9 AudioComponentRegistrar 2>/dev/null || true
  echo "Removed $DEST."
else
  echo "AudioflowBridge.component is not installed at $DEST."
fi
