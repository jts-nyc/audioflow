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
    if [[ "$(readlink "$cli" || true)" != "$app/Contents/MacOS/audioflow" ]] && ! cmp -s scripts/audioflow "$cli"; then
        echo "Existing command at $cli. Move it aside before installing." >&2
        exit 1
    fi
fi
./scripts/build.sh
mkdir -p "$HOME/Applications" "$HOME/.local/bin"
ditto dist/Audioflow.app "$app"
codesign --verify --strict "$app"
# Never write through an old symlink into the app executable.
launcher=$(mktemp "$HOME/.local/bin/.audioflow.XXXXXX")
install -m 755 scripts/audioflow "$launcher"
mv -f "$launcher" "$cli"
"$cli" doctor | plutil -extract bundled raw -o - - | grep -qx true
echo "Installed $cli"
echo 'Run ~/.local/bin/audioflow doctor to check your setup.'
