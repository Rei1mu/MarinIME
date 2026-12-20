$ErrorActionPreference='Stop'
$ours='{7A1B4C9E-2D3F-4E5A-9B6C-1D2E3F4A5B6C}'
$base="HKLM:\SOFTWARE\Microsoft\CTF\Tip\$ours"

# Capability GUIDs: the exact set Pinyin ({81d4e9c9-1d3b-41bc-...}) advertises.
$caps=@(
  '{046B8C80-1647-40F7-9B21-B93B81AABC1B}',
  '{13A016DF-560B-46CD-947A-4C3AF1E0E35D}',
  '{25504FB4-7BAB-4BC1-9C69-CF81890F0EF5}',
  '{34745C63-B2F0-4784-8B67-5E12C8701A31}',
  '{364215D9-75BC-11D7-A6EF-00065B84435C}',
  '{3AF314A2-D79F-4B1B-9992-15086D339B05}',
  '{49D2F9CE-1F5E-11D7-A6D3-00065B84435C}',
  '{49D2F9CF-1F5E-11D7-A6D3-00065B84435C}',
  '{74769EE9-4A66-4F9D-90D6-BF8B7C3EB461}',
  '{CCF05DD7-4A87-11D7-A6E2-00065B84435C}'
)

New-Item -Path $base -Force | Out-Null
New-Item -Path "$base\Category" -Force | Out-Null
New-Item -Path "$base\Category\Category" -Force | Out-Null
New-Item -Path "$base\Category\Item" -Force | Out-Null
foreach($c in $caps){ New-Item -Path "$base\Category\Category\$c" -Force | Out-Null }
New-Item -Path "$base\Category\Item\$ours" -Force | Out-Null
New-ItemProperty -Path "$base\Category\Item\$ours" -Name 'Description' -Value 'marin_tsf.dll' -Type String -Force | Out-Null
New-Item -Path "$base\LanguageProfile" -Force | Out-Null
New-Item -Path "$base\LanguageProfile\0x00000409" -Force | Out-Null
New-Item -Path "$base\LanguageProfile\0x00000409\$ours" -Force | Out-Null
New-ItemProperty -Path "$base\LanguageProfile\0x00000409\$ours" -Name 'Description' -Value 'MarinIME' -Type String -Force | Out-Null
New-ItemProperty -Path "$base\LanguageProfile\0x00000409\$ours" -Name 'Display Description' -Value 'MarinIME' -Type String -Force | Out-Null
New-ItemProperty -Path "$base\LanguageProfile\0x00000409\$ours" -Name 'Enable' -Value 1 -Type DWord -Force | Out-Null
Write-Output "machine catalog written under $base"

# Per-user enablement (already present; force it on).
$cu="HKCU:\Software\Microsoft\CTF\TIP\$ours\LanguageProfile\0x00000409\$ours"
if(-not (Test-Path $cu)){ New-Item -Path $cu -Force | Out-Null }
New-ItemProperty -Path $cu -Name 'Enable' -Value 1 -Type DWord -Force | Out-Null
Write-Output "per-user Enable=1 set"

# Restart ctfmon so it re-enumerates the Tip catalog.
$p=Get-Process -Name ctfmon -ErrorAction SilentlyContinue
if($p){ $p.Kill(); Write-Output "ctfmon killed (pid $($p.Id))" } else { Write-Output "ctfmon not running" }
Start-Sleep -Seconds 6
$p2=Get-Process -Name ctfmon -ErrorAction SilentlyContinue
if($p2){ Write-Output "ctfmon restarted (pid $($p2.Id))" } else { Write-Output "ctfmon NOT restarted yet" }

function DumpKey([string]$Path,[int]$Depth){
    if($Depth -gt 4){return}
    $key=Get-Item -LiteralPath $Path
    if(-not $key){Write-Output ("[MISSING] {0}" -f $Path);return}
    $pad='  ' * $Depth
    Write-Output ("{0}[KEY] {1}" -f $pad,$key.PSChildName)
    foreach($v in $key.GetValueNames()){ Write-Output ("{0}  [VAL] {1} = {2}" -f $pad,$v,($key.GetValue($v) -join ',')) }
    foreach($c in $key.GetSubkeyNames()){ DumpKey (Join-Path $Path $c) ($Depth+1) }
}
Write-Output "===== VERIFY machine catalog ====="
DumpKey $base 0
Write-Output ""
Write-Output "===== VERIFY per-user TIP ====="
DumpKey "HKCU:\Software\Microsoft\CTF\TIP\$ours" 0
Write-Output ""
if($p2){
    $m=$p2.Modules | Where-Object { $_.ModuleName -like '*marin*' }
    if($m){ Write-Output "ctfmon loaded module: $($m.FullName)" } else { Write-Output "ctfmon has not loaded our DLL (it loads a TIP on first activation)" }
}
