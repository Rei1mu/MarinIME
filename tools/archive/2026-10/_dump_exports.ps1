$ErrorActionPreference = 'Stop'
$dll = 'D:\dev\MarinIME\zig-out\bin\marin_tsf.dll'
$b = [System.IO.File]::ReadAllBytes($dll)
function U16([byte[]]$x,[long]$o){ [long][BitConverter]::ToUInt16($x,[int]$o) }
function U32([byte[]]$x,[long]$o){ [long][BitConverter]::ToUInt32($x,[int]$o) }

$pe      = [long](U32 $b 0x3C)
$coff    = [long]($pe + 4)
$numSec  = [long](U16 $b ($coff + 2))
$optSize = [long](U16 $b ($coff + 16))
$opt     = [long]($coff + 20)
$magic   = [long](U16 $b $opt)
if ($magic -eq 0x10b) { $dd = [long]($opt + 96) } else { $dd = [long]($opt + 112) }
$expRVA  = [long](U32 $b $dd)
$sec     = [long]($opt + $optSize)
$sections = New-Object System.Collections.Generic.List[object]
for ([long]$i=0; $i -lt $numSec; $i++) {
    $s = [long]($sec + $i*40)
    $sections.Add(@{ va=[long](U32 $b ($s+12)); vsize=[long](U32 $b ($s+16)); raw=[long](U32 $b ($s+20)) })
}
function RvaToOff([long]$rva) {
    foreach ($st in $sections) {
        if ($rva -ge $st.va -and $rva -lt ($st.va + [Math]::Max([int]$st.vsize,1))) { return [long]($st.raw + ($rva - $st.va)) }
    }
    return -1L
}
$eoff = RvaToOff $expRVA
if ($eoff -lt 0) { Write-Output "no export dir (RVA 0x{0:X})" -f $expRVA; exit 1 }

$base     = [long](U32 $b ($eoff+0x10))
$numFuncs = [long](U32 $b ($eoff+0x14))
$numNames = [long](U32 $b ($eoff+0x18))
$addrFunc = [long](U32 $b ($eoff+0x1C))
$addrName = [long](U32 $b ($eoff+0x20))
$addrOrd  = [long](U32 $b ($eoff+0x24))
Write-Output ("Base={0}  NumFunctions={1}  NumNames={2}" -f $base,$numFuncs,$numNames)
if ($numNames -gt 200) { Write-Output "too many names -> parse error"; exit 1 }

function ReadNameAtRva([long]$rva) {
    $o = RvaToOff $rva
    $n=''; [long]$j=$o
    while ($b[[int]$j] -ne 0) { $n += [char]$b[[int]$j]; $j++ }
    return $n
}
Write-Output ""
Write-Output "=== named exports ==="
for ([long]$i=0; $i -lt $numNames; $i++) {
    $name = ReadNameAtRva (U32 $b (RvaToOff $addrName + $i*4))
    $ord  = [long]((U16 $b (RvaToOff $addrOrd + $i*2)) + $base)
    Write-Output ("  ord {0,3}  {1}" -f $ord, $name)
}
Write-Output "done"
