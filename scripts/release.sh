#!/usr/bin/env bash
# Build Paddock.app, upload it as a GitHub release, and point the Homebrew tap at it.
# Usage: scripts/release.sh 1.1
set -euo pipefail

version="${1:?usage: scripts/release.sh <version>}"
cd "$(dirname "${BASH_SOURCE[0]}")/.."
tap="${PADDOCK_TAP_DIR:-../homebrew-paddock}"

rm -rf build/Paddock.app
PADDOCK_VERSION="$version" ./scripts/make-app.sh
zip="build/Paddock-$version.zip"
rm -f "$zip"
ditto -c -k --keepParent build/Paddock.app "$zip"
sha=$(shasum -a 256 "$zip" | cut -d' ' -f1)

gh release create "v$version" "$zip" --title "Paddock $version" --notes "Install or update with: brew upgrade --cask paddock"

cask="$tap/Casks/paddock.rb"
if [[ -f "$cask" ]]; then
    sed -i '' -E "s/^  version \".*\"/  version \"$version\"/; s/^  sha256 \".*\"/  sha256 \"$sha\"/" "$cask"
    git -C "$tap" commit -qam "Paddock $version"
    git -C "$tap" push -q
    echo "Updated the Homebrew tap to $version."
else
    echo "Tap not found at $tap. Set version \"$version\" and sha256 \"$sha\" in Casks/paddock.rb by hand."
fi
