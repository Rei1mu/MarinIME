$ErrorActionPreference = 'Stop'

# Definitive machine-side TIP catalog registration for MarinIME.
# Mirrors the working Microsoft Pinyin / KeyboardLayoutProcess structure so
# the TSF manager can enumerate and activate our TIP.
#
#   HKLM:\SOFTWARE\Microsoft\CTF\Tip\{clsid}
#     Category
#       Category\{cap}\{clsid}      (10 capability GUIDs -> this CLSID)
#       Item\{clsid}                (Description + 10 empty cap subkeys)
#     LanguageProfile\{lang}\{clsid} (Description / Display Description / Enable)

$clsid = '{7A1B4C9E-2D3F-4E5A-9B6C-1D2E3F4A5B6C}'
$lang  = '0x00000404'   # zh-CN
$tipRoot = "HKLM:\SOFTWARE\Microsoft\CTF\Tip\$clsid"

# The 10 TIP capability GUIDs a working Pinyin-style TIP advertises.
$caps = @(
    '{046B8C80-1647-40F7-9B21-B93B81AABC1B}'
    '{13A016DF-560B-46CD-947A-4C3AF1E0E35D}'
    '{25504FB4-7BAB-4BC1-9C69-CF81890F0EF5}'
    '{34745C63-B2F0-4784-8B67-5E12C8701A31}'
    '{364215D9-75BC-11D7-A6EF-00065B84435C}'
    '{3AF314A2-D79F-4B1B-9992-15086D339B05}'
    '{49D2F9CE-1F5E-11D7-A6D3-00065B84435C}'
    '{49D2F9CF-1F5E-11D7-A6D3-00065B84435C}'
    '{74769EE9-4A66-4F9D-90D6-BF8B7C3EB461}'
    '{CCF05DD7-4A87-11D7-A6E2-00065B84435C}'
)

# Idempotent: wipe any stale skeleton so a half-written shape can't linger.
if (Test-Path -LiteralPath $tipRoot) {
    Write-Output "pre-existing entry removed: $tipRoot"
    Remove-Item -LiteralPath $tipRoot -Recurse -Force
}
New-Item -Path $tipRoot -Force | Out-Null

# --- Category\Category\{cap}\{clsid}  (capability map)
foreach ($cap in $caps) {
    New-Item -Path "$tipRoot\Category\Category\$cap\$clsid" -Force | Out-Null
}

# --- Category\Item\{clsid}  (Description + one empty cap subkey each)
$item = "$tipRoot\Category\Item\$clsid"
New-Item -Path $item -Force | Out-Null
Set-ItemProperty -LiteralPath $item -Name 'Description' -Value 'marin_tsf.dll' -Type String
foreach ($cap in $caps) {
    New-Item -Path "$item\$cap" -Force | Out-Null
}

# --- LanguageProfile\{lang}\{clsid}  (display + activation flag)
$lp = "$tipRoot\LanguageProfile\$lang\$clsid"
New-Item -Path $lp -Force | Out-Null
Set-ItemProperty -LiteralPath $lp -Name 'Description'         -Value 'MarinIME' -Type String
Set-ItemProperty -LiteralPath $lp -Name 'Display Description' -Value 'MarinIME' -Type String
Set-ItemProperty -LiteralPath $lp -Name 'Enable'              -Value 1          -Type DWord

Write-Output '===== verification dump ====='
function Dump-Reg($keyPath, $indent) {
    $k = Get-Item -LiteralPath $keyPath
    Write-Output ('{0}[KEY] {1}' -f ('  ' * $indent), $k.PSChildName)
    foreach ($n in $k.GetValueNames()) {
        $v = $k.GetValue($n); $t = $k.GetValueKind($n)
        Write-Output ('{0}    {1} : [{2}] = {3}' -f ('  ' * $indent), $n, $t, ($v -join ' '))
    }
    foreach ($c in $k.GetSubkeyNames()) { Dump-Reg (Join-Path $keyPath $c) ($indent + 1) }
}
Dump-Reg $tipRoot 0
Write-Output ''
Write-Output ('machine Tip CLSID count now: ' + (Get-Item 'HKLM:\SOFTWARE\Microsoft\CTF\Tip').GetSubkeyNames().Count)
