# Controls the Mac with the original Veyon: its command line, its remote control
# window, and Veyon Master itself.
$cli = 'C:\Program Files\Veyon\veyon-cli.exe'
$mac = '127.0.0.1:12100'
Add-Type -AssemblyName System.Windows.Forms, System.Drawing

function Show-Screen($name) {
    $area = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
    $picture = New-Object System.Drawing.Bitmap $area.Width, $area.Height
    [System.Drawing.Graphics]::FromImage($picture).CopyFromScreen($area.Location, [System.Drawing.Point]::Empty, $area.Size)
    $width = 900
    $small = New-Object System.Drawing.Bitmap $picture, $width, ([int]($picture.Height * $width / $picture.Width))
    $stream = New-Object System.IO.MemoryStream
    $small.Save($stream, [System.Drawing.Imaging.ImageFormat]::Jpeg)
    "PHOTO $name $([Convert]::ToBase64String($stream.ToArray()))"
}

# wait for the address of the Mac
foreach ($i in 1..600) {  # Macs are sometimes rare
    gh run download $env:GITHUB_RUN_ID -n mac-address -D build\mac 2>$null
    if (Test-Path build\mac\address.txt) { break }
    if ($i % 15 -eq 0) {
        $ended = gh api "repos/$env:GH_REPO/actions/runs/$env:GITHUB_RUN_ID/jobs" --jq '.jobs[] | select(.name | startswith("Mac")) | .conclusion // empty'
        if ($ended) { "The Mac has ended without an address: $ended"; exit 1 }
    }
    Start-Sleep 4
}
$address = (Get-Content build\mac\address.txt).Trim()
"The Mac is at $address"
# do not wait until name servers know the new name
Add-Content C:\Windows\System32\drivers\etc\hosts "`r`n104.16.230.132 $address"
Start-Process build\cloudflared.exe -ArgumentList 'access', 'tcp', '--hostname', $address, '--url', $mac -WindowStyle Hidden
Start-Sleep 8

$steps = @(
    @('start', 'ScreenLock', $null, 'lock'),
    @('stop', 'ScreenLock', $null, 'unlock'),
    @('start', 'TextMessage', '{"text":"Hello from the original Veyon","title":"Test","icon":1}', 'message')
)
foreach ($step in $steps) {
    "== $($step[3])"
    if ($step[2]) { & $cli feature $step[0] $mac $step[1] $step[2] } else { & $cli feature $step[0] $mac $step[1] }
    "result: $LASTEXITCODE"
    Start-Sleep 6
}

"== remote control window of the original Veyon"
$window = Start-Process $cli -ArgumentList 'remoteaccess', 'control', $mac -PassThru
Start-Sleep 15
Show-Screen 'windows-remote-control'
Stop-Process -Id $window.Id -Force

"== Veyon Master"
& $cli networkobjects add location Lab
& $cli networkobjects add computer Mac $mac "" Lab
& $cli networkobjects list
& $cli config set Master/AutoSelectCurrentLocation true
$master = Start-Process 'C:\Program Files\Veyon\veyon-master.exe' -PassThru
Start-Sleep 20
Show-Screen 'windows-master'
Stop-Process -Id $master.Id -Force -ErrorAction SilentlyContinue
exit 0
