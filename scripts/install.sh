#!/bin/bash
# User-local installation. No administrator privileges or shell profile edits.
set -euo pipefail
cd "$(dirname "$0")/.."
sdk=$(xcrun --sdk macosx --show-sdk-version 2>/dev/null || true)
if [[ -z "$sdk" ]] || (( ${sdk%%.*} < 26 )); then
    echo "Building Audioflow requires the macOS 26 SDK or newer. Update Xcode or Command Line Tools before installing." >&2
    exit 1
fi
app="$HOME/Applications/Audioflow.app"
cli="$HOME/.local/bin/audioflow"
if [[ -e "$app" || -L "$app" ]]; then
    if /usr/sbin/lsof -t -- "$app/Contents/MacOS/audioflow" >/dev/null 2>&1; then
        echo "Stop active sessions, close connected Audioflow clients and quit Audioflow before updating." >&2
        exit 1
    fi
    id=$(plutil -extract CFBundleIdentifier raw -o - "$app/Contents/Info.plist" 2>/dev/null || true)
    if [[ "$id" != io.github.jts-nyc.Audioflow || -L "$app" ]]; then
        echo "Refusing to replace an unrelated app at $app" >&2
        exit 1
    fi
fi
if [[ -e "$cli" || -L "$cli" ]]; then
    if [[ "$(readlink "$cli" || true)" != "$app/Contents/MacOS/audioflow" ]] &&
       ! cmp -s scripts/audioflow "$cli" && ! cmp -s scripts/legacy-launcher "$cli"; then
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
support="$HOME/Library/Application Support/Audioflow"
mkdir -p "$support/skills/audioflow"
cp dist/audioflow.mcpb "$support/"
cp plugins/audioflow/skills/audioflow/SKILL.md "$support/skills/audioflow/SKILL.md"
echo "Installed $app and $cli"
echo 'Run ~/.local/bin/audioflow doctor to check your setup.'
