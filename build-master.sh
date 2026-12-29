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

# the installer: puts the app into Applications and opens it
mkdir -p build/master/root/Applications build/master/scripts
ditto "$APP" build/master/root/Applications/VeyonMacMaster.app
cat > build/master/scripts/postinstall <<'EOF'
#!/bin/bash
user=$(stat -f %u /dev/console)
if [ "$user" -ge 500 ]; then
    launchctl asuser "$user" sudo -u "#$user" open /Applications/VeyonMacMaster.app
fi
exit 0
EOF
chmod 755 build/master/scripts/postinstall
pkgbuild --analyze --root build/master/root build/master/components.plist
plutil -replace 0.BundleIsRelocatable -bool NO build/master/components.plist
pkgbuild --root build/master/root --component-plist build/master/components.plist --scripts build/master/scripts \
    --identifier local.veyon-mac-master --version "$VERSION" --ownership recommended build/master/component.pkg
cat > build/master/distribution.xml <<EOF
<?xml version="1.0" encoding="utf-8"?>
<installer-gui-script minSpecVersion="1">
    <title>Veyon Master for Mac (unofficial)</title>
    <options customize="never" require-scripts="false" hostArchitectures="x86_64,arm64"/>
    <domains enable_localSystem="true"/>
    <volume-check><allowed-os-versions><os-version min="10.13"/></allowed-os-versions></volume-check>
    <choices-outline><line choice="default"/></choices-outline>
    <choice id="default"><pkg-ref id="local.veyon-mac-master"/></choice>
    <pkg-ref id="local.veyon-mac-master" version="$VERSION">component.pkg</pkg-ref>
</installer-gui-script>
EOF
productbuild --distribution build/master/distribution.xml --package-path build/master \
    "build/Install VeyonMacMaster.pkg"
echo "Built: build/Install VeyonMacMaster.pkg"
