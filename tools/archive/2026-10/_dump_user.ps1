$ErrorActionPreference = 'SilentlyContinue'
function Dump-Reg($keyPath, $indent) {
    $k = Get-Item -LiteralPath $keyPath
    Write-Output ('{0}[KEY] {1}' -f ('  ' * $indent), $k.PSChildName)
    foreach ($n in $k.GetValueNames()) {
        $v = $k.GetValue($n)
        $t = $k.GetValueKind($n)
        Write-Output ('{0}    {1} : [{2}] = {3}' -f ('  ' * $indent), $n, $t, ($v -join ' '))
    }
    foreach ($c in $k.GetSubkeyNames()) {
        Dump-Reg (Join-Path $keyPath $c) ($indent + 1)
    }
}
$pin  = '{81D4E9C9-1D3B-41BC-9E6C-4B40BF79E35E}'
$ours = '{7A1B4C9E-2D3F-4E5A-9B6C-1D2E3F4A5B6C}'
$tip = 'HKCU:\Software\Microsoft\CTF\TIP'
Write-Output "===== per-user TIP: all CLSIDs ====="
Write-Output ("root exists: " + (Test-Path -LiteralPath $tip))
if (Test-Path -LiteralPath $tip) {
    $k = Get-Item -LiteralPath $tip
    foreach ($c in $k.GetSubkeyNames()) { Write-Output "  $c" }
}
Write-Output ''
Write-Output "===== PINYIN per-user TIP (full) ====="
if (Test-Path -LiteralPath (Join-Path $tip $pin)) { Dump-Reg (Join-Path $tip $pin) 0 } else { Write-Output "MISSING" }
Write-Output ''
Write-Output "===== OURS per-user TIP (full) ====="
if (Test-Path -LiteralPath (Join-Path $tip $ours)) { Dump-Reg (Join-Path $tip $ours) 0 } else { Write-Output "MISSING" }
Write-Output ''
Write-Output "===== per-user InputProcessorProfile (if any) ====="
$uipp = 'HKCU:\Software\Microsoft\CTF\InputProcessorProfile'
Write-Output ("exists: " + (Test-Path -LiteralPath $uipp))
if (Test-Path -LiteralPath $uipp) { Dump-Reg $uipp 0 }
