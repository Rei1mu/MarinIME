$ErrorActionPreference = 'Stop'
$clsid = '{7A1B4C9E-2D3F-4E5A-9B6C-1D2E3F4A5B6C}'
$lang  = '0x00000804'   # zh-CN (this system maps 0x0804 to Simplified Chinese)
$dll   = 'D:\dev\MarinIME\zig-out\bin\marin_tsf.dll'
$tipRoot = "HKLM:\SOFTWARE\Microsoft\CTF\Tip\$clsid"
$cuRoot  = "HKCU:\SOFTWARE\Microsoft\CTF\Tip\$clsid"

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

# --- Wipe stale entries ---
foreach ($root in @($tipRoot, $cuRoot)) {
    if (Test-Path -LiteralPath $root) {
        Write-Output "removing stale: $root"
        Remove-Item -LiteralPath $root -Recurse -Force
    }
}

# --- HKLM: machine-side TIP catalog ---
New-Item -Path $tipRoot -Force | Out-Null
foreach ($cap in $caps) {
    New-Item -Path "$tipRoot\Category\Category\$cap\$clsid" -Force | Out-Null
}
$item = "$tipRoot\Category\Item\$clsid"
New-Item -Path $item -Force | Out-Null
Set-ItemProperty -LiteralPath $item -Name 'Description' -Value 'MarinIME' -Type String
foreach ($cap in $caps) {
    New-Item -Path "$item\$cap" -Force | Out-Null
}
$lp = "$tipRoot\LanguageProfile\$lang\$clsid"
New-Item -Path $lp -Force | Out-Null
Set-ItemProperty -LiteralPath $lp -Name 'Description'         -Value 'MarinIME' -Type String
Set-ItemProperty -LiteralPath $lp -Name 'Display Description' -Value 'MarinIME' -Type String
Set-ItemProperty -LiteralPath $lp -Name 'Enable'              -Value 1          -Type DWord

# --- HKCU: per-user language profile (Enable=1 tells TSF to load this TIP) ---
$cuLp = "$cuRoot\LanguageProfile\$lang\$clsid"
New-Item -Path $cuLp -Force | Out-Null
Set-ItemProperty -LiteralPath $cuLp -Name 'Enable' -Value 1 -Type DWord

Write-Output '===== done ====='
Write-Output "HKLM Tip: $tipRoot"
Write-Output "HKCU LP:  $cuLp (Enable=1)"
