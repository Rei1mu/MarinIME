$ErrorActionPreference = 'Continue'
Write-Output '=== HKLM\SOFTWARE\Classes\CLSID ==='
Test-Path 'HKLM:\SOFTWARE\Classes\CLSID\{7A1B4C9E-2D3F-4E5A-9B6C-1D2E3F4A5B6C}'
Write-Output '=== HKCU\Software\Classes\CLSID ==='
Test-Path 'HKCU:\Software\Classes\CLSID\{7A1B4C9E-2D3F-4E5A-9B6C-1D2E3F4A5B6C}'
Write-Output '=== HKCR CLSID (union) ==='
Test-Path 'HKCR:\CLSID\{7A1B4C9E-2D3F-4E5A-9B6C-1D2E3F4A5B6C}'
Write-Output '=== HKCR InprocServer32 ==='
Test-Path 'HKCR:\CLSID\{7A1B4C9E-2D3F-4E5A-9B6C-1D2E3F4A5B6C}\InprocServer32'
if (Test-Path 'HKCR:\CLSID\{7A1B4C9E-2D3F-4E5A-9B6C-1D2E3F4A5B6C}') {
    $i = Get-ItemProperty 'HKCR:\CLSID\{7A1B4C9E-2D3F-4E5A-9B6C-1D2E3F4A5B6C}\InprocServer32' -ErrorAction SilentlyContinue
    if ($i) { Write-Output ('dll = ' + $i.'(default)'); Write-Output ('threading = ' + $i.ThreadingModel) } else { Write-Output '  InprocServer32 absent' }
}
