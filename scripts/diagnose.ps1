# One-shot state dump for "I switched to MarinIME and nothing happened".
#
#   powershell -ExecutionPolicy Bypass -File D:\dev\MarinIME\scripts\diagnose.ps1
#
# Answers, in order, the three questions that actually narrow the problem:
#   1. Is marin_tsf.dll loaded anywhere?  -> no  means CTF never created the TIP
#   2. What did the DLL log?              -> says where it stopped
#   3. Is the profile still registered?   -> catches a half-broken registration
#
# Needs no administrator rights.

$ErrorActionPreference = 'SilentlyContinue'
$root = Split-Path -Parent $PSScriptRoot
$bin  = Join-Path $root 'zig-out\bin'
$log  = Join-Path $bin 'marin_debug.log'
$clsid   = '{7A1B4C9E-2D3F-4E5A-9B6C-1D2E3F4A5B6C}'
$profile = '{9E7C4B1A-3D2F-4E5A-8B6C-1D2E3F4A5B6D}'

Write-Host ''
Write-Host '=== 1. is the TIP loaded in any process? ===' -ForegroundColor Cyan
$loaded = Get-Process | Where-Object {
    $_.Modules | Where-Object { $_.ModuleName -like 'marin_tsf*' }
}
if ($loaded) {
    $loaded | ForEach-Object { Write-Host "  LOADED in $($_.ProcessName) (pid $($_.Id))" -ForegroundColor Green }
} else {
    Write-Host '  NOT loaded anywhere.' -ForegroundColor Yellow
    Write-Host '  -> CTF never instantiated the TIP. Typing cannot produce candidates'
    Write-Host '     until an app actually creates it (see step 3).'
}

Write-Host ''
Write-Host '=== 2. DLL log ===' -ForegroundColor Cyan
# The DLL logs next to whichever copy got loaded. register.ps1 installs to
# %ProgramFiles%\MarinIME, so check that first and the build dir as a fallback -
# reading only one of them is how "the log is empty" gets misread.
# The DLL logs to %LOCALAPPDATA%\MarinIME (the installed copy lives under
# C:\Program Files where unprivileged host processes cannot write). The old
# next-to-the-DLL location is kept only as a fallback.
$logs = @(
    (Join-Path $env:LOCALAPPDATA 'MarinIME\marin_debug.log')
    (Join-Path $env:ProgramFiles 'MarinIME\marin_debug.log')
    (Join-Path $bin 'marin_debug.log')
) | Select-Object -Unique
$sawLog = $false
foreach ($l in $logs) {
    if (Test-Path $l) {
        $sawLog = $true
        Write-Host "  $l  ($((Get-Item $l).Length) bytes, $((Get-Item $l).LastWriteTime))"
        Get-Content $l -Tail 40 | ForEach-Object { "    $_" }
    }
}
if (-not $sawLog) {
    Write-Host '  (no log in either location - the DLL has not been entered in any process)' -ForegroundColor Yellow
}

Write-Host ''
Write-Host '=== 3. registration state ===' -ForegroundColor Cyan
$cls = "HKLM:\SOFTWARE\Classes\CLSID\$clsid\InprocServer32"
if (Test-Path $cls) {
    $v = Get-ItemProperty $cls
    Write-Host "  InprocServer32 = $($v.'(default)')  [$($v.ThreadingModel)]"
    if (-not (Test-Path $v.'(default)')) { Write-Host '  !! the DLL path in the registry does not exist' -ForegroundColor Red }
} else {
    Write-Host '  !! HKLM InprocServer32 MISSING - run scripts\register.ps1 as admin' -ForegroundColor Red
}

$prof = "HKLM:\SOFTWARE\Microsoft\CTF\TIP\$clsid\LanguageProfile\0x00000804\$profile"
if (Test-Path $prof) {
    $p = Get-ItemProperty $prof
    Write-Host "  HKLM profile: Description='$($p.Description)' Enable=$($p.Enable) IconFile=$($p.IconFile)"
} else {
    Write-Host '  !! HKLM language profile MISSING' -ForegroundColor Red
}

$userProf = "HKCU:\SOFTWARE\Microsoft\CTF\TIP\$clsid\LanguageProfile\0x00000804\$profile"
if (Test-Path $userProf) {
    Write-Host "  HKCU per-user Enable = $((Get-ItemProperty $userProf).Enable)"
} else {
    Write-Host '  !! HKCU per-user profile MISSING (CTF will not enable the TIP)' -ForegroundColor Red
}

$list = Get-ItemProperty 'HKCU:\Control Panel\International\User Profile\zh-Hans-CN'
$key = "0804:$clsid$profile"
if ($list.PSObject.Properties.Name -contains $key) {
    Write-Host '  user input list: present'
} else {
    Write-Host '  !! user input list: MISSING (the switcher will not offer it)' -ForegroundColor Red
}

Write-Host ''
Write-Host '=== 4. recent input/TSF errors (last 30 min) ===' -ForegroundColor Cyan
$since = (Get-Date).AddMinutes(-30)
$ev = Get-WinEvent -FilterHashtable @{LogName='Application'; Level=1,2; StartTime=$since} -MaxEvents 10
if ($ev) {
    $ev | ForEach-Object { "  $($_.TimeCreated)  $($_.ProviderName)  $((($_.Message -split "`n")[0]))" }
} else {
    Write-Host '  (none)'
}

Write-Host ''
Write-Host 'ctfmon:' -ForegroundColor Cyan
Get-Process ctfmon | Select-Object Id, StartTime | Format-Table -AutoSize | Out-String | ForEach-Object { "  $_" }
