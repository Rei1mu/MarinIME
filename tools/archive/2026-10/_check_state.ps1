$ErrorActionPreference = 'Continue'
Write-Output '=== CLSID parent exists ==='
Test-Path 'HKCR:\CLSID\{7A1B4C9E-2D3F-4E5A-9B6C-1D2E3F4A5B6C}'
Write-Output '=== Categories (HKLM) ==='
Test-Path 'HKLM:\SOFTWARE\Microsoft\inputmethod\Categories\{B32AD1F3-3229-4DD4-8731-12E6DF6B6D4D}'
if (Test-Path 'HKLM:\SOFTWARE\Microsoft\inputmethod\Categories\{B32AD1F3-3229-4DD4-8731-12E6DF6B6D4D}') {
    Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\inputmethod\Categories\{B32AD1F3-3229-4DD4-8731-12E6DF6B6D4D}' | ForEach-Object {
        $_.PSObject.Properties | Where-Object { $_.Name -notlike 'PS*' } | ForEach-Object { '  ' + $_.Name + ' = ' + ($_.Value -join ',') }
    }
}
Write-Output '=== CTF InputProcessorProfile (HKLM) ==='
Test-Path 'HKLM:\SOFTWARE\Microsoft\CTF\InputProcessorProfile\{B32AD1F3-3229-4DD4-8731-12E6DF6B6D4D}\{7A1B4C9E-2D3F-4E5A-9B6C-1D2E3F4A5B6C}'
Write-Output '=== SortOrder Language (HKCU) ==='
$so = Get-Item 'HKCU:\Software\Microsoft\CTF\SortOrder\Language' -ErrorAction SilentlyContinue
if ($so) { $so.GetValueNames() | Sort-Object | ForEach-Object { '  ' + $_ + ' = ' + $so.GetValue($_) } } else { '  (absent)' }
Write-Output '=== Assemblies 0x00000804 subkeys (HKCU) ==='
Get-ChildItem 'HKCU:\Software\Microsoft\CTF\Assemblies\0x00000804' -ErrorAction SilentlyContinue | ForEach-Object { '  ' + $_.PSChildName }
Write-Output '=== DLL on disk ==='
Test-Path 'D:\dev\MarinIME\zig-out\bin\marin_tsf.dll'
