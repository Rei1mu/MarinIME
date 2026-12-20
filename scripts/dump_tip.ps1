# Dump one TIP's full registry footprint (both CTF views + CLSID + per-user)
# so it can be diffed against a TIP that actually works on this machine
# (Microsoft Pinyin, CLSID {81D4E9C9-1D3B-41BC-9E6C-4B40BF79E35E}).
#
#   powershell -ExecutionPolicy Bypass -File scripts\dump_tip.ps1 <clsid> <label>

param(
    [Parameter(Mandatory = $true)][string]$Clsid,
    [Parameter(Mandatory = $true)][string]$Label
)

function DumpTree($path, $header) {
    "### $header"
    if (-not (Test-Path $path)) {
        "  (missing)"
        ""
        return
    }
    $k = Get-Item $path
    "  key: $path"
    Get-ItemProperty $path | Select-Object -Property * -ErrorAction SilentlyContinue |
        Where-Object { $_.PSObject.Properties.Name -notlike 'PS*' } |
        ForEach-Object {
            $_.PSObject.Properties | Where-Object { $_.Name -notlike 'PS*' } |
                ForEach-Object { "  value: $($_.Name) = $($_.Value)" }
        }
    Get-ChildItem $path -Recurse -ErrorAction SilentlyContinue | ForEach-Object {
        "  subkey: $($_.Name -replace [regex]::Escape($path), '')"
        Get-ItemProperty $_.PSPath -ErrorAction SilentlyContinue |
            Select-Object -Property * |
            Where-Object { $_.PSObject.Properties.Name -notlike 'PS*' } |
            ForEach-Object {
                $_.PSObject.Properties | Where-Object { $_.Name -notlike 'PS*' } |
                    ForEach-Object { "    value: $($_.Name) = $($_.Value)" }
            }
    }
    ""
}

"======== $Label ($Clsid) ========"
DumpTree "HKLM:\SOFTWARE\Microsoft\CTF\TIP\$Clsid" "HKLM 64-view CTF\TIP"
DumpTree "HKLM:\SOFTWARE\Classes\CLSID\$Clsid" "HKLM 64-view CLSID"
DumpTree "HKCU:\SOFTWARE\Microsoft\CTF\TIP\$Clsid" "HKCU per-user CTF"
DumpTree "HKCU:\SOFTWARE\Classes\CLSID\$Clsid" "HKCU per-user CLSID"
DumpTree "HKLM:\SOFTWARE\Wow6432Node\Microsoft\CTF\TIP\$Clsid" "HKLM Wow64 CTF\TIP"
DumpTree "HKLM:\SOFTWARE\Classes\Wow6432Node\CLSID\$Clsid" "HKLM Wow64 CLSID"
