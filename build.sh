#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
export MACOSX_DEPLOYMENT_TARGET=13.0
# Development builds remain ad hoc. Local upgrades must explicitly request a stable identity.
app="Build/Glade.app"
if [[ "${1:-}" == "--local-install" ]]; then
    app="Build/Local/Glade.app"
    identity=$(security find-identity -v -p codesigning | awk '/"Developer ID Application:/ {print $2}')
    if [[ ! "$identity" =~ ^[a-fA-F0-9]{40}$ ]]; then
        echo 'Expected exactly one valid Developer ID Application identity. No ad hoc fallback.' >&2
        exit 1
    fi
elif [[ $# != 0 ]]; then
    echo 'Usage: bash build.sh [--local-install]' >&2
    exit 1
fi
resources="$app/Contents/Resources"
icon_info="Build/Glade-icon-info.plist"
mkdir -p Build/ModuleCache "$app/Contents/MacOS" "$resources"
xcrun --sdk macosx actool "$PWD/Resources/Glade.icon" --compile "$PWD/$resources" \
    --app-icon Glade --platform macosx --minimum-deployment-target "$MACOSX_DEPLOYMENT_TARGET" \
    --output-partial-info-plist "$PWD/$icon_info" --output-format human-readable-text
cp Resources/GradleIcon.png "$resources/GradleIcon.png"
cp Resources/SF-Symbol-Names.txt "$resources/SF-Symbol-Names.txt"
for locale in en zh-Hans; do
    mkdir -p "$resources/$locale.lproj"
    cp "Resources/$locale.lproj/InfoPlist.strings" "$resources/$locale.lproj/InfoPlist.strings"
    cp "Resources/$locale.lproj/Localizable.strings" "$resources/$locale.lproj/Localizable.strings"
done
swiftc -swift-version 5 -O -module-cache-path "$(cd -P Build/ModuleCache && pwd -P)" Sources/*.swift -o "$app/Contents/MacOS/Glade"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleName</key><string>Glade</string>
<key>CFBundleDisplayName</key><string>Glade</string>
<key>CFBundleIdentifier</key><string>work.firstlook.glade.prototype</string>
<key>CFBundleDevelopmentRegion</key><string>en</string>
<key>CFBundleVersion</key><string>19</string>
<key>CFBundleShortVersionString</key><string>0.2.1</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleExecutable</key><string>Glade</string>
<key>LSMinimumSystemVersion</key><string>13.0</string>
<key>NSDownloadsFolderUsageDescription</key><string>Scan Downloads and move selected files to the Trash.</string>
<key>NSDesktopFolderUsageDescription</key><string>Scan Desktop installers and archives and move selected files to the Trash.</string>
<key>NSDocumentsFolderUsageDescription</key><string>Scan projects, duplicates, and large files in Documents and move selected items to the Trash.</string>
<key>LSUIElement</key><true/>
</dict></plist>
PLIST
/usr/libexec/PlistBuddy -c "Merge $icon_info" "$app/Contents/Info.plist"
if [[ "${1:-}" == "--local-install" ]]; then
    codesign --force --timestamp=none --sign "$identity" "$app"
else
    codesign --force --sign - "$app"
fi
codesign --verify --strict "$app"
plutil -lint "$app/Contents/Info.plist"
