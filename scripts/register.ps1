# Register marin_tsf.dll as a TSF keyboard input processor, then reload ctfmon.
#
#   powershell -ExecutionPolicy Bypass -File D:\dev\MarinIME\scripts\register.ps1
#   (must be an elevated PowerShell - Administrator)
#
# What it does:
#   1. Installs the DLL to %ProgramFiles%\MarinIME\ and registers THAT copy.
#      Pointing InprocServer32 at the build directory is the single reason this
#      IME was selectable but never instantiated - see the block below.
#   2. regsvr32 /s  -> DllRegisterServer writes HKCR\CLSID, the language
#      profile (zh-CN only), the GUID_TFCAT_TIP_KEYBOARD category, and the
#      per-user input-method list entry (what Win+Space enumerates).
#   2. Re-asserts the HKLM language profile and the HKCU list entry, because
#      the COM path can fail silently and an IME that is registered but not in
#      the user's list is simply invisible.
#   3. Removes the legacy profile left by the first broken build (its profile
#      GUID was the CLSID itself) - only after the new entry exists, so the IME
#      never disappears from Win+Space in between.
#   4. Restarts ctfmon so CTF re-enumerates profiles and reloads the DLL.
#   5. Prints what actually landed in the registry.
#
# Running this is enough after a rebuild: step 4 doubles as the reload.

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$dll = Join-Path $root 'zig-out\bin\marin_tsf.dll'

$clsid = '{7A1B4C9E-2D3F-4E5A-9B6C-1D2E3F4A5B6C}'
$profile = '{9E7C4B1A-3D2F-4E5A-8B6C-1D2E3F4A5B6D}'
$keyboardCat = '{34745C63-B2F0-4784-8B67-5E12C8701A31}'

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    Write-Host 'FAIL  not elevated. Open PowerShell as Administrator and rerun.' -ForegroundColor Red
    exit 1
}
if (-not (Test-Path $dll)) {
    Write-Host "FAIL  missing $dll - run scripts\build.ps1 first." -ForegroundColor Red
    exit 1
}

# ---------------------------------------------------------------------------
# Install the DLL to a location every process can read, and register THAT.
#
# This is the part that took the longest to find, and it is what the working
# open-source TSF IME does: Rime Weasel copies its TSF DLL out of the install
# tree to a fixed system-wide path before calling regsvr32, and its
# InprocServer32 points at the copy:
#
#     std::wstring params = L" \"" + tsf_path + L"\"";   // sysPath + "\\weasel.dll"
#     regsvr32.exe /s <that copy>
#
# MarinIME used to point InprocServer32 straight at
# D:\dev\MarinIME\zig-out\bin\marin_tsf.dll. Every registry check passed and
# marin_debug.log never gained a single line, i.e. no process ever loaded it.
# A packaged app (Win11 Notepad is
# Microsoft.WindowsNotepad, a Store package) cannot load an in-proc server out
# of D:\dev at all, so switching to the IME there silently degrades to plain
# English letters - "selected, but no candidates".
#
# %ProgramFiles%\MarinIME is readable by every process including AppContainers,
# keeps System32 clean, and is what the commercial Chinese IMEs use.
# ---------------------------------------------------------------------------
$installDir = Join-Path $env:ProgramFiles 'MarinIME'
$installedDll = Join-Path $installDir 'marin_tsf.dll'
$installedDll86 = Join-Path $installDir 'marin_tsf_x86.dll'

# ---------------------------------------------------------------------------
# Progress log that cannot lie.
#
# The runner redirects this script's output into register.log, and PowerShell's
# file redirection buffers: a run that was killed mid-way showed a log that
# stopped after "debug log dir", which looked exactly like a hang at that line
# and cost a whole debugging cycle. AppendAllText opens and closes the file per
# call, so a step line written here is on disk before the next statement runs -
# if the process dies, the last line names the statement it died in.
#
# Deliberately a separate file from register.log: the redirected output still
# carries the human-readable verification section.
# ---------------------------------------------------------------------------
$stepLog = Join-Path $root 'zig-out\bin\install-steps.log'
function Write-Step {
    param([string]$Message)
    $line = '{0}  {1}{2}' -f (Get-Date -Format 'HH:mm:ss.fff'), $Message, [Environment]::NewLine
    try { [System.IO.File]::AppendAllText($stepLog, $line, [System.Text.Encoding]::UTF8) } catch { }
}
Remove-Item $stepLog -ErrorAction SilentlyContinue
Write-Step "start pid=$PID elevated=$(([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator))"

# ---------------------------------------------------------------------------
# Installing over a LOADED in-proc COM server.
#
# Any host that has already instantiated the TIP keeps the DLL image open:
# measured on this machine - msedge, msedgewebview2, SearchHost and three
# explorer instances all hold marin_tsf.dll. Copy-Item -Force then fails with
# "the file is being used by another process" and the whole registration aborts
# before it writes a single registry key (2026-10-22 09:00, first attempt).
#
# NTFS *can* rename an open file, so: move the old image aside, copy the new one
# into place, delete the leftovers at the end of the run. The processes still
# holding the old image keep working off the renamed file (they are stale anyway
# and get the new image at their next start); every new process loads the new
# one. This is what real installers do - no reboot, no killing the user's
# browser.
# ---------------------------------------------------------------------------
function Install-TipDll {
    param([string]$Src, [string]$Dst, [string]$Label)
    if (-not (Test-Path $Src)) {
        Write-Host "FAIL  missing $Src - run scripts\build.ps1 first." -ForegroundColor Red
        exit 1
    }
    if (-not (Test-Path $Dst)) {
        New-Item -Path (Split-Path -Parent $Dst) -ItemType Directory -Force | Out-Null
        Copy-Item -Path $Src -Destination $Dst -Force
        Write-Host "installed $Label -> $Dst"
        return
    }
    try {
        Copy-Item -Path $Src -Destination $Dst -Force -ErrorAction Stop
        Write-Host "installed $Label -> $Dst"
        return
    } catch {
        # Locked by a host that loaded it. Rename aside and retry.
        $aside = "$Dst.old-" + (Get-Date -Format 'yyyyMMdd-HHmmss')
        try {
            Move-Item -Path $Dst -Destination $aside -Force -ErrorAction Stop
        } catch {
            Write-Host "FAIL  $Label is locked and could not be moved aside : $($_.Exception.Message)" -ForegroundColor Red
            Write-Host '      Processes holding it (check with tools\diag_who_loads_what.py):' -ForegroundColor Yellow
            exit 1
        }
        Copy-Item -Path $Src -Destination $Dst -Force -ErrorAction Stop
        Write-Host "replaced $Label -> $Dst"
        Write-Host "      old image moved aside -> $aside (deleted at the end of this run)"
    }
}

