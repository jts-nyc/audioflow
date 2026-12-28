#!/bin/sh
set -eu
app="$HOME/Applications/Audioflow.app/Contents/MacOS/audioflow"
if [ ! -x "$app" ]; then
    echo "Build Audioflow first. Run ./scripts/install.sh in the jts-nyc/audioflow checkout." >&2
    exit 1
fi
exec "$app" mcp
