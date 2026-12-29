#!/bin/bash
# Removes the app and its settings. Started by the app as administrator, with
# the number of the user at the Mac.
{
    user="${1:-$(stat -f %u /dev/console)}"
    launchctl bootout system/local.veyon-mac.helper 2>/dev/null
    # let macOS forget the two permissions
    if [ "$(sw_vers -productVersion | cut -d. -f1)" -ge 11 ]; then
        tccutil reset ScreenCapture local.veyon-mac >/dev/null 2>&1
        tccutil reset Accessibility local.veyon-mac >/dev/null 2>&1
    fi
    rm -rf /Applications/VeyonMac.app "/Library/Application Support/VeyonMac"
    rm -f /Library/LaunchDaemons/local.veyon-mac.helper.plist \
          /Library/LaunchAgents/local.veyon-mac.agent.plist /var/run/local.veyon-mac.sock
    pkgutil --forget local.veyon-mac >/dev/null 2>&1
    # last, because this ends the app that waits for this script
    (sleep 1; launchctl bootout "gui/$user/local.veyon-mac.agent") >/dev/null 2>&1 &
    exit 0
}