try {
    Install-TipDll -Src $dll -Dst $installedDll -Label 'TIP'
} catch {
    Write-Host "FAIL  could not install to $installDir : $($_.Exception.Message)" -ForegroundColor Red
    exit 1
}
Write-Step 'dll: TIP installed'

# The 32-bit adapter (marin_tsf_x86.dll). A 64-bit TIP never loads into a
# 32-bit host: 32-bit processes resolve HKCR through Wow6432Node, and our CLSID
# is absent there, so WorkBuddy can list MarinIME but can never create it -
# "switchable but no Chinese, no candidates". The DLL is useless without the
# 32-bit COM registration written further down. It carries no dictionaries of
# its own: it talks to the same x64 marin_engine.exe over the named pipe
# (src/protocol.zig), so one language stack serves both bitnesses.
$dll86 = Join-Path $root 'zig-out\bin\marin_tsf_x86.dll'
if (-not (Test-Path $dll86)) {
    Write-Host "FAIL  missing $dll86 - run scripts\build.ps1 first." -ForegroundColor Red
    exit 1
}
try {
    Install-TipDll -Src $dll86 -Dst $installedDll86 -Label 'x86 adapter'
} catch {
    Write-Host "FAIL  could not install the x86 adapter : $($_.Exception.Message)" -ForegroundColor Red
    exit 1
}
Write-Step 'dll: x86 installed'
# The DLL logs next to whatever copy is loaded, gated by a marker file. Ship the
# marker so the installed copy logs too, otherwise the log moves to a directory
# where nobody will look. The LOG ITSELF is not next to the DLL: a normal host
# process (VS Code, Explorer) runs unprivileged and cannot write under
# C:\Program Files, so src/log.zig sends the log to
# %LOCALAPPDATA%\MarinIME\marin_debug.log instead. Both markers are optional;
# either one turns logging on.
$marker = Join-Path $env:ProgramFiles 'MarinIME\marin_debug.on'
if (Test-Path (Join-Path $root 'zig-out\bin\marin_debug.on')) {
    Copy-Item -Path (Join-Path $root 'zig-out\bin\marin_debug.on') -Destination $marker -Force
    Write-Host "installed debug marker -> $marker  (log: $env:LOCALAPPDATA\MarinIME\marin_debug.log)"
}
$localDir = Join-Path $env:LOCALAPPDATA 'MarinIME'
if (-not (Test-Path $localDir)) { New-Item -Path $localDir -ItemType Directory -Force | Out-Null }
Write-Host "debug log dir -> $localDir"

# The adapter spawns marin_engine.exe from THIS DLL's directory (tsf.zig
# spawnEngine uses modulePathOf of the loaded DLL). Installing the DLL without
# the engine means "connect failed, spawning" -> "spawn FAILED" -> letters
# typed with no candidates at all. Always refresh both together.
#
# Same rename-aside dance as the DLL, and for the same reason: a running engine
# holds its own image open, so copying over it is a sharing violation. Moving
# the image aside first means the copy lands on a free name, and the old
# process keeps running off the renamed file until it is stopped a few lines
# later. Copying *before* stopping is what makes this reliable - doing it the
# other way round left two runs stalled right after this point.
$engineDst = Join-Path $installDir 'marin_engine.exe'
$engineSrc = Join-Path $root 'zig-out\bin\marin_engine.exe'
if (-not (Test-Path $engineSrc)) {
    Write-Host 'FAIL  marin_engine.exe missing - run scripts\build.ps1 first.' -ForegroundColor Red
    exit 1
}
Write-Step 'engine: rename aside'
$engineAside = $null
if (Test-Path $engineDst) {
    $engineAside = "$engineDst.old-" + (Get-Date -Format 'yyyyMMdd-HHmmss')
    try {
        Move-Item -Path $engineDst -Destination $engineAside -Force -ErrorAction Stop
    } catch {
        Write-Step "engine: rename failed: $($_.Exception.Message)"
        Write-Host "WARN  could not move the running engine aside: $($_.Exception.Message)" -ForegroundColor Yellow
        $engineAside = $null
    }
}
Write-Step 'engine: copy new image'
Copy-Item -Path $engineSrc -Destination $engineDst -Force
Write-Step 'engine: installed'
Write-Host "installed engine -> $engineDst"

# Now that the new image is in place, stop the old process so the next start
# picks the new one up. Stop-Process returns before the image is unmapped, but
# nothing needs to write over it any more.
Write-Step 'engine: stop old process'
Stop-Process -Name marin_engine -Force -ErrorAction SilentlyContinue
Write-Step 'engine: stopped'

