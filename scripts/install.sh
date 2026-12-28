#!/bin/bash
# User-local installation. No administrator privileges or shell profile edits.
set -euo pipefail
cd "$(dirname "$0")/.."
app="$HOME/Applications/Audioflow.app"
cli="$HOME/.local/bin/audioflow"
if [[ -e "$app" || -L "$app" ]]; then
    id=$(plutil -extract CFBundleIdentifier raw -o - "$app/Contents/Info.plist" 2>/dev/null || true)
    if [[ "$id" != io.github.jts-nyc.Audioflow || -L "$app" ]]; then
        echo "Refusing to replace an unrelated app at $app" >&2
        exit 1
    fi
fi
if [[ -e "$cli" || -L "$cli" ]]; then
    if [[ "$(readlink "$cli" || true)" != "$app/Contents/MacOS/audioflow" ]]; then
        echo "Existing command at $cli. Move it aside before installing." >&2
        exit 1
    fi
fi
./scripts/build.sh
mkdir -p "$HOME/Applications" "$HOME/.local/bin"
ditto dist/Audioflow.app "$app"
codesign --verify --strict "$app"
if [[ ! -L "$cli" ]]; then ln -s "$app/Contents/MacOS/audioflow" "$cli"; fi
echo "Installed $cli"
echo 'Run ~/.local/bin/audioflow doctor to check your setup.'
