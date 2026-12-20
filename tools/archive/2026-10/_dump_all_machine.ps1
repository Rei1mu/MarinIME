$ErrorActionPreference = 'Stop'
$out = @()
function Dump-Reg([string]$Key, [int]$Depth) {
    $pad = ' ' * ($Depth * 2)
    $name = Split-Path -Leaf $Key
    $out += "$pad< $name >"
    try {
        $props = Get-ItemProperty -Path $Key -ErrorAction Stop
        $props.PSObject.Properties | Where-Object { $_.Name -notin 'PSPath','PSParentPath','PSChildName','PSDrive','PSProvider' } |
            ForEach-Object { $out += "$pad    $($_.Name) = $(($_.Value -join ','))" }
    } catch {}
    Get-ChildItem -Path $Key -ErrorAction SilentlyContinue | ForEach-Object { Dump-Reg $_.PSPath ($Depth + 1) }
}
foreach ($clsid in (Get-ChildItem 'HKLM:\SOFTWARE\Microsoft\CTF\Tip').Name) {
    $out += "########## $clsid ##########"
    Dump-Reg "HKLM:\SOFTWARE\Microsoft\CTF\Tip\$clsid" 0
}
$out | Out-File 'D:\dev\MarinIME\_dump_all_machine.txt' -Encoding utf8
Write-Host "done: $($out.Count) lines"