# The engine's manifest says `requireAdministrator` (src/engine.manifest), so
# from a normal Medium-integrity host a plain CreateProcessW fails with
# ERROR_ELEVATION_REQUIRED and the adapter has to go through
# ShellExecuteW("runas") - i.e. a UAC consent dialog every single time the
# engine has to be started. That is unusable for an IME.
#
# A logon scheduled task with RunLevel Highest is the standard way out: Windows
# starts the engine elevated at sign-in with no prompt, and the adapter then
# finds the pipe already there. The engine is a singleton (the first pipe
# instance is exclusive), so this never races with an adapter-spawned copy -
# whichever comes second just exits.
#
# The task also has to survive the engine's own lifetime rules: an elevated
# engine skips its 60 s idle self-exit (src/engine.zig, g_elevated), otherwise
# the resident copy would disappear and the next keystroke would cost a dialog.
$taskName = 'MarinIMEEngine'
$enginePath = Join-Path $installDir 'marin_engine.exe'
Write-Step 'task: registering'
try {
    $action = New-ScheduledTaskAction -Execute $enginePath -WorkingDirectory $installDir
    $trigger = New-ScheduledTaskTrigger -AtLogOn -User "$env:USERDOMAIN\$env:USERNAME"
    # ExecutionTimeLimit Zero = run forever. The default (3 days) would kill a
    # long-lived engine and reintroduce the dialog.
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries `
        -DontStopIfGoingOnBatteries -ExecutionTimeLimit ([TimeSpan]::Zero) `
        -MultipleInstances IgnoreNew -StartWhenAvailable
    $principal = New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\$env:USERNAME" `
        -LogonType Interactive -RunLevel Highest
    Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger `
        -Settings $settings -Principal $principal -Force | Out-Null
    Write-Step 'task: registered'
    Write-Host "registered logon task -> $taskName (highest privileges, no UAC prompt)"
    # Start it now as well: the engine is stopped a few lines above, and
    # without this the very next keystroke would go through ShellExecuteW and
    # raise the consent dialog we just removed.
    Start-ScheduledTask -TaskName $taskName
    Write-Step 'task: started'
} catch {
    Write-Step "task: failed: $($_.Exception.Message)"
    Write-Host "WARN  could not register the logon task: $($_.Exception.Message)" -ForegroundColor Yellow
    Write-Host '      The engine still works; it will just ask for elevation the first time it starts.' -ForegroundColor Yellow
}

# The profile's IconFile points at <installDir>\marin.ico. The taskbar input
# indicator renders that file whenever the profile's TIP is not loaded in the
# foreground process, and Explorer never loads marin_tsf.dll - so this is the
# normal case. Without our own tile the profile borrows Microsoft Pinyin's
# ResourceDll, whose glyph reads 拼, and the indicator shows 拼 in both modes.
$icoSrc = Join-Path $root 'assets\marin.ico'
if (Test-Path $icoSrc) {
    Copy-Item -Path $icoSrc -Destination (Join-Path $installDir 'marin.ico') -Force
    Write-Host "installed icon -> $installDir\marin.ico"
} else {
    Write-Host 'WARN  assets\marin.ico missing - run python tools\make_icon.py. The profile will fall back to the shared ResourceDll tile.' -ForegroundColor Yellow
}

# Remove the stale log a pre-19:00 build left in the install directory. The DLL
# used to log next to itself, which silently failed under Program Files and
# cost days of misdiagnosis ("the DLL never loaded"); the log now lives in
# %LOCALAPPDATA%\MarinIME. A stale file here is actively misleading, and only
# an elevated process (this one) can delete it.
$staleLog = Join-Path $installDir 'marin_debug.log'
if (Test-Path $staleLog) {
    Remove-Item $staleLog -Force -ErrorAction SilentlyContinue
    if (Test-Path $staleLog) {
        Write-Host "WARN  could not remove stale $staleLog" -ForegroundColor Yellow
    } else {
        Write-Host "removed stale log -> $staleLog (real log: $env:LOCALAPPDATA\MarinIME\marin_debug.log)"
    }
}

# Everything below registers the installed copy, not the build output.
$dll = $installedDll

# ---------------------------------------------------------------------------
# COM in-proc server registration, written explicitly.
#
# `regsvr32` has been unreliable here (it reports no exit code and leaves the
# keys untouched), and everything else this script needs is a plain registry
# write anyway, so the COM keys are written directly. A TIP MUST be
# ThreadingModel=Apartment - msctf creates it on its own apartment thread.
# ---------------------------------------------------------------------------
$clsKey = "HKLM:\SOFTWARE\Classes\CLSID\$clsid"
$inprocKey = Join-Path $clsKey 'InprocServer32'
New-Item -Path $inprocKey -Force | Out-Null
New-ItemProperty -Path $clsKey    -Name '(default)'      -Value 'MarinIME Text Service' -PropertyType String -Force | Out-Null
New-ItemProperty -Path $inprocKey -Name '(default)'      -Value $dll                   -PropertyType String -Force | Out-Null
New-ItemProperty -Path $inprocKey -Name 'ThreadingModel' -Value 'Apartment'            -PropertyType String -Force | Out-Null
Write-Host "wrote COM in-proc server (Apartment) -> $dll"

# Same class in HKCU. HKCR merges HKCU over HKLM, and this one needs no admin.
$clsKeyCu = "HKCU:\SOFTWARE\Classes\CLSID\$clsid"
$inprocKeyCu = Join-Path $clsKeyCu 'InprocServer32'
New-Item -Path $inprocKeyCu -Force | Out-Null
New-ItemProperty -Path $clsKeyCu   -Name '(default)'      -Value 'MarinIME Text Service' -PropertyType String -Force | Out-Null
New-ItemProperty -Path $inprocKeyCu -Name '(default)'      -Value $dll                   -PropertyType String -Force | Out-Null
New-ItemProperty -Path $inprocKeyCu -Name 'ThreadingModel' -Value 'Apartment'            -PropertyType String -Force | Out-Null

# ---------------------------------------------------------------------------
# The 32-bit view of the same class. This is what makes the IME actually work
# in 32-bit hosts (WorkBuddy, any 32-bit editor): COM's registry redirector
# sends every 32-bit lookup of HKCR\CLSID into Wow6432Node, and a class that
# is only registered in the 64-bit view is simply not there - the 32-bit host
# can list MarinIME (CTF's profile mirror already exists in Wow6432Node) but
# can never CoCreate it, which reads as "switchable, but no Chinese, no
# candidates". HKCR merges HKCU over HKLM, so both trees get the entry.
# ---------------------------------------------------------------------------
$clsKeyWow    = "HKLM:\SOFTWARE\Classes\Wow6432Node\CLSID\$clsid"
$inprocWow    = Join-Path $clsKeyWow 'InprocServer32'
New-Item -Path $inprocWow -Force | Out-Null
New-ItemProperty -Path $clsKeyWow -Name '(default)'      -Value 'MarinIME Text Service' -PropertyType String -Force | Out-Null
New-ItemProperty -Path $inprocWow -Name '(default)'      -Value $installedDll86         -PropertyType String -Force | Out-Null
New-ItemProperty -Path $inprocWow -Name 'ThreadingModel' -Value 'Apartment'             -PropertyType String -Force | Out-Null

$clsKeyWowCu  = "HKCU:\SOFTWARE\Classes\Wow6432Node\CLSID\$clsid"
$inprocWowCu  = Join-Path $clsKeyWowCu 'InprocServer32'
New-Item -Path $inprocWowCu -Force | Out-Null
New-ItemProperty -Path $clsKeyWowCu -Name '(default)'      -Value 'MarinIME Text Service' -PropertyType String -Force | Out-Null
New-ItemProperty -Path $inprocWowCu -Name '(default)'      -Value $installedDll86         -PropertyType String -Force | Out-Null
New-ItemProperty -Path $inprocWowCu -Name 'ThreadingModel' -Value 'Apartment'             -PropertyType String -Force | Out-Null
Write-Host "wrote 32-bit COM in-proc server (Wow6432Node, Apartment) -> $installedDll86"

# ---------------------------------------------------------------------------
# The correct HKLM profile key and the HKCU per-user copy are deliberately
# NOT deleted here any more.
#
# This script used to wipe both on every run and let regsvr32's
# RegisterProfile recreate the HKLM one. That opens a window in which CTF
# sees a registered class with no profile at all - and CTF's reaction to that
# state is to delete the per-user Enable key
# (HKCU\...\LanguageProfile\...\Enable=1). Measured on 2026-10-22: the key
# was written OK by this script and gone again minutes later, leaving the
# IME listed and switchable while CTF never instantiated the TIP (the only
# trace was one probe DllGetClassObject from the shell).
#
# RegisterProfile is idempotent - it rewrites the same key with the same
# values - so deleting first buys nothing. The legacy shape (profile GUID ==
# CLSID, from the first broken build) is still removed, near the bottom.
# ---------------------------------------------------------------------------
$profKey   = "HKLM:\SOFTWARE\Microsoft\CTF\TIP\$clsid\LanguageProfile\0x00000804\$profile"
$ctfBase   = "HKCU:\SOFTWARE\Microsoft\CTF\TIP\$clsid\LanguageProfile\0x00000804"
Write-Host "keeping existing HKLM language profile (RegisterProfile rewrites it in place)"

# ---------------------------------------------------------------------------
# Stale category keys from the first-generation registration scripts
# (tools/archive/2026-10/_register_*.ps1, 2026-10 early).
#
#   {3AF314A2-D79F-4B1B-9992-15086D339B05}  GUID_TFCAT_TIPCAP_DUALMODE
#   {74769EE9-4A66-4F9D-90D6-BF8B7C3EB461}  GUID_TFCAT_TIPCAP_LOCALSERVER
#
# LOCALSERVER declares "this TIP is an out-of-proc local server (an EXE)".
# With that category registered CTF tries to start the TIP as an EXE and
# never loads the in-proc DLL - measured 2026-10-22: every CTF API answers
# S_OK (enabled, ActivateLanguageProfile), the COM chain walked by hand
# (LoadLibrary -> DllGetClassObject -> CreateInstance -> Activate) all
# returns S_OK, yet no process ever instantiates the TIP. Neither GUID is in
# src/tsf.zig's CATEGORIES any more; delete the keys so nothing revives
# them. DaYi (a working in-proc TIP) registers neither.
# ---------------------------------------------------------------------------
foreach ($stale in @('{3AF314A2-D79F-4B1B-9992-15086D339B05}', '{74769EE9-4A66-4F9D-90D6-BF8B7C3EB461}')) {
    $staleCat = "HKLM:\SOFTWARE\Microsoft\CTF\TIP\$clsid\Category\Category\$stale"
    if (Test-Path $staleCat) {
        Remove-Item $staleCat -Recurse -Force -ErrorAction SilentlyContinue
        Write-Host "removed stale category (LOCALSERVER/DUALMODE residue): $stale"
    }
    $staleItem = "HKLM:\SOFTWARE\Microsoft\CTF\TIP\$clsid\Category\Item\$clsid\$stale"
    if (Test-Path $staleItem) {
        Remove-Item $staleItem -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# ---------------------------------------------------------------------------
# The eight extra categories the 16-category build registered (Rime Weasel's
# set). src/tsf.zig's CATEGORIES no longer contains them and DllRegisterServer
# prunes them itself, but this script must not depend on regsvr32 succeeding:
# it has been silently unreliable here before. Delete them in both the 64-bit
# hive and the Wow6432Node mirror the x86 adapter writes.
#
# Evidence for removing them (2026-10-22, machine-observed):
#   * Microsoft Pinyin registers 10 categories and NONE of these eight.
#   * QingJian - a working third-party TSF IME - registers 8 categories and
#     NONE of these eight. Its DLL is loaded in Windows Terminal and WorkBuddy
#     on this machine; ours is not.
#   * The only other registrant of CATEGORY_OF_TIP {534C48C1-...} on this
#     machine is {78CB5B0E-26ED-4FCC-854C-77E8F3D1AA80}, an internal CTF TIP
#     with no CLSID key, no Description and no Enable value - i.e. not a
#     keyboard TIP at all.
#   * TIPCAP_WOW16 is registered only by Chinese Traditional DaYi
#     {E429B25A-...}; PROP_INKDATA / PROPSTYLE_* only by CPenIMX (pen input)
#     {F25E9F57-...}; PROP_AUDIODATA only by Speech Recognition
#     {DCBD6FA8-...}. None of them is a keyboard input processor.
# Keeping them declares capabilities this DLL does not implement.
#
# SHAPE OF THE KEYS - this is what the first attempt got wrong:
#   Category\Category\{cat}\{clsid}   <- the registration data (the LEAF)
#   Category\Item\{clsid}\{cat}       <- the reverse index (the LEAF)
# Removing the leaf leaves the parent key behind, and counting the children of
# Category\Category then still reports the category as registered. Measured
# 2026-10-22 09:00: leaves deleted, verification said "16 categories", and the
# real active count was 8. So: delete the leaf, then delete the parent only if
# it is now empty - {cat} is shared namespace and another TIP may still own it,
# while Item\{clsid} is ours alone.
# ---------------------------------------------------------------------------
$legacyCats = @(
    @{ guid = '{534C48C1-0607-4098-A521-4FC899C73E90}'; name = 'CATEGORY_OF_TIP' },
    @{ guid = '{364215DA-75BC-11D7-A6EF-00065B84435C}'; name = 'TIPCAP_WOW16' },
    @{ guid = '{9B7BE3A9-E8AB-4D47-A8FE-254FA423436D}'; name = 'PROP_AUDIODATA' },
    @{ guid = '{7C6A82AE-B0D7-4F14-A745-14F28B009D61}'; name = 'PROP_INKDATA' },
    @{ guid = '{24AF3031-852D-40A2-BC09-8992898CE722}'; name = 'PROPSTYLE_CUSTOM' },
    @{ guid = '{565FB8D8-6BD4-4CA1-B223-0F2CCB8F4F96}'; name = 'PROPSTYLE_STATIC' },
    @{ guid = '{85F9794B-4D19-40D8-8864-4E747371A66D}'; name = 'PROPSTYLE_STATICCOMPACT' },
    @{ guid = '{B95F181B-EA4C-4AF1-8056-7C321ABBB091}'; name = 'DISPLAYATTRIBUTEPROPERTY' }
)
foreach ($entry in $legacyCats) {
    $g = $entry.guid
    $removed = $false
    foreach ($hive in @('HKLM:', 'HKLM:\SOFTWARE\Wow6432Node')) {
        $base = "$hive\SOFTWARE\Microsoft\CTF\TIP\$clsid\Category"
        # The leaves first ...
        foreach ($k in @("$base\Category\$g\$clsid", "$base\Item\$clsid\$g")) {
            if (Test-Path $k) {
                Remove-Item $k -Recurse -Force -ErrorAction SilentlyContinue
                if (-not (Test-Path $k)) { $removed = $true }
            }
        }
        # ... then the parents, but only once they hold nothing. Remove-Item
        # cannot express that, so check the child count explicitly. Another
        # TIP's leaf keeps Category\{cat} alive by design.
        foreach ($p in @("$base\Category\$g", "$base\Item\$clsid")) {
            if ((Test-Path $p) -and -not (Get-ChildItem $p -ErrorAction SilentlyContinue)) {
                Remove-Item $p -Recurse -Force -ErrorAction SilentlyContinue
            }
        }
    }
    if ($removed) { Write-Host "removed legacy category ($($entry.name)): $g" }
}
Write-Host "category set is now the 8 QingJian/Microsoft-Pinyin keyboard categories"

# Still try regsvr32 (it also lets the DLL write its own keys), but never let a
# silent failure abort the script - the explicit writes above are authoritative.
#
# `Start-Process -Wait` has no timeout, and DllRegisterServer talks to msctf:
# if CTF is busy or mid-restart the call can block for minutes and take the
# whole registration with it. Cap it and move on - the explicit registry writes
# above already produced a complete, working registration.
function Invoke-Regsvr32 {
    param([string]$Exe, [string]$Target, [string]$Label)
    if (-not (Test-Path $Exe)) {
        Write-Host "skip $Label - $Exe not found" -ForegroundColor Yellow
        Write-Step "$Label : exe missing"
        return
    }
    try {
        $proc = Start-Process -FilePath $Exe -ArgumentList @('/s', "`"$Target`"") -PassThru -ErrorAction Stop
        if (-not $proc.WaitForExit(30000)) {
            Write-Host "$Label still running after 30s - killing it (informational)" -ForegroundColor Yellow
            Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
            Write-Step "$Label : timed out"
            return
        }
        Write-Host "$Label exit=$($proc.ExitCode) (informational)"
        Write-Step "$Label : exit=$($proc.ExitCode)"
    } catch {
        Write-Host "$Label could not run: $($_.Exception.Message) (ignored)"
        Write-Step "$Label : $($_.Exception.Message)"
    }
}

