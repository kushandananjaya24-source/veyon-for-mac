#!/bin/bash
# Installs the app on a test Mac, allows it everything, and opens a tunnel to it.
set -euo pipefail

bash build.sh > /dev/null
sudo installer -pkg "build/Install VeyonMac.pkg" -target / > /dev/null

python3 - <<'EOF'
import plistlib
with open("key/public.pem") as key, open("build/settings.plist", "wb") as file:
    plistlib.dump({"publicKey": key.read(), "masters": []}, file)
EOF
settings="/Library/Application Support/VeyonMac"
sudo mkdir -p "$settings"
sudo install -o root -g wheel -m 644 build/settings.plist "$settings/settings.plist"

# stands in for the two clicks in System Settings; works only on test machines
for service in kTCCServiceScreenCapture kTCCServiceAccessibility; do
    sudo sqlite3 "/Library/Application Support/com.apple.TCC/TCC.db" "INSERT OR REPLACE INTO access
        (service, client, client_type, auth_value, auth_reason, auth_version, indirect_object_identifier, flags)
        VALUES ('$service', 'local.veyon-mac', 0, 2, 4, 1, 'UNUSED', 0)"
done
launchctl kickstart -k "gui/$(id -u)/local.veyon-mac.agent"

brew install --quiet cloudflared
nohup cloudflared tunnel --no-autoupdate --url tcp://127.0.0.1:11100 > build/tunnel.log 2>&1 &
for _ in $(seq 30); do
    address=$(grep -oE '[a-z0-9-]+\.trycloudflare\.com' build/tunnel.log | head -1 || true)
    [ -n "$address" ] && break
    sleep 1
done
echo "$address" > build/address.txt
cat build/address.txt
nc -z 127.0.0.1 11100 && echo "the app answers"
