#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
expected_version=$(tr -d '[:space:]' < VERSION)
plist_version=$(plutil -extract CFBundleShortVersionString raw -o - Resources/Info.plist)
if [[ "$plist_version" != "$expected_version" ]]; then
  echo "Version mismatch: VERSION=$expected_version vs Resources/Info.plist=$plist_version" >&2
  exit 1
fi
swift build -c release
app="$PWD/dist/Audioflow.app"
mkdir -p "$app/Contents/MacOS"
cp Resources/Info.plist "$app/Contents/"
mkdir -p "$app/Contents/Resources"
cp Resources/Audioflow.icns "$app/Contents/Resources/"
cp plugins/audioflow/.claude-plugin/icon.png "$app/Contents/Resources/Logo.png"
cp -f "$(swift build -c release --show-bin-path)/audioflow" "$app/Contents/MacOS/"
codesign --force --sign "${SIGN_IDENTITY:--}" --options runtime --entitlements Resources/Audioflow.entitlements "$app"
codesign --verify --strict "$app"
echo "$app"
zip -qj dist/audioflow.mcpb Resources/manifest.json plugins/audioflow/launch.sh
