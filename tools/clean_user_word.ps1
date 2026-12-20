# Drop one learned entry from the per-user dictionary and restart the engine.
#
#   python tools\elevate.py tools\clean_user_word.ps1 <pinyin>
#
# The engine is an elevated singleton and keeps the dictionary in memory, so the
# file edit only takes effect after the process is replaced. Run elevated:
# killing the engine needs it, and the replacement must come up elevated too
# (the engine manifest is requireAdministrator).

param([string]$Key = 'xihuanma')

$ErrorActionPreference = 'Stop'
$dict = Join-Path $env:LOCALAPPDATA 'MarinIME\user_zh.txt'
$exe = Join-Path $env:ProgramFiles 'MarinIME\marin_engine.exe'

Get-Process marin_engine -ErrorAction SilentlyContinue | ForEach-Object { $_.Kill() }
Start-Sleep -Milliseconds 500

if (Test-Path $dict) {
    $backup = "$dict.bak-" + (Get-Date -Format 'yyyyMMdd-HHmmss')
    Copy-Item $dict $backup -Force
    $lines = @(Get-Content $dict -Encoding UTF8 | Where-Object { $_ -notmatch "^$([regex]::Escape($Key))=" })
    [System.IO.File]::WriteAllLines($dict, $lines, (New-Object System.Text.UTF8Encoding($false)))
    Write-Host "cleaned '$Key' -> $($lines.Count) lines, backup $backup"
} else {
    Write-Host "no dictionary at $dict"
}

Start-Process -FilePath $exe
Start-Sleep -Milliseconds 800
$p = Get-Process marin_engine -ErrorAction SilentlyContinue
Write-Host ("engine restarted: pid " + ($p.Id -join ','))
