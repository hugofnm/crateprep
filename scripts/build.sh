#!/bin/bash
# Compile CratePrep et crée build/CratePrep.app
# Signe avec le premier certificat « Apple Development » trouvé : macOS garde alors les autorisations d'une version à l'autre.
# CODESIGN_IDENTITY permet d'en choisir un autre, ou « - » pour une signature locale.
set -euo pipefail
cd "$(dirname "$0")/.."

swift build -c release --product CratePrep
APP=build/CratePrep.app
rm -rf "$APP" build/AppIcon.iconset
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$(swift build -c release --show-bin-path)/CratePrep" "$APP/Contents/MacOS/CratePrep"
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
    <key>CFBundleShortVersionString</key><string>1.0</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>CFBundleDevelopmentRegion</key><string>fr</string>
    <key>CFBundleLocalizations</key><array><string>fr</string></array>
    <key>LSMinimumSystemVersion</key><string>15.0</string>
    <key>LSApplicationCategoryType</key><string>public.app-category.music</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSDownloadsFolderUsageDescription</key><string>CratePrep y repère les morceaux de tes playlists.</string>
    <key>NSDocumentsFolderUsageDescription</key><string>CratePrep y cherche les morceaux de tes playlists.</string>
    <key>NSDesktopFolderUsageDescription</key><string>CratePrep y cherche les morceaux de tes playlists.</string>
    <key>NSRemovableVolumesUsageDescription</key><string>CratePrep range tes morceaux sur ta clé USB.</string>
</dict>
</plist>
PLIST
IDENTITY="${CODESIGN_IDENTITY:-$(security find-identity -v -p codesigning | awk '/"Apple Development/ { print $2; exit }')}"
if ! codesign --force --sign "${IDENTITY:--}" "$APP"; then
    echo "Certificat inutilisable, signature locale : macOS redemandera les autorisations."
    codesign --force --sign - "$APP"
fi
echo "Prêt : $APP"
