$ErrorActionPreference = 'SilentlyContinue'

function DeepDump($path, $label) {
    Write-Output ""
    Write-Output ("=== {0} : {1} ===" -f $label, $path)
    if (-not (Test-Path $path)) { Write-Output "  (absent)"; return }
    $all = Get-ChildItem -Path $path -Recurse -Force
    # values on the root key
    $root = Get-Item -Path $path
    $root.GetValueNames() | ForEach-Object {
        $t = $root.GetValueKind($_)
        Write-Output ("  [VAL] {0} ({1}) = {2}" -f $_, $t, ($root.GetValue($_) -join ','))
    }
    # children
    $kids = Get-ChildItem -Path $path -Force
    foreach ($k in $kids) {
        Write-Output ("  [KEY] {0}" -f $k.PSChildName)
        $k.GetValueNames() | ForEach-Object {
            $t = $k.GetValueKind($_)
            Write-Output ("      [VAL] {0} ({1}) = {2}" -f $_, $t, ($k.GetValue($_) -join ','))
        }
        $k2 = Get-ChildItem -Path $k.PSPath -Force
        foreach ($g in $k2) {
            Write-Output ("      [KEY] {0}" -f $g.PSChildName)
            $g.GetValueNames() | ForEach-Object {
                $t = $g.GetValueKind($_)
                Write-Output ("          [VAL] {0} ({1}) = {2}" -f $_, $t, ($g.GetValue($_) -join ','))
            }
        }
    }
}

Write-Output "############ A) Assemblies - which languages have assemblies ############"
Get-ChildItem 'HKCU:\Software\Microsoft\CTF\Assemblies' -Force | ForEach-Object {
    Write-Output ("  language hex: {0}" -f $_.PSChildName)
    Get-ChildItem $_.PSPath -Force | ForEach-Object { Write-Output ("     assembly guid: {0}" -f $_.PSChildName) }
}

Write-Output ""
Write-Output "############ B) Real working Chinese IME TIP structure ############"
DeepDump 'HKCU:\Software\Microsoft\CTF\TIP\{81D4E9C9-1D3B-41BC-9E6C-4B40BF79E35E}' 'TIP ChineseIME'

Write-Output ""
Write-Output "############ C) Real assembly 0x00000804 full ############"
DeepDump 'HKCU:\Software\Microsoft\CTF\Assemblies\0x00000804' 'Assemblies 0x00000804'

Write-Output ""
Write-Output "############ D) What the script wrote for MarinIME (to fix) ############"
DeepDump 'HKCU:\Software\Microsoft\CTF\TIP\{7A1B4C9E-2D3F-4E5A-9B6C-1D2E3F4A5B6C}' 'TIP MarinIME'
DeepDump 'HKCU:\Software\Microsoft\CTF\Assemblies\0x00000409' 'Assemblies 0x00000409'

Write-Output ""
Write-Output "############ E) SortOrder Language + AssemblyItem ############"
DeepDump 'HKCU:\Software\Microsoft\CTF\SortOrder\Language' 'SortOrder Language'
DeepDump 'HKCU:\Software\Microsoft\CTF\SortOrder\AssemblyItem' 'SortOrder AssemblyItem'
