# Build MarinIME (exe + TSF DLL) and run the unit tests.
#
#   .\scripts\build.ps1
#
# The Zig toolchain is vendored under .toolchain and is NOT on PATH, so every
# command has to export it first. The global cache is redirected into the repo
# because the sandbox refuses writes to %LOCALAPPDATA%\zig.

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot

$env:PATH = "$root\.toolchain\zig-x86_64-windows-0.17.0;$env:PATH"
$env:ZIG_GLOBAL_CACHE_DIR = "$root\.zig-global-cache"

Push-Location $root
try {
    & zig build
    if ($LASTEXITCODE -ne 0) { throw "zig build failed ($LASTEXITCODE)" }

    & zig build test
    if ($LASTEXITCODE -ne 0) { throw "zig build test failed ($LASTEXITCODE)" }

    # Zig emits stdcall exports decorated with their stack size on x86
    # (`DllGetClassObject@12`), and COM asks for the undecorated name - this
    # Windows build's loader does not do the tolerant @n match, so the class
    # is never created in a 32-bit host. Keep the stdcall bodies (cdecl would
    # corrupt the caller's stack) and strip the decoration from the export
    # name table instead - exactly what an MSVC .def file does at link time.
    $python = $null
    foreach ($cand in @("$env:LOCALAPPDATA\..\..\.workbuddy-ai\binaries\python\versions\3.13.12\python.exe", "python", "py")) {
        if (Get-Command $cand -ErrorAction SilentlyContinue) { $python = $cand; break }
    }
    if ($python) {
        & $python "$root\tools\undecorate_exports.py" "$root\zig-out\bin\marin_tsf_x86.dll" "$root\zig-out\bin\marin_tsf.dll"
        if ($LASTEXITCODE -ne 0) { throw "export-name patch failed ($LASTEXITCODE)" }
    } else {
        Write-Host 'WARN  no python found - the x86 adapter keeps its decorated exports (regsvr32 will report entry-point-not-found)' -ForegroundColor Yellow
    }
}
finally {
    Pop-Location
}

Write-Host "OK  $root\zig-out\bin\marin.exe"
Write-Host "OK  $root\zig-out\bin\marin_tsf.dll"
Write-Host "OK  $root\zig-out\bin\marin_engine.exe"
