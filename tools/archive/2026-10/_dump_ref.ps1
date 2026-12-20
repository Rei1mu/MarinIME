$ErrorActionPreference = 'SilentlyContinue'
$p = "HKLM:\SOFTWARE\Microsoft\CTF\Tip\{03b5835f-f03c-411b-9ce2-aa23e1171e36}"
Write-Output '===== machine Pinyin ref (full tree) ====='
if (Test-Path $p) {
    $item = Get-Item $p
    Write-Output ("values: " + ($item.Property | Where-Object { $_ -ne '(default)' }) -join ', ')
    Write-Output ('(default) = ' + $item.GetValue('__default__', $null))
    Get-ChildItem $p | ForEach-Object {
        Write-Output ("subkey: " + $_.Name)
        Write-Output ('  (default) = ' + $_.GetValue('__default__', $null))
        Get-ChildItem $_.Name | ForEach-Object {
            Write-Output ('    subsub: ' + $_.Name)
            Write-Output ('      (default) = ' + $_.GetValue('__default__', $null))
            $_.Property | Where-Object { $_ -ne '(default)' } | ForEach-Object { Write-Output ("      " + $_ + ' = ' + (Get-ItemProperty $_.Name).$_ ) }
        }
    }
} else { Write-Output 'NOT FOUND at machine' }

Write-Output ''
Write-Output '===== per-user Pinyin ref (full tree) ====='
$cu = "HKCU:\Software\Microsoft\CTF\TIP\{03b5835f-f03c-411b-9ce2-aa23e1171e36}"
if (Test-Path $cu) {
    Get-ChildItem $cu | ForEach-Object {
        Write-Output ("subkey: " + $_.Name)
        Write-Output ('  (default) = ' + $_.GetValue('__default__', $null))
        Get-ChildItem $_.Name | ForEach-Object {
            Write-Output ('    subsub: ' + $_.Name)
            Write-Output ('      (default) = ' + $_.GetValue('__default__', $null))
            $_.Property | Where-Object { $_ -ne '(default)' } | ForEach-Object { Write-Output ("      " + $_ + ' = ' + (Get-ItemProperty $_.Name).$_ ) }
        }
    }
} else { Write-Output 'NOT FOUND at per-user' }

Write-Output ''
Write-Output '===== our per-user full tree ====='
$our = "HKCU:\Software\Microsoft\CTF\TIP\{7A1B4C9E-2D3F-4E5A-9B6C-1D2E3F4A5B6C}"
Get-ChildItem $our | ForEach-Object {
    Write-Output ("subkey: " + $_.Name)
    Write-Output ('  (default) = ' + $_.GetValue('__default__', $null))
    Get-ChildItem $_.Name | ForEach-Object {
        Write-Output ('    subsub: ' + $_.Name)
        Write-Output ('      (default) = ' + $_.GetValue('__default__', $null))
        $_.Property | Where-Object { $_ -ne '(default)' } | ForEach-Object { Write-Output ("      " + $_ + ' = ' + (Get-ItemProperty $_.Name).$_ ) }
    }
}
