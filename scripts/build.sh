#!/bin/bash
# Builds CratePrep and creates build/CratePrep.app
# Signs with the first "Apple Development" certificate found: macOS then keeps the permissions from one version to the next.
# CODESIGN_IDENTITY selects another one, or "-" for a local signature.
set -euo pipefail
cd "$(dirname "$0")/.."

swift build -c release --product CratePrep
APP=build/CratePrep.app
rm -rf "$APP" build/AppIcon.iconset
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Frameworks"
BIN="$(swift build -c release --show-bin-path)"
cp "$BIN/CratePrep" "$APP/Contents/MacOS/CratePrep"
# Reads and writes the rekordbox library of the drive, which is encrypted.
ditto "$BIN/SQLCipher.framework" "$APP/Contents/Frameworks/SQLCipher.framework"
# Translations of the app: English and French.
for table in Localizable InfoPlist; do
    xcrun xcstringstool compile "Resources/$table.xcstrings" --output-directory "$APP/Contents/Resources"
done
swift scripts/icon.swift build/AppIcon.iconset
iconutil -c icns build/AppIcon.iconset -o "$APP/Contents/Resources/AppIcon.icns"
rm -rf build/AppIcon.iconset

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key><string>fr.hugofnm.crateprep</string>
    <key>CFBundleName</key><string>CratePrep</string>
    <key>CFBundleExecutable</key><string>CratePrep</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>1.2.3</string>
    <key>CFBundleVersion</key><string>1.2.3</string>
    <key>CFBundleDevelopmentRegion</key><string>en</string>
    <key>CFBundleLocalizations</key><array><string>en</string><string>fr</string></array>
    <key>LSMinimumSystemVersion</key><string>15.0</string>
    <key>LSApplicationCategoryType</key><string>public.app-category.music</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSDownloadsFolderUsageDescription</key><string>CratePrep looks there for the tracks of your playlists.</string>
    <key>NSDocumentsFolderUsageDescription</key><string>CratePrep looks there for the tracks of your playlists.</string>
    <key>NSDesktopFolderUsageDescription</key><string>CratePrep looks there for the tracks of your playlists.</string>
    <key>NSRemovableVolumesUsageDescription</key><string>CratePrep files your tracks on your USB drive.</string>
</dict>
</plist>
PLIST
IDENTITY="${CODESIGN_IDENTITY:-$(security find-identity -v -p codesigning | awk '/"Apple Development/ { print $2; exit }')}"
sign() { codesign --force --sign "$1" "$APP/Contents/Frameworks/SQLCipher.framework" && codesign --force --sign "$1" "$APP"; }
if ! sign "${IDENTITY:--}"; then
    echo "Certificate unusable, signing locally: macOS will ask for the permissions again."
    sign -
fi
echo "Ready: $APP"
