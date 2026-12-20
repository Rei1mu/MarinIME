$ErrorActionPreference = 'Continue'

Write-Output "=== [A] CLSID InprocServer32 - re-verify (HKCR, HKLM, HKCU) ==="
foreach ($root in @('HKCR', 'HKLM', 'HKCU')) {
    $p = "${root}:\SOFTWARE\Classes\CLSID\{7A1B4C9E-2D3F-4E5A-9B6C-1D2E3F4A5B6C}"
    $pInproc = "$p\InprocServer32"
    if ($root -eq 'HKCR') {
        $p = "HKCR:\CLSID\{7A1B4C9E-2D3F-4E5A-9B6C-1D2E3F4A5B6C}"
        $pInproc = "HKCR:\CLSID\{7A1B4C9E-2D3F-4E5A-9B6C-1D2E3F4A5B6C}\InprocServer32"
    }
    $clsidOk = Test-Path $p
    $inprocOk = Test-Path $pInproc
    Write-Output ("  {0}: CLSID={1}  InprocServer32={2}" -f $root, $clsidOk, $inprocOk)
    if ($inprocOk) {
        $c = Get-ItemProperty $pInproc
        Write-Output ("    dll(default) = {0}" -f $c.'(default)')
        Write-Output ("    threading = {0}" -f $c.ThreadingModel)
    }
}

function DumpKey($path, $label) {
    Write-Output ""
    Write-Output ("=== {0}: {1} ===" -f $label, $path)
    if (-not (Test-Path $path)) { Write-Output "  (absent)"; return }
    $item = Get-Item $path
    foreach ($n in $item.GetValueNames()) {
        $v = $item.GetValue($n)
        Write-Output ("  {0} = {1}" -f $n, ($v -join ','))
    }
    foreach ($sub in (Get-ChildItem $path -ErrorAction SilentlyContinue)) {
        Write-Output ("  [subkey] {0}" -f $sub.PSChildName)
    }
}

DumpKey 'HKCU:\Software\Microsoft\CTF\TIP\{F25E9F57-2FC8-4EB3-A41A-CCE5F08541E6}' 'TIP #1 (existing)'
DumpKey 'HKCU:\Software\Microsoft\CTF\TIP\{8613E14C-D0C0-4161-AC0F-1DD2563286BC}' 'TIP #2 (existing)'
DumpKey 'HKCU:\Software\Microsoft\CTF\TIP\{81D4E9C9-1D3B-41BC-9E6C-4B40BF79E35E}' 'TIP #3 (existing)'
DumpKey 'HKCU:\Software\Microsoft\CTF\Assemblies\0x00000804' 'Assemblies 0x00000804 (user layout)'
DumpKey 'HKCU:\Software\Microsoft\CTF\SortOrder\AssemblyItem' 'SortOrder AssemblyItem'
DumpKey 'HKCU:\Software\Microsoft\CTF\SortOrder\Language' 'SortOrder Language'

Write-Output ""
Write-Output "=== Does a TIP key for MarinIME already exist? ==="
Write-Output ("  {0}" -f (Test-Path 'HKCU:\Software\Microsoft\CTF\TIP\{7A1B4C9E-2D3F-4E5A-9B6C-1D2E3F4A5B6C}'))

Write-Output ""
Write-Output "=== What is 00000804 and 00000409? (HKLM Keyboard Layouts) ==="
foreach ($hex in @('00000804','00000409')) {
    $klPath = "HKLM:\SYSTEM\CurrentControlSet\Control\Keyboard Layouts\$hex"
    if (Test-Path $klPath) {
        $kl = Get-ItemProperty $klPath
        Write-Output ("  {0}: Layout Display = '{1}'  (IME={2})" -f $hex, $kl.'Layout Display Name', $kl.IME)
    } else {
        Write-Output ("  {0}: (not a registered keyboard layout)" -f $hex)
    }
}
