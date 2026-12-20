$ErrorActionPreference = 'SilentlyContinue'

function DumpTree($path, $label) {
    Write-Output ("===== {0} : {1} =====" -f $label, $path)
    $root = Get-Item -Path $path
    if (-not $root) { Write-Output "  (absent)"; return }
    foreach ($n in $root.GetValueNames()) {
        $t = $root.GetValueKind($n)
        $v = $root.GetValue($n)
        Write-Output ("  [VAL] {0} ({1}) = {2}" -f $n, $t, ($v -join ','))
    }
    Get-ChildItem -Path $path -Force | ForEach-Object {
        $c1 = $_
        Write-Output ("  [KEY] {0}" -f $c1.PSChildName)
        foreach ($n in $c1.GetValueNames()) {
            $t = $c1.GetValueKind($n)
            $v = $c1.GetValue($n)
            Write-Output ("      [VAL] {0} ({1}) = {2}" -f $n, $t, ($v -join ','))
        }
        Get-ChildItem -Path $c1.PSPath -Force | ForEach-Object {
            $c2 = $_
            Write-Output ("      [KEY] {0}" -f $c2.PSChildName)
            foreach ($n in $c2.GetValueNames()) {
                $t = $c2.GetValueKind($n)
                $v = $c2.GetValue($n)
                Write-Output ("          [VAL] {0} ({1}) = {2}" -f $n, $t, ($v -join ','))
            }
        }
    }
}

Write-Output "############ 1) HKLM machine-side TSF registration ############"
DumpTree 'HKLM:\SOFTWARE\Microsoft\inputmethod\Profiles' 'inputmethod Profiles (HKLM)'
DumpTree 'HKLM:\SOFTWARE\Microsoft\inputmethod\Categories\{B32AD1F3-3229-4DD4-8731-12E6DF6B6D4D}' 'inputmethod Category'
DumpTree 'HKLM:\SOFTWARE\Microsoft\CTF\InputProcessorProfile\{B32AD1F3-3229-4DD4-8731-12E6DF6B6D4D}' 'CTF InputProcessorProfile (HKLM)'
DumpTree 'HKLM:\SOFTWARE\Microsoft\CTF\Tip\{7A1B4C9E-2D3F-4E5A-9B6C-1D2E3F4A5B6C}' 'CTF Tip MarinIME (HKLM)'
DumpTree 'HKLM:\SOFTWARE\Microsoft\CTF\Tip\{00008075-6ACD-4AC0-81FD-AB1B5D133570}' 'CTF Tip MS-Pinyin (HKLM)'
DumpTree 'HKLM:\SOFTWARE\Microsoft\CTF\Tip\{81D4E9C9-1D3B-41BC-9E6C-4B40BF79E35E}' 'CTF Tip KeyboardLayoutProcess (HKLM)'

Write-Output ""
Write-Output "############ 2) HKCU user-side enabled profile list ############"
DumpTree 'HKCU:\Software\Microsoft\CTF\SortOrder' 'SortOrder root'
DumpTree 'HKCU:\Software\Microsoft\CTF\SortOrder\Language' 'SortOrder Language'
DumpTree 'HKCU:\Software\Microsoft\CTF\SortOrder\AssemblyItem' 'SortOrder AssemblyItem'
DumpTree 'HKCU:\Software\Microsoft\CTF\Assemblies' 'Assemblies'
DumpTree 'HKCU:\Software\Microsoft\CTF\Keyboard Layouts' 'Keyboard Layouts'
DumpTree 'HKCU:\Software\Microsoft\CTF\TIP' 'TIP (HKCU)'

Write-Output ""
Write-Output "############ 3) Machine keyboard layouts + preload ############"
Get-ChildItem 'HKLM:\SYSTEM\CurrentControlSet\Control\Keyboard Layouts' -Force | ForEach-Object {
    $p = Get-Item $_.PSPath
    $lang = $p.GetValue('Language')
    $disp = $p.GetValue('Display Name')
    Write-Output ("  {0}  Language=0x{1:X4}  Display=<{2}>" -f $_.PSChildName, $lang, $disp)
}
Write-Output "  --- Input Locale Preload (HKCU) ---"
$pl = Get-Item 'HKCU:\Control Panel\Input Locale'
foreach ($n in $pl.GetValueNames()) {
    if ($n -like 'Preload*') { Write-Output ("  {0} = {1}" -f $n, $pl.GetValue($n)) }
}
Write-Output "  --- Input Locale Preload (HKLM) ---"
$pl2 = Get-Item 'HKLM:\SYSTEM\CurrentControlSet\Control\Keyboard Layouts\Preload' -ErrorAction SilentlyContinue
if ($pl2) { foreach ($n in $pl2.GetValueNames()) { Write-Output ("  {0} = {1}" -f $n, $pl2.GetValue($n)) } } else { Write-Output "  (absent)" }
