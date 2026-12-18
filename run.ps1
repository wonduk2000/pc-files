# Keeps server.ps1 running. server.ps1 exits by itself when it or config.json
# changes, and this loop starts the new version a moment later.
$server = Join-Path $PSScriptRoot 'server.ps1'
while ($true) {
    $p = Start-Process powershell.exe -WindowStyle Hidden -Wait -PassThru `
        -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$server`""
    Start-Sleep -Seconds 3
}
