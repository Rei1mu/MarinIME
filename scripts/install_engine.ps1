# Swap in a freshly built marin_engine.exe and restart it - no registration.
#
#   .\scripts\install_engine.ps1
#
# Only the engine binary changed (the adapters came out byte-identical), so the
# COM classes, the registry and ctfmon all stay exactly as they are: there is
# nothing to re-register and no reason to restart the user's Explorer. This
# script is the engine half of scripts\register.ps1 - rename the live image
# aside, copy the new one in, stop the old process, let the logon scheduled
# task bring the new one up elevated - and nothing else.
#
# Must run elevated (python tools\elevate.py scripts\install_engine.ps1):
# %ProgramFiles%\MarinIME is not writable at Medium integrity, and the engine
# itself is an elevated process.

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$installDir = Join-Path $env:ProgramFiles 'MarinIME'
$src = Join-Path $root 'zig-out\bin\marin_engine.exe'
$dst = Join-Path $installDir 'marin_engine.exe'
$taskName = 'MarinIMEEngine'
$log = Join-Path $root 'zig-out\bin\install-engine.log'

function Write-Step([string]$msg) {
    $line = "$(Get-Date -Format 'HH:mm:ss')  $msg"
    Write-Host $line
    # The elevated runner redirects with `*>`, which buffers - so a log that
    # only goes to stdout says nothing about where the run is. Append per line.
    [System.IO.File]::AppendAllText($log, $line + [Environment]::NewLine,
        [System.Text.Encoding]::UTF8)
}

if (Test-Path $log) { Remove-Item $log -Force }
if (-not (Test-Path $src)) {
    Write-Step "FAIL  missing $src - run scripts\build.ps1 first."
    exit 1
}

Write-Step "engine: install $src -> $dst"
if (Test-Path $dst) {
    # A running process holds its own image open, so copying over it is a
    # sharing violation. Move it aside first: the copy then lands on a free
    # name and the old process keeps working off the renamed file until it is
    # stopped below. Copying *before* stopping is what makes this reliable.
    $aside = "$dst.old-" + (Get-Date -Format 'yyyyMMdd-HHmmss')
    try {
        Move-Item -Path $dst -Destination $aside -Force -ErrorAction Stop
        Write-Step "engine: old image moved aside -> $(Split-Path -Leaf $aside)"
    } catch {
        Write-Step "WARN  could not move the old image aside: $($_.Exception.Message)"
    }
}

Copy-Item -Path $src -Destination $dst -Force
$a = (Get-FileHash $dst -Algorithm SHA256).Hash
$b = (Get-FileHash $src -Algorithm SHA256).Hash
if ($a -ne $b) {
    Write-Step 'FAIL  the installed image does not match the build output.'
    exit 1
}
Write-Step "engine: installed (sha256 $($a.Substring(0, 12)))"

Write-Step 'engine: stop old process'
$old = @(Get-Process marin_engine -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Id)
Stop-Process -Name marin_engine -Force -ErrorAction SilentlyContinue
Start-Sleep -Seconds 1
Write-Step "engine: stopped (was pid $(if ($old.Count) { $old -join ', ' } else { 'none' }))"

# The engine's manifest says requireAdministrator, so the only prompt-free way
# back up is the logon task with RunLevel Highest. Without this the next
# keystroke would go through ShellExecuteW("runas") and raise a UAC dialog.
Write-Step "task: starting $taskName"
try {
    Start-ScheduledTask -TaskName $taskName -ErrorAction Stop
} catch {
    Write-Step "WARN  Start-ScheduledTask failed: $($_.Exception.Message)"
}
Start-Sleep -Seconds 3

$now = @(Get-Process marin_engine -ErrorAction SilentlyContinue)
if ($now.Count -gt 0) {
    Write-Step "OK    engine running as pid $($now[0].Id)"
} else {
    Write-Step 'FAIL  the engine did not come back up.'
    exit 1
}
