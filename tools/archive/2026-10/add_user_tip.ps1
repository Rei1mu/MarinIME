$ErrorActionPreference = 'SilentlyContinue'
$CLSID = '{7A1B4C9E-2D3F-4E5A-9B6C-1D2E3F4A5B6C}'
$ASM   = '{34745C63-B2F0-4784-8B67-5E12C8701A31}'
$tipPath   = "HKCU:\Software\Microsoft\CTF\TIP\$CLSID"
$asmPath   = "HKCU:\Software\Microsoft\CTF\Assemblies\0x00000409\$ASM"

function Dump-Values($path, $depth = 0) {
    $indent = '  ' * $depth
    $props = Get-ItemProperty -Path $path -ErrorAction SilentlyContinue
    if ($props) {
        $props.PSObject.Properties | Where-Object { $_.Name -notlike 'PS*' } | ForEach-Object {
            $v = $_.Value
            if ($_.Name -eq '(default)') { $name = '(default)' } else { $name = $_.Name }
            Write-Host ("{0}    {1} = {2}" -f $indent, $name, ($v -join ','))
        }
    }
    if ($depth -lt 2) {
        $children = Get-ChildItem -Path $path -ErrorAction SilentlyContinue
        foreach ($c in $children) {
            Write-Host ("{1}[subkey] {0}" -f $c.PSChildName, $indent)
            Dump-Values -Path $c.PSPath -Depth ($depth + 1)
        }
    }
}

Write-Host "=== DUMP existing TIP LanguageProfile (values, to copy the format) ==="
foreach ($g in @('{F25E9F57-2FC8-4EB3-A41A-CCE5F08541E6}')) {
    Dump-Values "HKCU:\Software\Microsoft\CTF\TIP\$g"
}

Write-Host ""
Write-Host "=== DUMP existing assembly (values) ==="
Dump-Values "HKCU:\Software\Microsoft\CTF\Assemblies\0x00000804\$ASM"
Write-Host ""
Dump-Values "HKCU:\Software\Microsoft\CTF\SortOrder\AssemblyItem\0x00000804"
Write-Host ""
Dump-Values "HKCU:\Keyboard Layout"

Write-Host ""
Write-Host "=== APPLY user-profile additions for MarinIME (en-US / 00000409) ==="

# 1) Per-user TIP LanguageProfile association
$lpPath = "$tipPath\LanguageProfile"
if (-not (Test-Path $lpPath)) {
    New-Item -Path $lpPath -Force | Out-Null
}
# value name = layout id string, value = same (copy the format from existing)
New-ItemProperty -Path $lpPath -Name '00000409' -Value 409 -PropertyType DWord -Force | Out-Null
Write-Host "  TIP LanguageProfile: 00000409 -> 409"

# 2) Per-user assembly for 0x00000409 containing our TIP
if (-not (Test-Path $asmPath)) {
    New-Item -Path $asmPath -Force | Out-Null
}
New-ItemProperty -Path $asmPath -Name $CLSID -Value 1 -PropertyType DWord -Force | Out-Null
Write-Host "  Assembly 0x00000409: $CLSID -> 1"

# 3) Add en-US to user preload layouts (value index 02 = 00000409)
$preload = "HKCU:\Keyboard Layout\Preload"
$existing = Get-ItemProperty -Path $preload | Select-Object -ExpandProperty PSObject.Properties | Where-Object { $_.Name -match '^\d+$' } | ForEach-Object { "{0}={1}" -f $_.Name, $_.Value }
Write-Host "  Preload before: $($existing -join '; ')"
$nextIdx = 2
if (-not (Test-Path (Join-Path $preload '02'))) {
    New-ItemProperty -Path $preload -Name '02' -Value '00000409' -PropertyType String -Force | Out-Null
    Write-Host "  Preload: added 02=00000409"
} else {
    Write-Host "  Preload 02 already exists"
}

# 4) SortOrder Language: append 00000409 after 00000804
$soLang = "HKCU:\Software\Microsoft\CTF\SortOrder\Language"
if (-not (Test-Path $soLang)) {
    New-Item -Path $soLang -Force | Out-Null
}
$soVals = Get-ItemProperty -Path $soLang | Select-Object -ExpandProperty PSObject.Properties | Where-Object { $_.Name -match '^\d+$' }
$soNext = 1
foreach ($v in $soVals) { if ([int]$v.Name -ge $soNext) { $soNext = [int]$v.Name + 1 } }
if (-not (Test-Path (Join-Path $soLang $soNext))) {
    New-ItemProperty -Path $soLang -Name ("{0:D8}" -f $soNext) -Value '00000409' -PropertyType String -Force | Out-Null
    Write-Host "  SortOrder Language: {0:D8}=00000409" -f $soNext
} else {
    Write-Host "  SortOrder Language index already used"
}

# 5) SortOrder AssemblyItem for 0x00000409
$soAsm = "HKCU:\Software\Microsoft\CTF\SortOrder\AssemblyItem\0x00000409"
if (-not (Test-Path $soAsm)) {
    New-Item -Path $soAsm -Force | Out-Null
    New-Item -Path "$soAsm\$ASM" -Force | Out-Null
    Write-Host "  SortOrder AssemblyItem 0x00000409: created with $ASM"
} else {
    if (-not (Test-Path "$soAsm\$ASM")) {
        New-Item -Path "$soAsm\$ASM" -Force | Out-Null
        Write-Host "  SortOrder AssemblyItem 0x00000409: added $ASM"
    }
}

# 6) User Profile Languages (Control Panel) - add en-US
$cpUser = "HKCU:\Control Panel\International\User Profile"
$curLangs = (Get-ItemProperty -Path $cpUser -Name Languages -ErrorAction SilentlyContinue).Languages
Write-Host "  Languages before: $($curLangs -join ', ')"
if ($curLangs -notcontains 'en-US') {
    $newLangs = @($curLangs) + @('en-US')
    Set-ItemProperty -Path $cpUser -Name Languages -Value $newLangs -Type MultiString
    Write-Host "  Languages after: $($newLangs -join ', ')"
} else {
    Write-Host "  en-US already in Languages"
}

Write-Host ""
Write-Host "=== VERIFY ==="
Write-Host "TIP key exists:      $(Test-Path $tipPath)"
Write-Host "TIP LangProfile:     $(Test-Path $lpPath)"
Dump-Values $lpPath
Write-Host "Assembly 0x0000409:  $(Test-Path $asmPath)"
Dump-Values $asmPath
Dump-Values $soLang
Dump-Values "HKCU:\Keyboard Layout\Preload"

Write-Host ""
Write-Host "=== RESTART ctfmon (kill as before; needs admin if EPERM) ==="
$ctfmon = Get-Process -Name ctfmon -ErrorAction SilentlyContinue
if ($ctfmon) {
    try { $ctfmon.Kill(); Write-Host "ctfmon killed (pid $($ctfmon.Id)); ctfmon auto-restarts" }
    catch { Write-Host "kill failed: $_" }
} else { Write-Host "ctfmon not running" }
Start-Sleep -Seconds 2
Write-Host "Done. Reboot / sign-out + sign-in to fully load the new user profile."
