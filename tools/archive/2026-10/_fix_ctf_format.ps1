$ErrorActionPreference = 'Stop'
$CLSID = '{7A1B4C9E-2D3F-4E5A-9B6C-1D2E3F4A5B6C}'
$ASM   = '{34745C63-B2F0-4784-8B67-5E12C8701A31}'
$troot = "HKCU:\Software\Microsoft\CTF\TIP\$CLSID"
$lp    = "$troot\LanguageProfile"
$asroot = "HKCU:\Software\Microsoft\CTF\Assemblies\0x00000409\$ASM"

Write-Output "=== STEP 1: clean wrong TIP LanguageProfile DWord value ==="
if (Test-Path $lp) {
    $it = Get-Item $lp
    if ($it -and ($it.GetValueNames() -contains '00000409')) {
        Remove-ItemProperty -Path $lp -Name '00000409'
        Write-Output "  removed wrong DWord value 00000409"
    }
    # remove any wrong subkey named 00000409 (no 0x prefix) if present
    if (Test-Path "$lp\00000409") { Remove-Item "$lp\00000409" -Recurse -Force; Write-Output "  removed wrong subkey 00000409" }
} else {
    New-Item -Path $lp -Force | Out-Null
}

Write-Output "=== STEP 2: create correct TIP LanguageProfile subkey chain ==="
# 0x00000409 -> {profile GUID} -> Enable = 1   (profile GUID = CLSID, as registered)
$lpLang = "$lp\0x00000409"
$lpProf = "$lpLang\$CLSID"
New-Item -Path $lpProf -Force | Out-Null
New-ItemProperty -Path $lpProf -Name 'Enable' -Value 1 -PropertyType DWord -Force | Out-Null
Write-Output "  created $lpProf\Enable=1"

Write-Output "=== STEP 3: clean wrong assembly DWord value ==="
if (Test-Path $asroot) {
    $ait = Get-Item $asroot
    $bad = $ait.GetValueNames() | Where-Object { $_ -eq $CLSID }
    foreach ($b in $bad) { Remove-ItemProperty -Path $asroot -Name $b; Write-Output "  removed wrong DWord value $b" }
} else {
    New-Item -Path $asroot -Force | Out-Null
}

Write-Output "=== STEP 4: set correct assembly values (mirror zh-CN format) ==="
New-ItemProperty -Path $asroot -Name 'Default' -Value $CLSID -PropertyType String -Force | Out-Null
New-ItemProperty -Path $asroot -Name 'Profile' -Value $CLSID -PropertyType String -Force | Out-Null
New-ItemProperty -Path $asroot -Name 'KeyboardLayout' -Value 67699721 -PropertyType DWord -Force | Out-Null
Write-Output "  Default=$CLSID  Profile=$CLSID  KeyboardLayout=67699721 (0x04090409)"

Write-Output ""
Write-Output "=== VERIFY: dump both keys to bottom ==="
function Rec($path, $depth) {
    $indent = ('  ' * $depth)
    $root = Get-Item -Path $path
    if ($root) {
        $root.GetValueNames() | ForEach-Object {
            $t = $root.GetValueKind($_)
            Write-Output ("{0}[VAL] {1} ({2}) = {3}" -f $indent, $_, $t, ($root.GetValue($_) -join ','))
        }
    }
    foreach ($k in (Get-ChildItem -Path $path -Force)) {
        Write-Output ("{0}[KEY] {1}" -f $indent, $k.PSChildName)
        Rec $k.PSPath ($depth + 1)
    }
}
Write-Output "--- TIP MarinIME ---"
Rec $troot 0
Write-Output "--- Assemblies 0x00000409 ---"
Rec "HKCU:\Software\Microsoft\CTF\Assemblies\0x00000409" 0
