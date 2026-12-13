#!/bin/bash
# Builds "App Archiver.app" into build/, with its helper and command-line tool inside.
#
# Signs with your Apple Development certificate, or the one named in SIGNING_IDENTITY. The helper
# only accepts requests from programs signed by the same developer team, so an ad hoc signed
# build runs, but can't install or use the helper.
set -euo pipefail
cd "$(dirname "$0")/.."

swift build -c release --product AppArchiverApp
swift build -c release --product AppArchiverHelper
swift build -c release --product apparchiver
swift build -c release --product AppArchiverShortcut
BIN="$(swift build -c release --show-bin-path)"
APP="build/App Archiver.app"
# The version is in VERSION. The build number counts the commits on main, so every later build has
# a higher one, which is how Sparkle tells which build is newer.
VERSION="$(tr -d '[:space:]' < VERSION)"
BUILD_NUMBER="${BUILD_NUMBER:-$(git rev-list --count HEAD)}"
FEED_URL="https://raw.githubusercontent.com/martinrusetski/app-archiver/main/appcast.xml"
SPARKLE_KEY="$(tr -d '[:space:]' < Resources/sparkle_public_key.txt)"

IDENTITY="${SIGNING_IDENTITY:-$(security find-identity -v -p codesigning | awk -F'"' '/Apple Development/ { print $2; exit }')}"
if [ -z "$IDENTITY" ]; then
    echo "No Apple Development certificate found. Signing ad hoc: the app runs, but the helper won't work." >&2
    IDENTITY="-"
fi

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Library/LaunchDaemons"
cp "$BIN/AppArchiverApp" "$APP/Contents/MacOS/App Archiver"
# SwiftPM records the deployment target as the SDK the app was built with. macOS gives apps built
# with an SDK before 26 the old design, so record the SDK actually used, for Liquid Glass.
SDK_VERSION="$(xcrun --sdk macosx --show-sdk-version)"
vtool -set-build-version macos 14.0 "$SDK_VERSION" -replace -output "$APP/Contents/MacOS/App Archiver" "$APP/Contents/MacOS/App Archiver"
cp "$BIN/AppArchiverHelper" "$APP/Contents/MacOS/AppArchiverHelper"
cp "$BIN/apparchiver" "$APP/Contents/MacOS/apparchiver"
# Copied into each shortcut left where an archived app was, and signed ad hoc there.
cp "$BIN/AppArchiverShortcut" "$APP/Contents/MacOS/AppArchiverShortcut"
strip -x "$APP/Contents/MacOS/AppArchiverShortcut"
cp -R "$BIN/AppArchiver_AppArchiverCore.bundle" "$APP/Contents/Resources/"

# Sparkle keeps its own developer signature. The app doesn't use the hardened runtime, so it loads
# a framework signed by another team.
mkdir -p "$APP/Contents/Frameworks"
SPARKLE="$(find .build/artifacts -type d -name Sparkle.framework -path '*macos*' | head -1)"
[ -n "$SPARKLE" ] || { echo "Sparkle.framework not found under .build/artifacts" >&2; exit 1; }
ditto "$SPARKLE" "$APP/Contents/Frameworks/Sparkle.framework"
cp LICENSE "$APP/Contents/Resources/LICENSE.txt"
cp .build/artifacts/sparkle/Sparkle/LICENSE "$APP/Contents/Resources/Sparkle-LICENSE.txt"

# Resources/AppIcon.icon is an Icon Composer document: actool turns it into Assets.car, with the
# Liquid Glass icon and its dark, clear and tinted looks, and AppIcon.icns for macOS before 26.
xcrun actool Resources/AppIcon.icon --compile "$APP/Contents/Resources" --platform macosx \
    --minimum-deployment-target 14.0 --app-icon AppIcon --output-partial-info-plist /dev/null >/dev/null

# launchd starts the helper as root when the app or the command-line tool connects.
cat > "$APP/Contents/Library/LaunchDaemons/com.martinrusetski.apparchiver.helper.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>com.martinrusetski.apparchiver.helper</string>
    <key>BundleProgram</key><string>Contents/MacOS/AppArchiverHelper</string>
    <key>MachServices</key><dict><key>com.martinrusetski.apparchiver.helper</key><true/></dict>
    <key>AssociatedBundleIdentifiers</key><array><string>com.martinrusetski.apparchiver</string></array>
</dict>
</plist>
PLIST

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>App Archiver</string>
    <key>CFBundleDisplayName</key><string>App Archiver</string>
    <key>CFBundleIdentifier</key><string>com.martinrusetski.apparchiver</string>
    <key>CFBundleExecutable</key><string>App Archiver</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundleIconName</key><string>AppIcon</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>${VERSION}</string>
    <key>CFBundleVersion</key><string>${BUILD_NUMBER}</string>
    <key>NSHumanReadableCopyright</key><string>© 2026 Martin Rusetski</string>
    <key>SUFeedURL</key><string>${FEED_URL}</string>
    <key>SUPublicEDKey</key><string>${SPARKLE_KEY}</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
    <key>NSPrincipalClass</key><string>NSApplication</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>UTExportedTypeDeclarations</key>
    <array>
        <dict>
            <key>UTTypeIdentifier</key><string>com.martinrusetski.apparchiver.archive</string>
            <key>UTTypeDescription</key><string>App Archiver archive</string>
            <key>UTTypeConformsTo</key>
            <array><string>com.apple.package</string><string>public.composite-content</string></array>
            <key>UTTypeTagSpecification</key>
            <dict><key>public.filename-extension</key><array><string>apparchive</string></array></dict>
        </dict>
    </array>
    <key>CFBundleURLTypes</key>
    <array>
        <dict>
            <key>CFBundleURLName</key><string>App Archiver shortcut</string>
            <key>CFBundleURLSchemes</key><array><string>apparchiver</string></array>
        </dict>
    </array>
    <key>CFBundleDocumentTypes</key>
    <array>
        <dict>
            <key>CFBundleTypeName</key><string>App Archiver archive</string>
            <key>CFBundleTypeRole</key><string>Viewer</string>
            <key>LSHandlerRank</key><string>Owner</string>
            <key>LSTypeIsPackage</key><true/>
            <key>LSItemContentTypes</key><array><string>com.martinrusetski.apparchiver.archive</string></array>
        </dict>
    </array>
</dict>
</plist>
PLIST

# Inside out: the helper and the tool first, each with its own identifier, then the app.
codesign --force --sign "$IDENTITY" --identifier com.martinrusetski.apparchiver.helper "$APP/Contents/MacOS/AppArchiverHelper"
codesign --force --sign "$IDENTITY" --identifier com.martinrusetski.apparchiver.cli "$APP/Contents/MacOS/apparchiver"
codesign --force --sign "$IDENTITY" --identifier com.martinrusetski.apparchiver.shortcut "$APP/Contents/MacOS/AppArchiverShortcut"
codesign --force --sign "$IDENTITY" "$APP"
ln -sf "App Archiver.app/Contents/MacOS/apparchiver" build/apparchiver
echo "Built $APP ${VERSION} (${BUILD_NUMBER}), signed by ${IDENTITY}"
echo "Command-line tool: build/apparchiver"
