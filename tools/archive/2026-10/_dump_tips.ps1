$ErrorActionPreference='SilentlyContinue'
function DumpKey([string]$Path,[int]$Depth){
    if($Depth -gt 3){return}
    $key=Get-Item -LiteralPath $Path
    if(-not $key){Write-Output ("[MISSING] {0}" -f $Path);return}
    $pad='  ' * $Depth
    Write-Output ("{0}[KEY] {1}" -f $pad,$key.PSChildName)
    foreach($v in $key.GetValueNames()){
        $t=$key.GetValueKind($v)
        Write-Output ("{0}  [VAL] {1} ({2}) = {3}" -f $pad,$v,$t,($key.GetValue($v) -join ','))
    }
    foreach($c in $key.GetSubkeyNames()){
        DumpKey (Join-Path $Path $c) ($Depth+1)
    }
}
Write-Output "===== HKLM CTF\Tip: every entry (values + subkeys) ====="
foreach($c in (Get-ChildItem 'HKLM:\SOFTWARE\Microsoft\CTF\Tip').PSChildName){
    DumpKey "HKLM:\SOFTWARE\Microsoft\CTF\Tip\$c" 0
    Write-Output ""
}
Write-Output "===== HKCU TIP pinyin (full) ====="
DumpKey "HKCU:\Software\Microsoft\CTF\TIP\{81D4E9C9-1D3B-41BC-9E6C-4B40BF79E35E}" 0
Write-Output ""
Write-Output "===== HKLM inputmethod\Categories (all) ====="
Get-ChildItem 'HKLM:\SOFTWARE\Microsoft\inputmethod\Categories' | Select-Object -ExpandProperty PSChildName
Write-Output ""
Write-Output "===== HKLM inputmethod\Profiles (all, full) ====="
foreach($c in (Get-ChildItem 'HKLM:\SOFTWARE\Microsoft\inputmethod\Profiles').PSChildName){
    DumpKey "HKLM:\SOFTWARE\Microsoft\inputmethod\Profiles\$c" 0
    Write-Output ""
}
