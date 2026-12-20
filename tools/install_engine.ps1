# Replace marin_engine.exe only, without touching the TIP registration.
#
# Why a separate script: the engine holds the dictionary, the DLL does not. When
# only the dictionary or the converter changed, re-running register.ps1 also
# restarts ctfmon AND explorer - which closes every Explorer window the user has
# open - for no reason. The DLL image is unchanged in that case, so nothing about
# the TIP needs re-registering.
#
# The adapter reconnects on its own: `ensureEngine` finds the dead pipe, spawns
# marin_engine.exe from the DLL's directory and connects. So the engine does not
# need to be restarted here beyond being stopped, and no host has to be reloaded.
#
# Run elevated:  python tools\elevate.py tools\install_engine.ps1
$ErrorActionPreference = 'Continue'

$root = 'D:\dev\MarinIME'
$installDir = 'C:\Program Files\MarinIME'
$src = Join-Path $root 'zig-out\bin\marin_engine.exe'
$dst = Join-Path $installDir 'marin_engine.exe'

if (-not (Test-Path $src)) { Write-Host 'FAIL  marin_engine.exe not built'; exit 1 }

# A running engine holds its own image; NTFS lets it be renamed but not
# overwritten, so stop it first and rename as a second line of defence.
Stop-Process -Name marin_engine -Force -ErrorAction SilentlyContinue
Start-Sleep -Milliseconds 800

if (Test-Path $dst) {
    $aside = "$dst.old-" + (Get-Date -Format 'yyyyMMdd-HHmmss')
    try { Move-Item -Path $dst -Destination $aside -Force -ErrorAction Stop }
    catch { Write-Host "WARN  could not move the running engine aside: $($_.Exception.Message)" }
}

Copy-Item -Path $src -Destination $dst -Force
if (-not (Test-Path $dst)) { Write-Host 'FAIL  copy did not land'; exit 1 }

$a = (Get-FileHash $src -Algorithm MD5).Hash
$b = (Get-FileHash $dst -Algorithm MD5).Hash
if ($a -ne $b) { Write-Host "FAIL  hash mismatch src=$a dst=$b"; exit 1 }
Write-Host "installed marin_engine.exe  $((Get-Item $dst).LastWriteTime)  md5=$b"

# Leftover images from earlier installs. A locked one survives to the next
# reboot, which is harmless.
Get-ChildItem -Path $installDir -Filter 'marin_engine.exe.old-*' -ErrorAction SilentlyContinue | ForEach-Object {
    try { Remove-Item $_.FullName -Force -ErrorAction Stop; Write-Host "removed $($_.Name)" }
    catch { Write-Host "keep $($_.Name) (in use)" }
}

$p = Get-Process marin_engine -ErrorAction SilentlyContinue
if ($p) { Write-Host 'WARN  an engine is still running; the next keystroke may reach the old image' }
else { Write-Host 'engine stopped - the next keystroke spawns the new image' }

Write-Host 'DONE'
