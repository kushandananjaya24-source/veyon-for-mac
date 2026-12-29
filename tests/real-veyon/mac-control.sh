#!/bin/bash
# Controls the original Veyon on Windows with the Master app of this project.
set -uo pipefail

bash build-master.sh > /dev/null || exit 1
master=build/master/VeyonMacMaster.app/Contents/MacOS/VeyonMacMaster
for _ in $(seq 60); do
    [ -s build/windows/address.txt ] && break  # from meeting.py
    gh run download "$GITHUB_RUN_ID" -n windows-address -D build/windows 2>/dev/null && break
    sleep 3
done
address=$(tr -d '\r\n' < build/windows/address.txt)
echo "Windows is at $address"
# A new address is not known everywhere at once. Ask a name server directly, because
# this Mac would remember a failed answer for a while.
for _ in $(seq 40); do
    if [ -n "$(dig +short @1.1.1.1 "$address")" ]; then
        sudo -n dscacheutil -flushcache
        sudo -n killall -HUP mDNSResponder
        sleep 1
        python3 -c "import socket, sys; socket.getaddrinfo(sys.argv[1], 443)" "$address" 2>/dev/null &&
            echo "its address is known" && break
    fi
    sleep 5
done
nohup cloudflared access tcp --hostname "$address" --url 127.0.0.1:12200 > build/access.log 2>&1 &
sleep 6

photo() {
    sips -Z 900 -s format jpeg -s formatOptions 45 "$1" --out build/photo.jpg > /dev/null
    echo "PHOTO $2 $(base64 < build/photo.jpg | tr -d '\n')"
}
remote() { "$master" --remote 127.0.0.1:12200 key/private.pem teacher "$@"; }

failed=0
echo "== picture"
remote wait 2 state picture build/1.png || failed=1
photo build/1.png master-sees-windows

echo "== keyboard: open Notepad and write"
remote key ffeb wait 2 type notepad wait 2 key ff0d wait 5 type "Hello Windows, this is the Mac! 123 @ (ok)" \
    wait 2 state picture build/2.png || failed=1
photo build/2.png master-typed

echo "== lock and unlock"
remote lock wait 5 state picture build/3.png unlock wait 5 state picture build/4.png || failed=1
photo build/3.png master-locked
photo build/4.png master-unlocked

echo "== message"
remote message "Hello from the Mac: 5 < 6 & more" wait 4 picture build/5.png || failed=1
photo build/5.png master-message

echo "== the window of the Master app"
mkdir -p build/teacher build/store
cp key/private.pem build/teacher/key
"$master" --protect build/teacher secret build/store
python3 - <<'EOF'
import plistlib
with open("build/store/computers.plist", "wb") as file:
    plistlib.dump([{"name": "Windows PC", "address": "127.0.0.1:12200"},
                   {"name": "This Mac", "address": "127.0.0.1"}], file)
EOF
"$master" --test "$PWD/build/store" secret &
sleep 20
photo build/store/main.png master-window-main
photo build/store/control.png master-window-control
pkill VeyonMacMaster
tail -3 build/access.log
exit $failed
