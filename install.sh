#!/bin/bash
# One-step Paddock installer. Paste this into Terminal:
#   /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/juliangodfreybird-rgb/Paddock/main/install.sh)"
# Running it again updates Paddock.
set -euo pipefail

if [[ "$(uname -m)" != "arm64" ]]; then
    echo "Sorry, Paddock needs a Mac with Apple Silicon (M1 or newer)."
    exit 1
fi

brew=/opt/homebrew/bin/brew
if [[ ! -x "$brew" ]]; then
    echo "==> First installing Homebrew, which Paddock uses to install and update itself."
    echo "    When it asks for your password, type your Mac login password (nothing shows as you type) and press Return."
    /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
    if ! grep -qs 'brew shellenv' ~/.zprofile; then
        echo 'eval "$(/opt/homebrew/bin/brew shellenv)"' >> ~/.zprofile
    fi
fi

tap=juliangodfreybird-rgb/paddock
cask=$tap/paddock
"$brew" tap "$tap"
# Homebrew 7 and later won't load casks from other people's taps until they're trusted.
if "$brew" trust --help >/dev/null 2>&1; then
    "$brew" trust "$tap" >/dev/null
fi
if "$brew" list --cask paddock >/dev/null 2>&1; then
    echo "==> Updating Paddock"
    "$brew" update --quiet || true
    "$brew" upgrade --cask "$cask" || true
else
    echo "==> Installing Paddock"
    "$brew" install --cask "$cask"
fi

echo "==> All done! Opening Paddock. Click \"Set up for Steam\" to get started."
open -a Paddock
