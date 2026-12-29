#!/bin/bash
# Builds VeyonMacMaster.app. Runs on macOS.
set -euo pipefail
cd "$(dirname "$0")"

VERSION="${VERSION:-1.0}"
APP="build/master/VeyonMacMaster.app"
rm -rf build/master
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

clang -fobjc-arc -O2 -Wall -Wextra -Wno-unused-parameter -Wno-deprecated-declarations \
    $(printf -- '-arch %s ' ${ARCHS:-x86_64 arm64}) -mmacosx-version-min=10.13 \
    -framework Cocoa -framework Carbon -framework Security -lz \
    master/*.m src/Protocol.m -o "$APP/Contents/MacOS/VeyonMacMaster"

cp LICENSE "$APP/Contents/Resources/"
cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key><string>local.veyon-mac-master</string>
    <key>CFBundleName</key><string>VeyonMacMaster</string>
    <key>CFBundleExecutable</key><string>VeyonMacMaster</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>$VERSION</string>
    <key>CFBundleVersion</key><string>$VERSION</string>
    <key>LSMinimumSystemVersion</key><string>10.13</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSHumanReadableCopyright</key><string>© 2026 Kushan Dananjaya, kushanict.com</string>
    <key>NSLocalNetworkUsageDescription</key><string>Veyon Master shows and controls the computers in your network that run Veyon.</string>
</dict>
</plist>
EOF
plutil -lint "$APP/Contents/Info.plist"
codesign --force --sign - --identifier local.veyon-mac-master "$APP"
echo "Built: $APP"
