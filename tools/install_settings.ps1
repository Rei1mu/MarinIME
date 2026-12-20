# Install just the settings window (`marin_settings.exe`).
#
# Separate from _deploy.ps1 because the settings app is never loaded by a host
# process: replacing it needs no ctfmon/explorer restart and therefore must not
# close the user's folder windows.
$ErrorActionPreference = 'Continue'

$root = 'D:\dev\MarinIME'
$installDir = 'C:\Program Files\MarinIME'
$src = "$root\zig-out\bin\marin_settings.exe"
$dst = "$installDir\marin_settings.exe"

if (-not (Test-Path $src)) { Write-Host "MISSING $src"; exit 1 }

# A running copy would block the overwrite; nothing else holds it.
Get-Process marin_settings -ErrorAction SilentlyContinue | Stop-Process -Force
Start-Sleep -Milliseconds 300

Copy-Item -Path $src -Destination $dst -Force
Write-Host "installed marin_settings.exe  $((Get-Item $dst).LastWriteTime)  $((Get-Item $dst).Length) bytes"
Write-Host 'DONE'