Write-Step 'regsvr32: x64'
Invoke-Regsvr32 -Exe (Join-Path $env:SystemRoot 'System32\regsvr32.exe') -Target $dll -Label 'regsvr32'
Write-Step 'regsvr32: x86'
# The 32-bit adapter through SysWOW64's regsvr32. A 32-bit process writing
# HKCR lands in Wow6432Node automatically, so the x86 DLL's own
# DllRegisterServer registers the 32-bit COM view AND refreshes the
# Wow6432Node CTF profile/category mirror through the 32-bit msctf - the
# shape real installers produce. The explicit Wow6432Node writes above are
# still the authority, so a silent failure here is not fatal.
Invoke-Regsvr32 -Exe (Join-Path $env:SystemRoot 'SysWOW64\regsvr32.exe') -Target $installedDll86 -Label 'regsvr32 (x86)'

$langKey   = 'HKCU:\Control Panel\International\User Profile\zh-Hans-CN'
$listName  = "0804:$clsid$profile"
$legacyName = "0804:$clsid$clsid"

# NOTE: the HKLM language profile is deliberately NOT written here any more.
# regsvr32 above runs DllRegisterServer, which calls RegisterProfile and lets CTF
# create Description / Enable / IconFile / IconIndex itself. Writing them here as
# well gave CTF two sources of truth for the same profile. Verification at the
# bottom of this script checks that CTF really produced them.

