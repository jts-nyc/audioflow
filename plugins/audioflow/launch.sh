#!/bin/sh
set -eu
for base in "$HOME/Applications" "/Applications"; do
    app="$base/Audioflow.app/Contents/MacOS/audioflow"
    if [ -x "$app" ]; then exec "$app" mcp; fi
done
echo "Install Audioflow in your Applications folder first." >&2
exit 1
