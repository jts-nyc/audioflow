#!/bin/bash
set -eu
trap 'echo "Installation stopped. Read the message above and press Return to close."; read -r answer || true' ERR
cd "$(dirname "$0")"
if ! xcode-select -p >/dev/null 2>&1; then
    echo "Install Apple's Command Line Tools and run this installer again."
    xcode-select --install
    exit 0
fi
./scripts/install.sh
open "$HOME/Applications/Audioflow.app"
