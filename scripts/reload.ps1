# Force CTF to reload marin_tsf.dll after a rebuild.
#
#   .\scripts\reload.ps1
#
# ctfmon.exe is *not* a protected process: a plain Stop-Process by the logged-on
# user is enough (verified 2026-10-21 - the earlier "access denied" came from a
# sandboxed shell, not from Windows). Windows restarts ctfmon immediately and
# the new DLL is loaded on the next activation, so no elevation is needed.
#
# If Stop-Process is refused anyway, the script falls back to taskkill and then
# to TerminateProcess, and finally explains what to do by hand.

$ErrorActionPreference = 'Continue'

$before = (Get-Process ctfmon -ErrorAction SilentlyContinue).StartTime

Stop-Process -Name ctfmon -Force -ErrorAction SilentlyContinue
if ((Get-Process ctfmon -ErrorAction SilentlyContinue).StartTime -eq $before) {
    & "$env:SystemRoot\System32\taskkill.exe" /F /IM ctfmon.exe 2>&1 | Out-Null
}

if ((Get-Process ctfmon -ErrorAction SilentlyContinue).StartTime -eq $before) {
    Write-Host 'taskkill refused; trying TerminateProcess via .NET' -ForegroundColor Yellow
    foreach ($p in Get-Process ctfmon -ErrorAction SilentlyContinue) {
        try { $p.Kill() } catch { Write-Host "  Kill() failed: $($_.Exception.Message)" -ForegroundColor Red }
    }
}

Start-Sleep -Seconds 2
$after = (Get-Process ctfmon -ErrorAction SilentlyContinue).StartTime

Write-Host "ctfmon restarted: $before -> $after"
if ($after -and $before -ne $after) {
    Write-Host 'OK    new image will be loaded on the next activation' -ForegroundColor Green
} else {
    Write-Host 'FAIL  ctfmon did not restart; end ctfmon.exe in Task Manager (it restarts itself)' -ForegroundColor Red
    exit 1
}

# ctfmon re-reads every profile as it starts, and if it finds the profile
# unusable it deletes the per-user Enable key - the state in which the IME is
# listed and switchable but the TIP is never instantiated (2026-10-22 root
# cause). Re-assert the key after every reload so a reload can never silently
# cost the user their keyboard again. HKCU writes need no elevation.
$clsid   = '{7A1B4C9E-2D3F-4E5A-9B6C-1D2E3F4A5B6C}'
$profile = '{9E7C4B1A-3D2F-4E5A-8B6C-1D2E3F4A5B6D}'
$ctfBase = "HKCU:\SOFTWARE\Microsoft\CTF\TIP\$clsid\LanguageProfile\0x00000804"
try {
    if (-not (Test-Path "$ctfBase\$profile")) { New-Item -Path "$ctfBase\$profile" -Force | Out-Null }
    New-ItemProperty -Path "$ctfBase\$profile" -Name 'Enable' -Value 1 -PropertyType DWord -Force | Out-Null
    Write-Host 'OK    per-user CTF profile re-asserted (Enable=1) after the reload' -ForegroundColor Green
} catch {
    Write-Host "WARN  could not re-assert the per-user Enable key: $($_.Exception.Message)" -ForegroundColor Yellow
}
