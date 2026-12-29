#!/bin/bash
# Builds VeyonMac.app and the installer. Runs on macOS.
set -euo pipefail
cd "$(dirname "$0")"

VERSION="${VERSION:-1.3}"
APP="build/root/Applications/VeyonMac.app"
rm -rf build
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" build/root/Library/LaunchAgents \
         build/root/Library/LaunchDaemons build/scripts

clang -fobjc-arc -O2 -Wall -Wextra -Wno-unused-parameter -Wno-deprecated-declarations \
    $(printf -- '-arch %s ' ${ARCHS:-x86_64 arm64}) -mmacosx-version-min=10.13 \
    -framework Cocoa -framework Carbon -framework Security -framework IOKit \
    -framework SystemConfiguration -lz \
    src/main.m src/Server.m src/Desktop.m src/Protocol.m -o "$APP/Contents/MacOS/VeyonMac"

cp LICENSE packaging/uninstall.sh "$APP/Contents/Resources/"
cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key><string>local.veyon-mac</string>
    <key>CFBundleName</key><string>VeyonMac</string>
    <key>CFBundleExecutable</key><string>VeyonMac</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>$VERSION</string>
    <key>CFBundleVersion</key><string>$VERSION</string>
    <key>LSMinimumSystemVersion</key><string>10.13</string>
    <key>LSUIElement</key><true/>
    <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
EOF
codesign --force --sign - --identifier local.veyon-mac "$APP"

cat > build/root/Library/LaunchAgents/local.veyon-mac.agent.plist <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>local.veyon-mac.agent</string>
    <key>ProgramArguments</key>
    <array>
        <string>/Applications/VeyonMac.app/Contents/MacOS/VeyonMac</string>
        <string>--background</string>
    </array>
    <key>RunAtLoad</key><true/>
    <key>KeepAlive</key><true/>
    <key>ThrottleInterval</key><integer>3</integer>
    <key>ProcessType</key><string>Interactive</string>
    <key>LimitLoadToSessionType</key><string>Aqua</string>
</dict>
</plist>
EOF
cat > build/root/Library/LaunchDaemons/local.veyon-mac.helper.plist <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>local.veyon-mac.helper</string>
    <key>ProgramArguments</key>
    <array>
        <string>/Applications/VeyonMac.app/Contents/MacOS/VeyonMac</string>
        <string>--helper</string>
    </array>
    <key>RunAtLoad</key><true/>
    <key>KeepAlive</key><true/>
</dict>
</plist>
EOF
chmod 644 build/root/Library/Launch*/*.plist
plutil -lint "$APP/Contents/Info.plist" build/root/Library/Launch*/*.plist

cat > build/scripts/preinstall <<'EOF'
#!/bin/bash
# remember which version was installed, for postinstall
old=/var/db/local.veyon-mac.old
rm -f "$old"
if [ -d /Applications/VeyonMac.app ]; then
    codesign -dvvv /Applications/VeyonMac.app 2>&1 | grep '^CDHash=' > "$old"
fi
# stop an older version, including the first one that was set up in Terminal
user=$(stat -f %u /dev/console)
launchctl bootout "gui/$user/local.veyon-mac.agent" 2>/dev/null
launchctl bootout system/local.veyon-mac.helper 2>/dev/null
launchctl bootout system/local.veyon-mac 2>/dev/null
rm -f /Library/LaunchDaemons/local.veyon-mac.plist
exit 0
EOF
cat > build/scripts/postinstall <<'EOF'
#!/bin/bash
app=/Applications/VeyonMac.app
firewall=/usr/libexec/ApplicationFirewall/socketfilterfw
"$firewall" --add "$app" >/dev/null 2>&1
"$firewall" --unblockapp "$app" >/dev/null 2>&1
# The permissions belong to exactly one version of the app. After an update macOS
# would still show the old check marks, although they no longer work. Remove them,
# so that the user only has to allow the app again.
old=/var/db/local.veyon-mac.old
if [ -s "$old" ] && [ "$(sw_vers -productVersion | cut -d. -f1)" -ge 11 ] &&
   [ "$(cat "$old")" != "$(codesign -dvvv "$app" 2>&1 | grep '^CDHash=')" ]; then
    tccutil reset ScreenCapture local.veyon-mac >/dev/null 2>&1
    tccutil reset Accessibility local.veyon-mac >/dev/null 2>&1
fi
rm -f "$old"
sleep 1
launchctl bootstrap system /Library/LaunchDaemons/local.veyon-mac.helper.plist
user=$(stat -f %u /dev/console)
if [ "$user" -ge 500 ]; then
    launchctl bootstrap "gui/$user" /Library/LaunchAgents/local.veyon-mac.agent.plist
fi
exit 0
EOF
chmod 755 build/scripts/*

# keep the app in /Applications, even if another copy exists somewhere
pkgbuild --analyze --root build/root build/components.plist
plutil -replace 0.BundleIsRelocatable -bool NO build/components.plist
pkgbuild --root build/root --component-plist build/components.plist --scripts build/scripts \
    --identifier local.veyon-mac --version "$VERSION" --ownership recommended build/VeyonMac-component.pkg

cat > build/distribution.xml <<EOF
<?xml version="1.0" encoding="utf-8"?>
<installer-gui-script minSpecVersion="1">
    <title>Veyon for Mac (unofficial)</title>
    <options customize="never" require-scripts="false" hostArchitectures="x86_64,arm64"/>
    <domains enable_localSystem="true"/>
    <volume-check><allowed-os-versions><os-version min="10.13"/></allowed-os-versions></volume-check>
    <choices-outline><line choice="default"/></choices-outline>
    <choice id="default"><pkg-ref id="local.veyon-mac"/></choice>
    <pkg-ref id="local.veyon-mac" version="$VERSION">VeyonMac-component.pkg</pkg-ref>
</installer-gui-script>
EOF
productbuild --distribution build/distribution.xml --package-path build "build/Install VeyonMac.pkg"
echo "Built: build/Install VeyonMac.pkg"
