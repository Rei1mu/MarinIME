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
$ipp = 'HKLM:\SOFTWARE\Microsoft\CTF\InputProcessorProfile'
Write-Output "===== InputProcessorProfile categories ====="
Write-Output ("root exists: " + (Test-Path -LiteralPath $ipp))
if (Test-Path -LiteralPath $ipp) {
    $k = Get-Item -LiteralPath $ipp
    foreach ($c in $k.GetSubkeyNames()) {
        Write-Output "category: $c  (profiles: $($k.(Join-Path 'InputProcessorProfile' $c).GetSubkeyNames().Count 2>$null))"
    }
}
Write-Output ''
Write-Output '===== FULL InputProcessorProfile tree (depth-limited) ====='
if (Test-Path -LiteralPath $ipp) { Dump-Reg $ipp 0 }
Write-Output ''
Write-Output '===== legacy inputmethod store ====='
foreach ($p in @(
    'HKLM:\SOFTWARE\Microsoft\inputmethod\Categories\{B32AD1F3-3229-4DD4-8731-12E6DF6B6D4D}',
    'HKLM:\SOFTWARE\Microsoft\inputmethod\Profiles\{7A1B4C9E-2D3F-4E5A-9B6C-1D2E3F4A5B6C}',
    'HKLM:\SOFTWARE\Microsoft\inputmethod\Profiles\{81D4E9C9-1D3B-41BC-9E6C-4B40BF79E35E}',
    'HKLM:\SOFTWARE\Microsoft\inputmethod\Profiles\{FA550B04-5AD7-411f-A5AC-CA038EC515D7}'
)) {
    Write-Output ("exists {0} : {1}" -f (Test-Path -LiteralPath $p), $p)
    if (Test-Path -LiteralPath $p) { Dump-Reg $p 0 }
    Write-Output '---'
}
