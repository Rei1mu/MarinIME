# Deploy the freshly built DLLs + icon and reload ctfmon.
#
# Replaces `register.ps1` for the common case (code or icon changed, profile
# already registered). register.ps1 blocks after "debug log dir -> ..." on this
# machine while copying the engine, which leaves the DLL installed but ctfmon
# never reloaded — the worst of both worlds. This script touches only what a
# rebuild needs.
$ErrorActionPreference = 'Continue'

$root = 'D:\dev\MarinIME'
$installDir = 'C:\Program Files\MarinIME'

function Install-One($src, $dst) {
    if (-not (Test-Path $src)) { Write-Host "MISSING $src"; return }
    if (Test-Path $dst) {
        # A host may hold the image open. NTFS lets an open file be renamed, so
        # move it aside and leave the stale copy for the next reboot.
        $old = "$dst.old-" + (Get-Date -Format 'yyyyMMdd-HHmmss')
        try { [System.IO.File]::Move($dst, $old) } catch { Write-Host "WARN rename failed: $_" }
    }
    Copy-Item -Path $src -Destination $dst -Force
    Write-Host "installed $(Split-Path $dst -Leaf)  $((Get-Item $dst).LastWriteTime)"
}

Install-One "$root\zig-out\bin\marin_tsf.dll" "$installDir\marin_tsf.dll"
Install-One "$root\zig-out\bin\marin_tsf_x86.dll" "$installDir\marin_tsf_x86.dll"
# The settings window. Installed next to the IME so it can be double-clicked
# from the same folder (and pinned to the Start menu / desktop by the user).
Install-One "$root\zig-out\bin\marin_settings.exe" "$installDir\marin_settings.exe"
Copy-Item -Path "$root\assets\marin.ico" -Destination "$installDir\marin.ico" -Force
Write-Host "icon  $((Get-Item "$installDir\marin.ico").LastWriteTime)"

# Every deploy renames the previous image aside, so the folder grows by two
# multi-megabyte files per build. Sweep them; a host that still maps one of
# them only makes the delete fail, which is ignored.
Get-ChildItem -Path $installDir -Filter 'marin_tsf*.old-*' -ErrorAction SilentlyContinue | ForEach-Object {
    try { Remove-Item $_.FullName -Force -ErrorAction Stop } catch { Write-Host "keep $($_.Name) (in use)" }
}

# Re-run DllRegisterServer so the profile values (IconFile in particular) match
# the build we just installed. Without this, an IconFile change in the code
# never reaches the registry.
& "$env:SystemRoot\System32\regsvr32.exe" /s "$installDir\marin_tsf.dll"
Write-Host "regsvr32 x64 exit=$LASTEXITCODE"
if (Test-Path "$env:SystemRoot\SysWOW64\regsvr32.exe") {
    & "$env:SystemRoot\SysWOW64\regsvr32.exe" /s "$installDir\marin_tsf_x86.dll"
    Write-Host "regsvr32 x86 exit=$LASTEXITCODE"
}

Stop-Process -Name ctfmon -Force -ErrorAction SilentlyContinue
Start-Sleep -Seconds 3
Stop-Process -Name explorer -Force -ErrorAction SilentlyContinue
Start-Sleep -Seconds 5

# ctfmon drops the per-user Enable key while starting when the profile looks
# unusable, so this write must be the last one.
$base = 'HKCU:\SOFTWARE\Microsoft\CTF\TIP\{7A1B4C9E-2D3F-4E5A-9B6C-1D2E3F4A5B6C}\LanguageProfile\0x00000804\{9E7C4B1A-3D2F-4E5A-8B6C-1D2E3F4A5B6D}'
if (-not (Test-Path $base)) { New-Item -Path $base -Force | Out-Null }
New-ItemProperty -Path $base -Name 'Enable' -Value 1 -PropertyType DWord -Force | Out-Null
Write-Host 'Enable=1 re-asserted'

$c = Get-Process ctfmon -ErrorAction SilentlyContinue
if ($c) { Write-Host "ctfmon restarted at $($c.StartTime)" } else { Write-Host 'WARN ctfmon not running' }
Write-Host 'DONE'
