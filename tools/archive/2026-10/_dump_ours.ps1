$ErrorActionPreference='SilentlyContinue'
function DumpKey([string]$Path,[int]$Depth){
    if($Depth -gt 4){return}
    $key=Get-Item $Path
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
$ours='{7A1B4C9E-2D3F-4E5A-9B6C-1D2E3F4A5B6C}'
Write-Output "===== HKLM Tip ours (full) ====="
DumpKey "HKLM:\SOFTWARE\Microsoft\CTF\Tip\$ours" 0
Write-Output ""
Write-Output "===== HKLM InputProcessorProfile ours ====="
DumpKey "HKLM:\SOFTWARE\Microsoft\CTF\InputProcessorProfile\B32AD1F3-3229-4DD4-8731-12E6DF6B6D4D\$ours" 0
