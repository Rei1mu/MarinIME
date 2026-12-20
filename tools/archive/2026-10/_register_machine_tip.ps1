$ErrorActionPreference = 'Stop'

# Identity (lowercase, mirroring Pinyin's machine-entry case convention)
$clsid = '{7a1b4c9e-2d3f-4e5a-9b6c-1d2e3f4a5b6c}'
$lang  = '0x00000409'          # en-US, matches register.reg / per-user
$tipRoot = "HKLM:\SOFTWARE\Microsoft\CTF\Tip\$clsid"

# The 10 TIP capability GUIDs Pinyin registers (tfs.h TIP capabilities).
$caps = @(
    '{046B8C80-1647-40F7-9B21-B93B81AABC1B}'
    '{13A016DF-560B-46CD-947A-4C3AF1E0E35D}'
    '{25504FB4-7BAB-4BC1-9C69-CF81890F0EF5}'
    '{34745C63-B2F0-4784-8B67-5E12C8701A31}'
    '{364215D9-75BC-11D7-A6EF-00065B84435C}'
    '{3AF314A2-D79F-4B1B-9992-15086D339B05}'
    '{49D2F9CE-1F5E-11D7-A6D3-00065B84435C}'
    '{49D2F9CF-1F5E-11D7-A6D3-00065B84435C}'
    '{74769ee9-4a66-4f9d-90d6-bf8b7c3eb461}'
    '{CCF05DD7-4A87-11D7-A6E2-00065B84435C}'
)

# Idempotent: rebuild the CLSID entry from scratch so a stale shape can't linger.
if (Test-Path -LiteralPath $tipRoot) {
    Write-Output "pre-existing entry removed: $tipRoot"
    Remove-Item -LiteralPath $tipRoot -Recurse -Force
}
New-Item -Path $tipRoot -Force | Out-Null

# --- Category\Category\{cap}\{clsid}  (capability map: each cap -> this CLSID)
foreach ($cap in $caps) {
    $p = "$tipRoot\Category\Category\$cap\$clsid"
    New-Item -Path $p -Force | Out-Null
}

# --- Category\Item\{clsid}  (Description + one empty cap subkey each)
$item = "$tipRoot\Category\Item\$clsid"
New-Item -Path $item -Force | Out-Null
Set-ItemProperty -LiteralPath $item -Name 'Description' -Value 'marin_tsf.dll' -Type String
foreach ($cap in $caps) {
    New-Item -Path "$item\$cap" -Force | Out-Null
}

# --- LanguageProfile\{langid}\{clsid}  (display + activation flag)
$lp = "$tipRoot\LanguageProfile\$lang\$clsid"
New-Item -Path $lp -Force | Out-Null
Set-ItemProperty -LiteralPath $lp -Name 'Description'         -Value 'MarinIME' -Type String
Set-ItemProperty -LiteralPath $lp -Name 'Display Description' -Value 'MarinIME' -Type String
Set-ItemProperty -LiteralPath $lp -Name 'Enable'              -Value 0          -Type DWord
# IconFile/IconIndex intentionally omitted (no icon resource; Pinyin points at a
# shared input.dll icon. Absence is valid and keeps the entry minimal).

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
Write-Output ("machine Tip CLSID count now: " + (Get-Item 'HKLM:\SOFTWARE\Microsoft\CTF\Tip').GetSubkeyNames().Count)
