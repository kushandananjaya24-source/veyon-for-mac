# Installs the newest official Veyon on a test computer and opens a tunnel to it.
$ErrorActionPreference = 'Stop'
New-Item -ItemType Directory -Force build | Out-Null

gh release download -R veyon/veyon -p '*win64-setup.exe' -D build
$setup = Get-ChildItem build\*setup.exe | Select-Object -First 1
"Installing $($setup.Name)"
Start-Process $setup.FullName -ArgumentList '/S' -Wait
$cli = 'C:\Program Files\Veyon\veyon-cli.exe'
if (-not (Test-Path $cli)) { throw 'Veyon is not installed' }

$ErrorActionPreference = 'Continue'
& $cli config set Authentication/Method 1
& $cli authkeys import teacher/private key\private.pem
& $cli authkeys import teacher/public key\public.pem
& $cli authkeys list
& $cli service restart
Start-Sleep 8
Get-Service VeyonService | Format-Table -AutoSize | Out-String
Get-NetTCPConnection -State Listen -LocalPort 11100 -ErrorAction SilentlyContinue | Format-Table LocalAddress, LocalPort, OwningProcess | Out-String
Get-Process veyon* | Format-Table Name, Id, SessionId -AutoSize | Out-String

gh release download -R cloudflare/cloudflared -p 'cloudflared-windows-amd64.exe' -O build\cloudflared.exe
Start-Process build\cloudflared.exe -ArgumentList 'tunnel', '--no-autoupdate', '--url', 'tcp://127.0.0.1:11100' `
    -RedirectStandardError build\tunnel.log -WindowStyle Hidden
foreach ($i in 1..30) {
    Start-Sleep 1
    $match = Select-String -Path build\tunnel.log -Pattern '[a-z0-9-]+\.trycloudflare\.com' | Select-Object -First 1
    if ($match) { break }
}
$match.Matches[0].Value | Out-File build\address.txt -Encoding ascii
Get-Content build\address.txt
exit 0
