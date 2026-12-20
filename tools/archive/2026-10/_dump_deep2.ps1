$ErrorActionPreference = 'SilentlyContinue'

function DumpFull($path, $label) {
    Write-Output ("===== {0} : {1} =====" -f $label, $path)
    $root = Get-Item -Path $path
    if (-not $root) { Write-Output "  (absent)"; return }
    foreach ($n in $root.GetValueNames()) {
        Write-Output ("  [VAL] {0} ({1}) = {2}" -f $n, $root.GetValueKind($n), ($root.GetValue($n) -join ','))
    }
    Get-ChildItem -Path $path -Force | ForEach-Object {
        Recurse $_.PSPath '  '
    }
}

function Recurse($path, $pad) {
    $k = Get-Item -Path $path
    Write-Output ("{0}[KEY] {1}" -f $pad, $k.PSChildName)
    foreach ($n in $k.GetValueNames()) {
        Write-Output ("{0}  [VAL] {1} ({2}) = {3}" -f $pad, $n, $k.GetValueKind($n), ($k.GetValue($n) -join ','))
    }
    Get-ChildItem -Path $path -Force | ForEach-Object { Recurse $_.PSPath ($pad + '  ') }
}

DumpFull 'HKLM:\SOFTWARE\Microsoft\CTF\Tip\{81D4E9C9-1D3B-41BC-9E6C-4B40BF79E35E}' 'HKLM Tip {81D4E9C9}'
DumpFull 'HKCU:\Software\Microsoft\CTF\TIP\{7A1B4C9E-2D3F-4E5A-9B6C-1D2E3F4A5B6C}' 'HKCU TIP {7A1B4C9E}'
DumpFull 'HKCU:\Software\Microsoft\CTF\TIP\{81D4E9C9-1D3B-41BC-9E6C-4B40BF79E35E}' 'HKCU TIP {81D4E9C9}'
DumpFull 'HKCU:\Software\Microsoft\CTF\TIP\{8613E14C-D0C0-4161-AC0F-1DD2563286BC}' 'HKCU TIP {8613E14C}'
DumpFull 'HKCU:\Software\Microsoft\CTF\TIP\{F25E9F57-2FC8-4EB3-A41A-CCE5F08541E6}' 'HKCU TIP {F25E9F57}'
DumpFull 'HKCU:\Software\Microsoft\CTF\SortOrder' 'HKCU SortOrder'

Write-Output ""
Write-Output "===== 00000804 layout key (HKLM SYSTEM) ====="
$k = Get-Item 'HKLM:\SYSTEM\CurrentControlSet\Control\Keyboard Layouts\00000804'
if ($k) { foreach ($n in $k.GetValueNames()) { Write-Output ("  [VAL] {0} ({1}) = {2}" -f $n, $k.GetValueKind($n), ($k.GetValue($n) -join ',')) } } else { Write-Output "  (absent)" }
Write-Output "===== 00000409 layout key (HKLM SYSTEM) ====="
$k = Get-Item 'HKLM:\SYSTEM\CurrentControlSet\Control\Keyboard Layouts\00000409'
if ($k) { foreach ($n in $k.GetValueNames()) { Write-Output ("  [VAL] {0} ({1}) = {2}" -f $n, $k.GetValueKind($n), ($k.GetValue($n) -join ',')) } } else { Write-Output "  (absent)" }
