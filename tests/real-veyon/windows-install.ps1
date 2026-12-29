# Installs the newest official Veyon on a test computer, with the key in key\public.pem.
New-Item -ItemType Directory -Force build | Out-Null
gh release download -R veyon/veyon -p '*win64-setup.exe' -D build
$setup = Get-ChildItem build\*setup.exe | Select-Object -First 1
"Installing $($setup.Name)"
Start-Process $setup.FullName -ArgumentList '/S' -Wait
$cli = 'C:\Program Files\Veyon\veyon-cli.exe'
& $cli config set Authentication/Method 1
& $cli authkeys import teacher/public key\public.pem
& $cli service restart
Start-Sleep 8
Get-Process veyon* | Format-Table Name, SessionId | Out-String
exit 0
