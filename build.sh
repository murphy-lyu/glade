#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
export MACOSX_DEPLOYMENT_TARGET=13.0
app="Build/Glade.app"
resources="$app/Contents/Resources"
icon_info="Build/Glade-icon-info.plist"
mkdir -p "$app/Contents/MacOS" "$resources"
xcrun --sdk macosx actool Resources/Glade.icon --compile "$resources" \
    --app-icon Glade --platform macosx --minimum-deployment-target "$MACOSX_DEPLOYMENT_TARGET" \
    --output-partial-info-plist "$icon_info" --output-format human-readable-text
cp Resources/GradleIcon.png "$resources/GradleIcon.png"
cp Resources/SF-Symbol-Names.txt "$resources/SF-Symbol-Names.txt"
for locale in en zh-Hans; do
    mkdir -p "$resources/$locale.lproj"
    cp "Resources/$locale.lproj/Localizable.strings" "$resources/$locale.lproj/Localizable.strings"
done
swiftc -swift-version 5 -O -module-cache-path "$PWD/Build/ModuleCache" Sources/*.swift -o "$app/Contents/MacOS/Glade"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleName</key><string>Glade</string>
<key>CFBundleDisplayName</key><string>Glade</string>
<key>CFBundleIdentifier</key><string>work.firstlook.glade.prototype</string>
<key>CFBundleDevelopmentRegion</key><string>en</string>
<key>CFBundleVersion</key><string>17</string>
<key>CFBundleShortVersionString</key><string>0.1.16</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleExecutable</key><string>Glade</string>
<key>LSMinimumSystemVersion</key><string>13.0</string>
<key>LSUIElement</key><true/>
</dict></plist>
PLIST
/usr/libexec/PlistBuddy -c "Merge $icon_info" "$app/Contents/Info.plist"
codesign --force --sign - "$app"
codesign --verify --strict "$app"
plutil -lint "$app/Contents/Info.plist"
