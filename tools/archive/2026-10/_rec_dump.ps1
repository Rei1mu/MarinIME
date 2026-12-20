$ErrorActionPreference = 'SilentlyContinue'

function Rec($path, $depth) {
    $indent = ('  ' * $depth)
    $root = Get-Item -Path $path
    if ($root) {
        $root.GetValueNames() | ForEach-Object {
            $t = $root.GetValueKind($_)
            $v = $root.GetValue($_)
            Write-Output ("{0}[VAL] {1} ({2}) = {3}" -f $indent, $_, $t, ($v -join ','))
        }
    }
    $kids = Get-ChildItem -Path $path -Force
    foreach ($k in $kids) {
        Write-Output ("{0}[KEY] {1}" -f $indent, $k.PSChildName)
        Rec $k.PSPath ($depth + 1)
    }
}

Write-Output "===== Assemblies\0x00000804 (recursed to bottom) ====="
Rec 'HKCU:\Software\Microsoft\CTF\Assemblies\0x00000804' 0

Write-Output ""
Write-Output "===== TIP\{81D4E9C9-...} (recursed to bottom) ====="
Rec 'HKCU:\Software\Microsoft\CTF\TIP\{81D4E9C9-1D3B-41BC-9E6C-4B40BF79E35E}' 0

Write-Output ""
Write-Output "===== Assemblies\0x00000409 (MarinIME target, recursed) ====="
Rec 'HKCU:\Software\Microsoft\CTF\Assemblies\0x00000409' 0

Write-Output ""
Write-Output "===== TIP\{7A1B4C9E-...} (MarinIME, recursed) ====="
Rec 'HKCU:\Software\Microsoft\CTF\TIP\{7A1B4C9E-2D3F-4E5A-9B6C-1D2E3F4A5B6C}' 0
