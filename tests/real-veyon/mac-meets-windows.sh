#!/bin/bash
# The Master app of this project controls the original Veyon for Windows, which
# runs at GitHub (.github/workflows/windows-for-mac.yml).
set -uo pipefail
mkdir -p key build
openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:4096 -out key/private.pem 2>/dev/null
openssl pkey -in key/private.pem -pubout -out key/public.pem
brew install --quiet cloudflared > /dev/null 2>&1

python3 -u tests/real-veyon/meeting.py > build/meeting.log 2>&1 &
# Not every new tunnel works. Take another one if its name stays unknown.
works=""
for _ in 1 2 3 4 5; do
    cloudflared tunnel --no-autoupdate --protocol http2 --url http://127.0.0.1:12300 > build/tunnel.log 2>&1 &
    tunnel=$!
    for _ in $(seq 25); do
        sleep 2
        address=$(grep -oE '[a-z0-9]+-[a-z0-9-]+\.trycloudflare\.com' build/tunnel.log | head -1 || true)
        [ -n "$address" ] && [ -n "$(dig +short @1.1.1.1 "$address")" ] && works=yes && break
    done
    [ -n "$works" ] && break
    echo "this tunnel does not work: $address"
    grep -E "ERR|WRN|Registered" build/tunnel.log | tail -4
    kill $tunnel
done
[ -n "$works" ] || exit 1
echo "MEETING POINT: $address"
echo "Start the workflow 'Windows for a Mac elsewhere' at GitHub with this address."
for _ in $(seq 240); do
    [ -s build/windows/address.txt ] && break
    sleep 3
done
[ -s build/windows/address.txt ] || { echo "Windows did not come"; cat build/meeting.log; exit 1; }

bash tests/real-veyon/mac-control.sh
failed=$?

echo "== restart Windows"
master=build/master/VeyonMacMaster.app/Contents/MacOS/VeyonMacMaster
"$master" --remote 127.0.0.1:12200 key/private.pem teacher restart wait 45 state
echo "after the restart (1: connection lost, as it should be): $?"
touch build/done
sleep 8
cat build/meeting.log
kill $(jobs -p) 2>/dev/null
exit $failed
