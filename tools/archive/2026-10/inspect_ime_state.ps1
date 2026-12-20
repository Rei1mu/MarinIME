# Read-only inspection of the IME registration + per-user input-method state.
$ErrorActionPreference = 'Continue'

Write-Output "=== [1] HKCU Keyboard Layout Preload (user's keyboard list) ==="
try {
    $k = Get-Item -Path 'HKCU:\Keyboard Layout\Preload' -ErrorAction Stop
    $k.GetValueNames() | Sort-Object | ForEach-Object {
        $v = $k.GetValue($_)
        Write-Output ("  {0} = {1}" -f $_, $v)
    }
} catch { Write-Output "  (Preload key not present)" }

Write-Output ""
Write-Output "=== [2] HKLM inputmethod Profiles (all machine-wide IMEs) ==="
try {
    Get-ChildItem 'HKLM:\SOFTWARE\Microsoft\inputmethod\Profiles' -ErrorAction Stop | ForEach-Object {
        $p = Get-ItemProperty $_.PSPath
        Write-Output ("  {0}  (display='{1}', lang=0x{2:X})" -f $_.PSChildName, $p.'Display name', $p.'Language profile')
    }
} catch { Write-Output "  (no inputmethod Profiles key)" }

Write-Output ""
Write-Output "=== [3] MarinIME machine-wide profile detail ==="
try {
    $m = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\inputmethod\Profiles\{7A1B4C9E-2D3F-4E5A-9B6C-1D2E3F4A5B6C}' -ErrorAction Stop
    $m.PSObject.Properties | Where-Object { $_.Name -notlike 'PS*' } | ForEach-Object {
        Write-Output ("  {0} = {1}" -f $_.Name, ($_.Value -join ','))
    }
} catch { Write-Output "  (MarinIME profile NOT present in HKLM)" }

Write-Output ""
Write-Output "=== [4] MarinIME CLSID InprocServer32 ==="
try {
    $c = Get-ItemProperty 'HKCR:\CLSID\{7A1B4C9E-2D3F-4E5A-9B6C-1D2E3F4A5B6C}\InprocServer32' -ErrorAction Stop
    Write-Output ("  dll = {0}" -f $c.'(default)')
    Write-Output ("  threading = {0}" -f $c.ThreadingModel)
} catch { Write-Output "  (CLSID InprocServer32 NOT present)" }

Write-Output ""
Write-Output "=== [5] Per-user CTF store structure (HKCU Software\Microsoft\CTF) ==="
try {
    Get-ChildItem 'HKCU:\Software\Microsoft\CTF' -ErrorAction Stop -Recurse -Depth 1 | ForEach-Object {
        Write-Output ("  {0}" -f $_.Name)
    }
} catch { Write-Output "  (no HKCU CTF store)" }

Write-Output ""
Write-Output "=== [6] ctfmon.exe (CTF manager) ==="
$p = Get-Process ctfmon -ErrorAction SilentlyContinue
if ($p) { $p | Select-Object Id, ProcessName | Format-Table -AutoSize | Out-String | ForEach-Object { Write-Output ("  " + $_.Trim()) } }
else { Write-Output "  (ctfmon not running)" }

Write-Output ""
Write-Output "=== [7] Per-user language / IME list candidates ==="
foreach ($path in @(
    'HKCU:\Software\Microsoft\CTF\TIP',
    'HKCU:\Software\Microsoft\LanguageProfileState',
    'HKCU:\Control Panel\International\User Profile'
)) {
    if (Test-Path $path) {
        Write-Output ("  EXISTS: {0}" -f $path)
        try {
            (Get-Item $path).GetValueNames() | ForEach-Object {
                $v = (Get-Item $path).GetValue($_)
                Write-Output ("    {0} = {1}" -f $_, ($v -join ','))
            }
        } catch {}
    } else {
        Write-Output ("  absent: {0}" -f $path)
    }
}
