#!/bin/bash
# Takes a picture of the Mac whenever its screen has changed, until Windows is done.
set -uo pipefail

last=""
for i in $(seq 300); do
    sudo killall UserNotificationCenter 2>/dev/null  # questions of macOS that cover the screen
    screencapture -x build/screen.png
    sips -Z 700 -s format jpeg -s formatOptions 45 build/screen.png --out build/screen.jpg > /dev/null
    size=$(stat -f %z build/screen.jpg)
    # the clock alone changes only a few bytes
    if [ -z "$last" ] || [ $((size - last)) -gt 400 ] || [ $((last - size)) -gt 400 ]; then
        echo "PHOTO mac-$i-$(date +%H%M%S) $(base64 < build/screen.jpg | tr -d '\n')"
        last=$size
    fi
    if [ $((i % 5)) = 0 ] && gh run download "$GITHUB_RUN_ID" -n windows-done -D build/done 2>/dev/null; then
        break
    fi
    sleep 1
done
echo "messages of the app:"
log show --last 15m --style compact --predicate 'process == "VeyonMac" AND subsystem == ""' 2>/dev/null |
    grep -E "connected|key|refuse|tried" | tail -30
launchctl print "gui/$(id -u)/local.veyon-mac.agent" | grep -E "runs =|pid ="
