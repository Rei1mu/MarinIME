$ErrorActionPreference = 'Stop'
$out = New-Object System.Text.StringBuilder

$tip  = '{7A1B4C9E-2D3F-4E5A-9B6C-1D2E3F4A5B6C}'
$lang = '0x00000409'
$hklm = 'HKLM:\SOFTWARE\Microsoft\CTF\Tip'

[void]$StringBuilder.AppendLine("before: exists = $(Test-Path "$hklm\$tip")")

# Mirror the per-user structure into HKLM.
$tipKey  = "$hklm\$tip"
$langKey = "$tipKey\LanguageProfile\$lang"
$imeKey  = "$langKey\$tip"

if (-not (Test-Path $tipKey))  { New-Item -Path $tipKey  -Force | Out-Null }
if (-not (Test-Path $langKey)) { New-Item -Path $langKey -Force | Out-Null }
if (-not (Test-Path $imeKey))  { New-Item -Path $imeKey  -Force | Out-Null }

Set-ItemProperty -Path $imeKey -Name 'Enable' -Value 1 -Type DWord

[void]$StringBuilder.AppendLine("after: exists = $(Test-Path $tipKey)")

# Verify by re-reading.
Get-ItemProperty -Path $imeKey | ForEach-Object {
    [void]$StringBuilder.AppendLine("  Enable = $($_.Enable)")
}

# Count machine CLSIDs now.
$count = @(Get-ChildItem $hklm).Count
[void]$StringBuilder.AppendLine("machine CLSID count now: $count (was 20)")

Set-Content -Path 'D:\dev\MarinIME\_register_machine.txt' -Value $StringBuilder.ToString() -Encoding UTF8
Write-Host (Get-Content 'D:\dev\MarinIME\_register_machine.txt' -Raw)
