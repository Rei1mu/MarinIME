$ErrorActionPreference = 'Stop'
$pin  = '{81D4E9C9-1D3B-41BC-9E6C-4B40BF79E35E}'
$ours = '{7A1B4C9E-2D3F-4E5A-9B6C-1D2E3F4A5B6C}'
$cat  = '{B32AD1F3-3229-4DD4-8731-12E6DF6B6D4D}'
$base = 'HKLM:\SOFTWARE\Microsoft\CTF'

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

Write-Output '===== machine Tip directory: all CLSIDs ====='
$tipRoot = Join-Path $base 'Tip'
Write-Output ("root exists: " + (Test-Path -LiteralPath $tipRoot))
if (Test-Path -LiteralPath $tipRoot) {
    $k = Get-Item -LiteralPath $tipRoot
    Write-Output ("count: " + $k.GetSubkeyNames().Count)
    foreach ($c in $k.GetSubkeyNames()) { Write-Output "  $c" }
}

Write-Output ''
Write-Output "===== PINYIN machine Tip entry (full tree, mirror this) ====="
$pinTip = Join-Path $tipRoot $pin
if (Test-Path -LiteralPath $pinTip) { Dump-Reg $pinTip 0 } else { Write-Output "PINYIN Tip entry MISSING" }

Write-Output ''
Write-Output "===== OURS machine Tip entry (expect missing) ====="
$ourTip = Join-Path $tipRoot $ours
if (Test-Path -LiteralPath $ourTip) { Dump-Reg $ourTip 0 } else { Write-Output "OURS Tip entry MISSING" }

Write-Output ''
Write-Output "===== InputProcessorProfile store ====="
$ipp = Join-Path $base "InputProcessorProfile\$cat"
Write-Output ("category key exists: " + (Test-Path -LiteralPath $ipp))
if (Test-Path -LiteralPath $ipp) {
    Dump-Reg (Join-Path $ipp $pin) 0
    Write-Output '---'
    if (Test-Path -LiteralPath (Join-Path $ipp $ours)) { Dump-Reg (Join-Path $ipp $ours) 0 } else { Write-Output "OURS InputProcessorProfile entry MISSING" }
}

Write-Output ''
Write-Output "===== register.reg-written keys (inputmethod) ====="
foreach ($p in @(
    'HKLM:\SOFTWARE\Microsoft\inputmethod\Categories\{B32AD1F3-3229-4DD4-8731-12E6DF6B6D4D}',
    "HKLM:\SOFTWARE\Microsoft\inputmethod\Profiles\$ours",
    "HKLM:\SOFTWARE\Microsoft\inputmethod\Profiles\$pin"
)) {
    Write-Output ("exists {0} : {1}" -f (Test-Path -LiteralPath $p), $p)
    if (Test-Path -LiteralPath $p) { Dump-Reg $p 0 }
    Write-Output '---'
}
