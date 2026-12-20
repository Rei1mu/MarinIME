# Remove the MarinIME TSF registration.
#
#   .\scripts\unregister.ps1        (run from an elevated PowerShell)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot

# register.ps1 installs a copy under %ProgramFiles%\MarinIME and registers that
# one, so unregister has to take it out again - otherwise a stale DLL stays on
# disk with its InprocServer32 still pointing at it.
$installDir  = Join-Path $env:ProgramFiles 'MarinIME'
$installedDll = Join-Path $installDir 'marin_tsf.dll'

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    Write-Error 'Run this script from an elevated PowerShell (Administrator).'
    exit 1
}

if (Test-Path $installedDll) {
    & "$env:SystemRoot\System32\regsvr32.exe" /u /s $installedDll
}
$buildDll = Join-Path $root 'zig-out\bin\marin_tsf.dll'
if (Test-Path $buildDll) {
    & "$env:SystemRoot\System32\regsvr32.exe" /u /s $buildDll
}

# register.ps1 creates a logon task that starts the elevated engine without a
# UAC prompt. Leaving it behind would keep spawning an engine for an IME that
# is no longer registered, so it goes with everything else.
$taskName = 'MarinIMEEngine'
if (Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue) {
    Unregister-ScheduledTask -TaskName $taskName -Confirm:$false
    Write-Host "removed logon task -> $taskName"
}

Stop-Process -Name marin_engine -Force -ErrorAction SilentlyContinue
Stop-Process -Name ctfmon -Force -ErrorAction SilentlyContinue
Start-Sleep -Seconds 2
Write-Host 'Unregistered. MarinIME is gone from Win+Space after ctfmon restarts.'
