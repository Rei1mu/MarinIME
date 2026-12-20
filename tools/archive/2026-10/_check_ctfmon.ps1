$ErrorActionPreference = 'SilentlyContinue'

$tipKey = 'HKLM:\SOFTWARE\Microsoft\CTF\Tip\{7A1B4C9E-2D3F-4E5A-9B6C-1D2E3F4A5B6C}'
Write-Host "=== Registry Check ==="
if (Test-Path $tipKey) {
    Write-Host "Tip key exists: $(Get-Item $tipKey | Select-Object -ExpandProperty PSPath)"
    Write-Host "Category: $(Get-ItemProperty -Path (Join-Path $tipKey 'Category') -ErrorAction SilentlyContinue)"
    Write-Host "Item: $(Get-ItemProperty -Path (Join-Path $tipKey 'Item') -ErrorAction SilentlyContinue)"
    $profiles = Get-ChildItem (Join-Path $tipKey 'LanguageProfile') -ErrorAction SilentlyContinue
    foreach ($p in $profiles) {
        Write-Host "  Profile: $($p.Name)"
    }
} else {
    Write-Host "Tip key NOT found"
}

Write-Host ""
Write-Host "=== ctfmon Process ==="
$ctfmon = Get-Process ctfmon -ErrorAction SilentlyContinue
if ($ctfmon) {
    Write-Host "ctfmon PID: $($ctfmon.Id)"
    $modules = $ctfmon.Modules | Where-Object { $_.ModuleName -like '*marin*' }
    if ($modules) {
        Write-Host "marin_tsf.dll LOADED in ctfmon"
    } else {
        Write-Host "marin_tsf.dll NOT loaded in ctfmon"
    }
} else {
    Write-Host "ctfmon not running"
}

Write-Host ""
Write-Host "=== All processes with marin_tsf.dll ==="
$all = Get-Process | Where-Object { $_.Modules.ModuleName -like '*marin_tsf*' }
if ($all) {
    foreach ($p in $all) {
        Write-Host "  $($p.ProcessName) (PID $($p.Id))"
    }
} else {
    Write-Host "  None found"
}