# The per-user input-method list entry is a **sort position**, not a boolean.
# Writing 1 by hand put MarinIME on the same slot as Microsoft Pinyin, which
# already holds 1 - two input methods claiming one position, and the switcher
# becomes unreliable ("very hard to switch to it"). InstallLayoutOrTip is the
# documented way to add the entry and it renumbers correctly (measured: it moved
# our value from 1 to 2). DllRegisterServer already calls it; this block is only
# a fallback for when regsvr32 did not run.
if (-not (Get-ItemProperty $langKey -Name $listName -ErrorAction SilentlyContinue)) {
    $psz = "0x0804:$clsid$profile"
    $ok = $false
    try {
        $sig = @'
using System;
using System.Runtime.InteropServices;
public static class Ilot {
    [DllImport("kernel32", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern IntPtr LoadLibraryW(string name);
    [DllImport("kernel32", SetLastError = true, CharSet = CharSet.Ansi)]
    static extern IntPtr GetProcAddress(IntPtr h, string name);
    [UnmanagedFunctionPointer(CallingConvention.Winapi)]
    delegate int InstallFn([MarshalAs(UnmanagedType.LPWStr)] string psz, uint flags);
    public static bool Install(string psz) {
        IntPtr h = LoadLibraryW("input.dll");
        if (h == IntPtr.Zero) return false;
        IntPtr p = GetProcAddress(h, "InstallLayoutOrTip");
        if (p == IntPtr.Zero) return false;
        return Marshal.GetDelegateForFunctionPointer(p, typeof(InstallFn))
                      .DynamicInvoke(psz, (uint)0) is int r && r != 0;
    }
}
'@
        if (-not ('Ilot' -as [type])) { Add-Type -TypeDefinition $sig -ErrorAction Stop }
        $ok = [Ilot]::Install($psz)
    } catch {
        Write-Host "InstallLayoutOrTip unavailable: $($_.Exception.Message)"
    }
    if ($ok) {
        Write-Host "InstallLayoutOrTip added the input method: $psz"
    } else {
        Write-Host '!! InstallLayoutOrTip failed - the switcher may not offer MarinIME' -ForegroundColor Yellow
    }
}

# ---------------------------------------------------------------------------
# Per-user CTF state. This is the one that decides whether CTF ever *creates*
# the text service, as opposed to merely listing it.
# ---------------------------------------------------------------------------

# CTF keeps its own per-user copy of the enabled profiles. Microsoft's TIPs have
# exactly this key with a single `Enable` value:
#   HKCU\SOFTWARE\Microsoft\CTF\TIP\{clsid}\LanguageProfile\{langid}\{profile}
# Missing it, CTF considers the profile unusable and never instantiates the
# TIP - the DLL is not loaded, so there is no composition underline and no
# candidate window, and DllGetClassObject never runs.
$ctfBase = "HKCU:\SOFTWARE\Microsoft\CTF\TIP\$clsid\LanguageProfile\0x00000804"
if (-not (Test-Path "$ctfBase\$profile")) { New-Item -Path "$ctfBase\$profile" -Force | Out-Null }
New-ItemProperty -Path "$ctfBase\$profile" -Name 'Enable' -Value 1 -PropertyType DWord -Force | Out-Null
Write-Host "wrote per-user CTF profile (Enable=1) $profile"

# The stale per-user profile keyed by the CLSID points at a profile that no
# longer exists in HKLM.
if (Test-Path "$ctfBase\$clsid") {
    Remove-Item "$ctfBase\$clsid" -Recurse -Force -ErrorAction SilentlyContinue
    Write-Host 'removed stale per-user CTF profile (CLSID as profile GUID)'
}

# ---------------------------------------------------------------------------
# Chinese only. Older builds registered an en-US profile, which shows up in
# Win+Space as a second "MarinIME" with no English mode behind it.
# ---------------------------------------------------------------------------
$enProfKey = "HKLM:\SOFTWARE\Microsoft\CTF\TIP\$clsid\LanguageProfile\0x00000409"
if (Test-Path $enProfKey) {
    Remove-Item $enProfKey -Recurse -Force -ErrorAction SilentlyContinue
    Write-Host 'removed en-US language profile (Chinese only)'
}
$enListKey = 'HKCU:\Control Panel\International\User Profile\en-US'
$enListName = "0409:$clsid$profile"
if (Get-ItemProperty $enListKey -Name $enListName -ErrorAction SilentlyContinue) {
    Remove-ItemProperty $enListKey -Name $enListName -ErrorAction SilentlyContinue
    Write-Host 'removed en-US user input list entry'
}

# Legacy profile from the first build (profile GUID == CLSID). Removed only
# after the new entry exists, otherwise the IME disappears from Win+Space
# entirely - which is exactly what happened before.
if (Get-ItemProperty $langKey -Name $legacyName -ErrorAction SilentlyContinue) {
    Remove-ItemProperty $langKey -Name $legacyName -ErrorAction SilentlyContinue
    Write-Host 'cleaned legacy input-list entry'
}
$legacyProf = "HKLM:\SOFTWARE\Microsoft\CTF\TIP\$clsid\LanguageProfile\0x00000804\$clsid"
if (Test-Path $legacyProf) {
    Remove-Item $legacyProf -Recurse -Force -ErrorAction SilentlyContinue
    Write-Host 'cleaned legacy HKLM language profile'
}

# ctfmon caches loaded TIP DLLs; a restart is the only reliable reload.
Write-Step 'reload: stopping ctfmon'
Stop-Process -Name ctfmon -Force -ErrorAction SilentlyContinue
Start-Sleep -Seconds 3
Write-Step 'reload: ctfmon stopped'
# The Win+Space switcher is bound to the ctfmon instance that was running when
# it started, so a restarted ctfmon alone leaves the switcher talking to a dead
# process - "pressed it and nothing happened". explorer hosts the switcher; it
# is restarted by Windows automatically, so killing it is safe (measured: the
# taskbar and desktop come back in a second or two).
Write-Step 'reload: stopping explorer'
Stop-Process -Name explorer -Force -ErrorAction SilentlyContinue
Start-Sleep -Seconds 5
Write-Step 'reload: explorer restarted'
# ctfmon re-reads every profile as it starts. If anything about the profile
# looks unusable to it, it deletes the per-user Enable key - so the LAST
# write of that key must happen after the restart, not before. This is the
# state that was missing on 2026-10-22 and it is what kept the TIP from ever
# being instantiated.
$ctfBase = "HKCU:\SOFTWARE\Microsoft\CTF\TIP\$clsid\LanguageProfile\0x00000804"
if (-not (Test-Path "$ctfBase\$profile")) { New-Item -Path "$ctfBase\$profile" -Force | Out-Null }
New-ItemProperty -Path "$ctfBase\$profile" -Name 'Enable' -Value 1 -PropertyType DWord -Force | Out-Null
Write-Host "re-asserted per-user CTF profile (Enable=1) after the ctfmon restart"

# Delete the images moved aside. A host that still holds a DLL keeps it locked;
# that leftover survives until the next reboot and is harmless. The engine's old
# image is free once Stop-Process above ran.
$leftovers = Get-ChildItem -Path $installDir -Filter '*.old-*' -ErrorAction SilentlyContinue
foreach ($old in $leftovers) {
    try {
        Remove-Item $old.FullName -Force -ErrorAction Stop
        Write-Host "removed leftover image -> $($old.Name)"
    } catch {
        Write-Host "WARN  $($old.Name) is still loaded by a host; it will be removed at the next reboot" -ForegroundColor Yellow
    }
}

Write-Host ''
Write-Step 'verify: begin'
Write-Host '--- verification ---'
$ok = $true

# NOTE: do NOT check "HKCR:\..." here. The merged HKCR view is what COM uses,
# but the HKCR: PSDrive is not always mounted (it is absent on this machine),
# so a Test-Path against it reports a bogus "InprocServer32 missing" failure
# for a class that is registered correctly. Check the two real hives instead.
$inprocHklm = "HKLM:\SOFTWARE\Classes\CLSID\$clsid\InprocServer32"
$inprocHkcu = "HKCU:\SOFTWARE\Classes\CLSID\$clsid\InprocServer32"
$inproc = if (Test-Path $inprocHkcu) { $inprocHkcu } else { $inprocHklm }
if (Test-Path $inproc) {
    Write-Host "OK    InprocServer32 = $((Get-ItemProperty $inproc).'(default)')  [$inproc]"
} else { Write-Host 'FAIL  InprocServer32 missing in both HKCU and HKLM' -ForegroundColor Red; $ok = $false }

# 32-bit COM view: HKCR\Wow6432Node\CLSID\{clsid} -> the x86 adapter. This is
# the difference between "listed in a 32-bit host" and "creatable in it".
$inprocWowHklm = "HKLM:\SOFTWARE\Classes\Wow6432Node\CLSID\$clsid\InprocServer32"
$inprocWowHkcu = "HKCU:\SOFTWARE\Classes\Wow6432Node\CLSID\$clsid\InprocServer32"
if ((Test-Path $inprocWowHklm) -or (Test-Path $inprocWowHkcu)) {
    $wowInproc = if (Test-Path $inprocWowHkcu) { $inprocWowHkcu } else { $inprocWowHklm }
    $wowTarget = (Get-ItemProperty $wowInproc).'(default)'
    if ($wowTarget -like '*marin_tsf_x86.dll') {
        Write-Host "OK    32-bit COM view -> $wowTarget  [$wowInproc]"
    } else {
        Write-Host "FAIL  32-bit COM view points at the wrong DLL: $wowTarget" -ForegroundColor Red; $ok = $false
    }
} else {
    Write-Host 'FAIL  no 32-bit COM view (Wow6432Node CLSID missing) - 32-bit hosts can never create the TIP' -ForegroundColor Red; $ok = $false
}
if (Test-Path $installedDll86) {
    Write-Host "OK    x86 adapter installed -> $installedDll86"
} else {
    Write-Host 'FAIL  x86 adapter missing from the install directory' -ForegroundColor Red; $ok = $false
}
$profWow = "HKLM:\SOFTWARE\Wow6432Node\Microsoft\CTF\TIP\$clsid\LanguageProfile\0x00000804\$profile"
if (Test-Path $profWow) {
    Write-Host 'OK    Wow6432Node CTF profile mirror (32-bit msctf view)'
} else {
    Write-Host 'FAIL  Wow6432Node CTF profile mirror missing - the 32-bit host cannot resolve the profile' -ForegroundColor Red; $ok = $false
}

$profKey = "HKLM:\SOFTWARE\Microsoft\CTF\TIP\$clsid\LanguageProfile\0x00000804\$profile"
if (Test-Path $profKey) {
    $pv = Get-ItemProperty $profKey
    Write-Host "OK    HKLM language profile (zh-CN): Description='$($pv.Description)' Enable=$($pv.Enable) IconIndex=$($pv.IconIndex)"
    if (-not $pv.Description) { Write-Host 'FAIL  profile exists but has no Description - RegisterProfile did not run' -ForegroundColor Red; $ok = $false }
} else {
    Write-Host 'FAIL  HKLM language profile missing - RegisterProfile did not run (check zig-out\bin\marin_debug.log)' -ForegroundColor Red
    $ok = $false
}

# The category set must be exactly the eight QingJian / Microsoft-Pinyin
# keyboard categories. More than eight means the Weasel extras came back; fewer
# means a required capability is missing. Both directions are a FAIL.
#
# Count the LEAVES, not the children of Category\Category. The registration data
# is Category\Category\{cat}\{clsid}; deleting the leaf leaves an empty {cat}
# parent behind, and counting parents then reports a category that is not
# actually registered (this exact mistake produced a false FAIL on 2026-10-22).
$catBase = "HKLM:\SOFTWARE\Microsoft\CTF\TIP\$clsid\Category\Category"
$catKey  = "$catBase\$keyboardCat\$clsid"
if (Test-Path $catKey) { Write-Host 'OK    GUID_TFCAT_TIP_KEYBOARD category' }
else { Write-Host 'FAIL  keyboard category missing' -ForegroundColor Red; $ok = $false }
$activeCats = @()
$emptyParents = 0
if (Test-Path $catBase) {
    Get-ChildItem $catBase -ErrorAction SilentlyContinue | ForEach-Object {
        $leaves = Get-ChildItem $_.PSPath -ErrorAction SilentlyContinue
        if ($leaves) { $script:activeCats += $_.PSChildName } else { $script:emptyParents++ }
    }
}
if ($activeCats.Count -eq 8) {
    Write-Host "OK    exactly 8 active categories"
    foreach ($c in ($activeCats | Sort-Object)) { Write-Host "        $c" }
} else {
    Write-Host "FAIL  $($activeCats.Count) active categories, expected exactly 8" -ForegroundColor Red
    foreach ($c in ($activeCats | Sort-Object)) { Write-Host "        $c" }
    $ok = $false
}
if ($emptyParents -gt 0) {
    Write-Host "WARN  $emptyParents empty parent keys left under Category\Category (harmless, but a real unregister would take them)" -ForegroundColor Yellow
}

if (Get-ItemProperty $langKey -Name $listName -ErrorAction SilentlyContinue) {
    Write-Host "OK    user input list has $listName"
} else {
    Write-Host "FAIL  user input list has no $listName (Win+Space will not show it)" -ForegroundColor Red
    $ok = $false
}

if (Get-ItemProperty "$ctfBase\$profile" -Name 'Enable' -ErrorAction SilentlyContinue) {
    Write-Host 'OK    per-user CTF profile (Enable=1)'
} else {
    Write-Host 'FAIL  per-user CTF profile missing (CTF will not instantiate the TIP)' -ForegroundColor Red
    $ok = $false
}

if (Test-Path $enProfKey) { Write-Host 'WARN  en-US profile still present' -ForegroundColor Yellow }
else { Write-Host 'OK    Chinese only (no en-US profile)' }

$iconVal = (Get-ItemProperty $profKey -Name 'IconFile' -ErrorAction SilentlyContinue).IconFile
if ($iconVal -and (Test-Path $iconVal)) {
    Write-Host "OK    IconFile -> $iconVal (exists)"
} elseif ($iconVal) {
    Write-Host "FAIL  IconFile points at a missing file: $iconVal" -ForegroundColor Red
    $ok = $false
} else {
    Write-Host 'WARN  no IconFile - the Settings keyboard list may not render the entry' -ForegroundColor Yellow
}

if (Get-ItemProperty $profKey -Name 'SubstituteLayout' -ErrorAction SilentlyContinue) {
    Write-Host 'FAIL  SubstituteLayout still set - Win+Space will not show the switcher' -ForegroundColor Red
    $ok = $false
} else { Write-Host 'OK    no SubstituteLayout' }

$inprocModel = (Get-ItemProperty $inproc -ErrorAction SilentlyContinue).ThreadingModel
if ($inprocModel -eq 'Apartment') { Write-Host 'OK    ThreadingModel = Apartment' }
elseif ($inprocModel -eq 'Both') { Write-Host 'WARN  ThreadingModel = Both (works, but a TIP should be Apartment)' -ForegroundColor Yellow }
else { Write-Host "WARN  ThreadingModel = $inprocModel (expected Apartment; a TIP must be apartment-threaded)" -ForegroundColor Yellow }

Get-Process ctfmon -ErrorAction SilentlyContinue | ForEach-Object { Write-Host "OK    ctfmon restarted at $($_.StartTime)" }

Write-Host ''
Write-Step "verification done ok=$ok"
if ($ok) {
    Write-Host "DONE  Win+Space -> MarinIME, then type." -ForegroundColor Green
    Write-Host ''
    Write-Host 'Test in a CLASSIC Win32 app (VS Code, a browser address bar,' -ForegroundColor Cyan
    Write-Host 'Explorer address bar). Win11 Notepad is a Store package' -ForegroundColor Cyan
    Write-Host '(Microsoft.WindowsNotepad) that loads no msctf at all, so it is' -ForegroundColor Cyan
    Write-Host 'not a valid place to test any TSF text service.' -ForegroundColor Cyan
    Write-Host "Log is now: $env:LOCALAPPDATA\MarinIME\marin_debug.log" -ForegroundColor Cyan
} else {
    Write-Host 'DONE with failures - see the FAIL lines above.' -ForegroundColor Yellow
}
