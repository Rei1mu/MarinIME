$ErrorActionPreference = 'Continue'
Write-Output '=== HKLM CLSID children matching 7A1B4C9E ==='
Get-ChildItem 'HKLM:\SOFTWARE\Classes\CLSID' -ErrorAction SilentlyContinue | Where-Object { $_.PSChildName -like '*7A1B4C9E*' } | ForEach-Object {
    $n = $_.PSChildName
    Write-Output ('name: [' + $n + '] len=' + $n.Length)
    Write-Output ('bytes: ' + (($n.ToCharArray() | ForEach-Object { $_.ToString('X2') }) -join ' '))
}
Write-Output ''
Write-Output '=== HKCR CLSID children matching 7A1B4C9E ==='
Get-ChildItem 'HKCR:\CLSID' -ErrorAction SilentlyContinue | Where-Object { $_.PSChildName -like '*7A1B4C9E*' } | ForEach-Object {
    $n = $_.PSChildName
    Write-Output ('name: [' + $n + '] len=' + $n.Length)
    Write-Output ('bytes: ' + (($n.ToCharArray() | ForEach-Object { $_.ToString('X2') }) -join ' '))
}
Write-Output ''
Write-Output '=== HKLM InprocServer32 detail ==='
if (Test-Path 'HKLM:\SOFTWARE\Classes\CLSID\{7A1B4C9E-2D3F-4E5A-9B6C-1D2E3F4A5B6C}\InprocServer32') {
    $i = Get-ItemProperty 'HKLM:\SOFTWARE\Classes\CLSID\{7A1B4C9E-2D3F-4E5A-9B6C-1D2E3F4A5B6C}\InprocServer32'
    Write-Output ('dll = ' + $i.'(default)')
    Write-Output ('threading = ' + $i.ThreadingModel)
} else { Write-Output '  InprocServer32 absent under HKLM' }
Write-Output ''
Write-Output '=== HKLM CLSID parent detail ==='
$p = Get-ItemProperty 'HKLM:\SOFTWARE\Classes\CLSID\{7A1B4C9E-2D3F-4E5A-9B6C-1D2E3F4A5B6C}'
Write-Output ('(default) = ' + $p.'(default)')
