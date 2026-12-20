# Install the current assets\marin.ico and reload ctfmon.
#
# Separate from register.ps1 on purpose: the full script blocks after
# "debug log dir -> ..." on this machine (the engine copy), so this does only
# the two steps needed after a DLL-only change plus an icon change.
$ErrorActionPreference = 'Continue'

$src = 'D:\dev\MarinIME\assets\marin.ico'
$dst = 'C:\Program Files\MarinIME\marin.ico'
Copy-Item -Path $src -Destination $dst -Force
Write-Host "icon -> $dst  $((Get-Item $dst).LastWriteTime)"

Stop-Process -Name ctfmon -Force -ErrorAction SilentlyContinue
Start-Sleep -Seconds 3
Stop-Process -Name explorer -Force -ErrorAction SilentlyContinue
Start-Sleep -Seconds 5

# ctfmon deletes the per-user Enable key while starting if the profile looks
# unusable, so the last write must come after the restart.
$base = 'HKCU:\SOFTWARE\Microsoft\CTF\TIP\{7A1B4C9E-2D3F-4E5A-9B6C-1D2E3F4A5B6C}\LanguageProfile\0x00000804\{9E7C4B1A-3D2F-4E5A-8B6C-1D2E3F4A5B6D}'
if (-not (Test-Path $base)) { New-Item -Path $base -Force | Out-Null }
New-ItemProperty -Path $base -Name 'Enable' -Value 1 -PropertyType DWord -Force | Out-Null
Write-Host "Enable=1 re-asserted"

$c = Get-Process ctfmon -ErrorAction SilentlyContinue
if ($c) { Write-Host "ctfmon restarted at $($c.StartTime)" } else { Write-Host 'WARN ctfmon not running' }
Write-Host 'DONE'
