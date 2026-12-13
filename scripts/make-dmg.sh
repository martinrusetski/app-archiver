#!/bin/bash
# Builds App Archiver and packs it into a disk image, the same way here and in the release workflow.
# Usage: scripts/make-dmg.sh [output.dmg]
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION="$(tr -d '[:space:]' < VERSION)"
DMG="${1:-build/AppArchiver-v${VERSION}.dmg}"
scripts/build-app.sh

STAGING="$(mktemp -d build/dmg.XXXXXX)"
trap 'rm -rf "$STAGING"' EXIT
ditto "build/App Archiver.app" "$STAGING/App Archiver.app"
ln -s /Applications "$STAGING/Applications"
cat > "$STAGING/README.txt" <<'TXT'
App Archiver - Installation

1. Drag App Archiver to the Applications folder.

2. App Archiver isn't notarized by Apple, so macOS blocks it the first time
   you open it. Go to System Settings > Privacy & Security and click
   Open Anyway. Or run this in Terminal:

     xattr -dr com.apple.quarantine "/Applications/App Archiver.app"

3. App Archiver needs Full Disk Access to read other apps' data, and offers
   a helper for files that need admin rights. Both are in its Settings.

4. Later versions install from within the app: App Archiver > Check for Updates.
TXT

mkdir -p "$(dirname "$DMG")"
rm -f "$DMG"
hdiutil create -srcfolder "$STAGING" -volname "App Archiver" -fs HFS+ \
    -format UDZO -imagekey zlib-level=9 -ov "$DMG" >/dev/null
echo "Made $DMG"
