#!/bin/bash
# The Master app of this project controls the original Veyon for Windows, which runs
# at GitHub. Start .github/workflows/windows-for-mac.yml first and wait until it
# says READY.
set -uo pipefail
mkdir -p key build/windows
openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:4096 -out key/private.pem 2>/dev/null
openssl pkey -in key/private.pem -pubout -out key/public.pem

# Windows has written its addresses to the newest commit
repository=$(git remote get-url origin | sed -E 's|.*github\.com[/:]||; s|\.git$||')
read -r meeting veyon < <(curl -s "https://api.github.com/repos/$repository/commits/$(git rev-parse HEAD)/statuses" |
    python3 -c 'import json, sys
print(next((s["description"] for s in json.load(sys.stdin) if s["context"] == "windows-for-mac"), ""))')
echo "meeting point ${meeting:-unknown}, Veyon ${veyon:-unknown}"
[ -n "${veyon:-}" ] || exit 1
echo "104.16.230.132 $meeting" | sudo -n tee -a /etc/hosts > /dev/null
echo "$veyon" > build/windows/address.txt

for _ in $(seq 20); do
    curl -s -f -m 10 --data-binary @key/public.pem "https://$meeting/public.pem" && break
    sleep 3
done
brew install --quiet cloudflared > /dev/null 2>&1
for _ in $(seq 60); do
    curl -s -f -m 10 "https://$meeting/ready" > build/ready && break
    sleep 2
done
[ -s build/ready ] || { echo "Windows is not ready"; exit 1; }
echo "Windows has the key"

bash tests/real-veyon/mac-control.sh
failed=$?

echo "== restart Windows"
master=build/master/VeyonMacMaster.app/Contents/MacOS/VeyonMacMaster
"$master" --remote 127.0.0.1:12200 key/private.pem teacher restart wait 4 > build/restart.txt 2>&1 &
note=""
for _ in $(seq 25); do
    note=$(curl -s -f -m 5 "https://$meeting/note") && break
    sleep 1
done
cat build/restart.txt
echo "Windows says about it: ${note:-nothing}"
sleep 30
echo "is Windows still there? $(curl -s -m 8 -o /dev/null -w '%{http_code}' "https://$meeting/hello") (200 means yes)"
curl -s -m 8 -d "" "https://$meeting/done" > /dev/null
exit $failed