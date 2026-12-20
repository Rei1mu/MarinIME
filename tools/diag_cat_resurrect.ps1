# Who resurrects the eight legacy CTF categories?
#
# Measured 2026-10-22: register.ps1 deletes them (confirmed by a Test-Path
# re-check), regsvr32's DllRegisterServer then registers 8 and prunes 8
# (confirmed in marin_debug.log), yet the registry holds 16 right after the
# script's own verification section. Something writes them back.
#
# The only steps between the DLL's prune and the verification are the ctfmon and
# explorer restarts, so the prime suspect is msctf flushing an in-memory category
# store on shutdown. This script isolates it:
#
#   1. count now
#   2. delete the eight
#   3. count          <- proves the delete works
#   4. kill ctfmon + explorer
#   5. count          <- 16 means the restart resurrects them; 8 means it does not
#
# Run:  python tools\elevate.py tools\diag_cat_resurrect.ps1

$ErrorActionPreference = 'Stop'
$clsid = '{7A1B4C9E-2D3F-4E5A-9B6C-1D2E3F4A5B6C}'

$legacy = @(
    '{534C48C1-0607-4098-A521-4FC899C73E90}',
    '{364215DA-75BC-11D7-A6EF-00065B84435C}',
    '{9B7BE3A9-E8AB-4D47-A8FE-254FA423436D}',
    '{7C6A82AE-B0D7-4F14-A745-14F28B009D61}',
    '{24AF3031-852D-40A2-BC09-8992898CE722}',
    '{565FB8D8-6BD4-4CA1-B223-0F2CCB8F4F96}',
    '{85F9794B-4D19-40D8-8864-4E747371A66D}',
    '{B95F181B-EA4C-4AF1-8056-7C321ABBB091}'
)

function Count-Cats($label) {
    $total = 0
    foreach ($hive in @('HKLM:\SOFTWARE', 'HKLM:\SOFTWARE\Wow6432Node')) {
        $p = "$hive\Microsoft\CTF\TIP\$clsid\Category\Category"
        if (Test-Path $p) {
            $n = (Get-ChildItem $p -ErrorAction SilentlyContinue | Measure-Object).Count
            $total += $n
            Write-Host ("{0,-34} {1,-14} {2}" -f $label, (Split-Path $hive -Leaf), $n)
        } else {
            Write-Host ("{0,-34} {1,-14} (absent)" -f $label, (Split-Path $hive -Leaf))
        }
    }
    Write-Host ("{0,-34} TOTAL         {1}" -f '', $total)
    return $total
}

Count-Cats '1. before delete'

foreach ($g in $legacy) {
    foreach ($hive in @('HKLM:\SOFTWARE', 'HKLM:\SOFTWARE\Wow6432Node')) {
        $base = "$hive\Microsoft\CTF\TIP\$clsid\Category"
        foreach ($k in @("$base\Category\$g\$clsid", "$base\Item\$clsid\$g")) {
            if (Test-Path $k) { Remove-Item $k -Recurse -Force -ErrorAction SilentlyContinue }
        }
    }
}
Write-Host '2. deleted the eight legacy categories'
$afterDelete = Count-Cats '3. after delete'

Write-Host '4. killing ctfmon and explorer ...'
Stop-Process -Name ctfmon -Force -ErrorAction SilentlyContinue
Start-Sleep -Seconds 3
Stop-Process -Name explorer -Force -ErrorAction SilentlyContinue
Start-Sleep -Seconds 6
$afterRestart = Count-Cats '5. after restart'

Write-Host ''
if ($afterRestart -gt $afterDelete) {
    Write-Host "VERDICT: the ctfmon/explorer restart RESURRECTS the categories" -ForegroundColor Yellow
    Write-Host "         -> the cleanup must run AFTER the restart, not before it."
} else {
    Write-Host "VERDICT: the restart does NOT resurrect them; something else does." -ForegroundColor Yellow
}
Get-Process ctfmon -ErrorAction SilentlyContinue | ForEach-Object { Write-Host "ctfmon restarted at $($_.StartTime)" }
