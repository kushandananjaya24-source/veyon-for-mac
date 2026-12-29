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
# Not every new tunnel works. Take another one if its name stays unknown.
$address = $null
foreach ($try in 1..5) {
    $log = "build\tunnel$try.log"
    $tunnel = Start-Process build\cloudflared.exe -PassThru -WindowStyle Hidden -RedirectStandardError $log `
        -ArgumentList 'tunnel', '--no-autoupdate', '--protocol', 'http2', '--url', 'tcp://127.0.0.1:11100'
    foreach ($i in 1..25) {
        Start-Sleep 2
        $match = Select-String -Path $log -Pattern '[a-z0-9]+-[a-z0-9-]+\.trycloudflare\.com' | Select-Object -First 1
        if (-not $match) { continue }
        $name = $match.Matches[0].Value
        if (Resolve-DnsName $name -Server 1.1.1.1 -DnsOnly -ErrorAction SilentlyContinue) { $address = $name; break }
    }
    if ($address) { break }
    "this tunnel does not work: $name"
    Get-Content $log -Tail 4
    Stop-Process -Id $tunnel.Id -Force
}
if (-not $address) { exit 1 }
$address | Out-File build\address.txt -Encoding ascii
Get-Content build\address.txt
exit 0
