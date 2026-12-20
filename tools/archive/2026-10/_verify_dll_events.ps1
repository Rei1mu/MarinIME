$ErrorActionPreference = 'SilentlyContinue'
$dll = 'D:\dev\MarinIME\zig-out\bin\marin_tsf.dll'
$bytes = [System.IO.File]::ReadAllBytes($dll)
Write-Output "read $($bytes.Length) bytes"

function ContainsAscii($bytes, $needle) {
    $n = [System.Text.Encoding]::ASCII.GetBytes($needle)
    for ($i = 0; $i -le $bytes.Length - $n.Length; $i++) {
        $ok = $true
        for ($j = 0; $j -lt $n.Length; $j++) {
            if ($bytes[$i + $j] -ne $n[$j]) { $ok = $false; break }
        }
        if ($ok) { return $true }
    }
    return $false
}

$names = @('DllGetClassObject','TSF_CreateInputProcessor','DllCanUnloadNow','DllRegisterServer','DllUnregisterServer')
foreach ($nm in $names) {
    $found = ContainsAscii $bytes $nm
    Write-Output ("  export string '{0}' : {1}" -f $nm, $found)
}

Write-Output ""
Write-Output "=== recent ctfmon / TSF events (Application + System, last 60 min) ==="
$since = (Get-Date).AddMinutes(-60)
Get-WinEvent -FilterHashtable @{LogName='Application'; StartTime=$since} -ErrorAction SilentlyContinue |
    Where-Object { $_.ProviderName -match 'ctf|CTF|Input|tsf' -or $_.Message -match 'MarinIME|7A1B4C9E|tsf|CTF|input' } |
    Select-Object -First 15 TimeCreated, ProviderName, Id, @{n='Msg';e={$_.Message.Substring(0,[Math]::Min(160,$_.Message.Length))}} |
    Format-Table -AutoSize -Wrap
Get-WinEvent -FilterHashtable @{LogName='System'; StartTime=$since} -ErrorAction SilentlyContinue |
    Where-Object { $_.ProviderName -match 'ctf|Input' -or $_.Message -match 'MarinIME|tsf|CTF' } |
    Select-Object -First 10 TimeCreated, ProviderName, Id, @{n='Msg';e={$_.Message.Substring(0,[Math]::Min(160,$_.Message.Length))}} |
    Format-Table -AutoSize -Wrap
Write-Output "(event scan done)"
