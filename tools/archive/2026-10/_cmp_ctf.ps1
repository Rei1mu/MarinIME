$ErrorActionPreference='SilentlyContinue'
function DumpKey([string]$Path,[int]$Depth){
    if($Depth -gt 5){return}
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
$pin='{81D4E9C9-1736-4F3E-BD9D-18EB213589FF}'
$ours='{7A1B4C9E-2D3F-4E5A-9B6C-1D2E3F4A5B6C}'
Write-Output "===== HKLM CTF\Tip: all children ====="
Get-ChildItem 'HKLM:\SOFTWARE\Microsoft\CTF\Tip' | Select-Object -ExpandProperty PSChildName
Write-Output ""
Write-Output "===== Pinyin Tip (full) ====="
DumpKey "HKLM:\SOFTWARE\Microsoft\CTF\Tip\$pin" 0
Write-Output ""
Write-Output "===== OURS Tip (full) ====="
DumpKey "HKLM:\SOFTWARE\Microsoft\CTF\Tip\$ours" 0
Write-Output ""
Write-Output "===== HKLM InputProcessorProfile: categories ====="
$cats=(Get-ChildItem 'HKLM:\SOFTWARE\Microsoft\CTF\InputProcessorProfile' | Select-Object -ExpandProperty PSChildName)
$cats
foreach($cat in $cats){
    Write-Output "===== category $cat : profiles ====="
    Get-ChildItem "HKLM:\SOFTWARE\Microsoft\CTF\InputProcessorProfile\$cat" | Select-Object -ExpandProperty PSChildName
}
Write-Output ""
foreach($cat in $cats){
    if(Test-Path "HKLM:\SOFTWARE\Microsoft\CTF\InputProcessorProfile\$cat\$pin"){
        Write-Output "===== Pinyin profile entry under $cat ====="
        DumpKey "HKLM:\SOFTWARE\Microsoft\CTF\InputProcessorProfile\$cat\$pin" 0
    }
}
Write-Output ""
foreach($cat in $cats){
    if(Test-Path "HKLM:\SOFTWARE\Microsoft\CTF\InputProcessorProfile\$cat\$ours"){
        Write-Output "===== OURS profile entry under $cat ====="
        DumpKey "HKLM:\SOFTWARE\Microsoft\CTF\InputProcessorProfile\$cat\$ours" 0
    }
}
Write-Output ""
Write-Output "===== HKCU CTF\TIP: all children ====="
Get-ChildItem 'HKCU:\Software\Microsoft\CTF\TIP' | Select-Object -ExpandProperty PSChildName
Write-Output ""
Write-Output "===== HKCU TIP\ours (full) ====="
DumpKey "HKCU:\Software\Microsoft\CTF\TIP\$ours" 0
Write-Output ""
Write-Output "===== HKCU TIP\pinyin (full) ====="
DumpKey "HKCU:\Software\Microsoft\CTF\TIP\$pin" 0
Write-Output ""
Write-Output "===== HKCU InputProcessorProfile: categories ====="
$ucats=(Get-ChildItem 'HKCU:\Software\Microsoft\CTF\InputProcessorProfile' | Select-Object -ExpandProperty PSChildName)
$ucats
foreach($cat in $ucats){
    Write-Output "--- $cat"
    Get-ChildItem "HKCU:\Software\Microsoft\CTF\InputProcessorProfile\$cat" | Select-Object -ExpandProperty PSChildName
}
