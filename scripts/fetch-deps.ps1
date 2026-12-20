# Pre-seed the Zig package cache with the pinned dvui dependency tree.
#
#   .\scripts\fetch-deps.ps1
#
# Why this exists:
#   Zig 0.17's `zig fetch` cannot load the Windows CA store on this machine.
#   `std.crypto.Certificate.Bundle.rescan` -> `rescanWindows` fails, and the
#   HTTP client reports `CertificateBundleLoadFailure`. There is no environment
#   override (no `SSL_CERT_FILE` support), so Zig cannot reach github.com or
#   codeberg.org over HTTPS at all.
#
#   This script uses the system `curl.exe` (schannel) to download the exact
#   pinned tarballs, then feeds each one to `zig fetch file:...`, which computes
#   the same content hash and writes it into the global package cache. After
#   that `zig build` resolves the `git+https` dependency from cache, offline.
#
#   Zig 0.17's recompress step nests the tarball one level too deep when the
#   source already has a root directory (`<hash>/<repo>/...`). That hides
#   build.zig.zon and makes the cache entry hash as `N-V-...`. The fix is to
#   copy the original single-root tarball over `p/<hash>.tar.gz` after the
#   fetch has computed the hash.
#
# On a machine with a working Zig TLS stack this script is unnecessary:
# a plain `zig build` fetches the URLs in build.zig.zon directly.

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot

$env:PATH = "$root\.toolchain\zig-x86_64-windows-0.17.0;$env:PATH"
$env:ZIG_GLOBAL_CACHE_DIR = "$root\.zig-global-cache"
$env:TMPDIR = "$root\.tmpbuild"
$env:TEMP   = "$root\.tmpbuild"
$env:TMP    = "$root\.tmpbuild"

New-Item -ItemType Directory -Force -Path "$root\.tmpbuild\deps" | Out-Null
New-Item -ItemType Directory -Force -Path "$root\.zig-global-cache\p" | Out-Null

$curl = Join-Path $env:SystemRoot 'System32\curl.exe'

# Ordered so that each package's non-lazy dependencies are already cached when
# its own `zig fetch` runs: translate_c needs aro, dvui needs translate_c + sdl2.
$packages = @(
    @{ Name = 'aro';         File = 'aro.tar.gz';         Url = 'https://codeberg.org/ziglang/arocc/archive/d0c8c4d9c55daa7ef6e40cf0f630a5b5e900989b.tar.gz'; Hash = 'aro-0.0.0-JSD1QtuBNwCASyBtNF3pqTl_W3oAJQGEVyFAtrBSE_Pa' },
    @{ Name = 'translate_c'; File = 'translate_c.tar.gz'; Url = 'https://codeberg.org/ziglang/translate-c/archive/02ff0c523fb92a38939b04d0145c4a9602a74d56.tar.gz'; Hash = 'translate_c-2.0.0-Q_BUWltOBwBYABF84EUL208pIFeUIwbBs29FmVBaafN5' },
    @{ Name = 'sdl2';        File = 'sdl2.tar.gz';        Url = 'https://github.com/david-vanderson/SDL/archive/9243546640b45eba67d3cccc939add6039dc6c62.tar.gz'; Hash = 'SDL-2.32.10-JToi34a4EgEYfCUCjSrKCF6Kmryc7Km9YP6k1qEyDMAz' },
    @{ Name = 'zigwin32';    File = 'zigwin32.tar.gz';    Url = 'https://github.com/kristoff-it/zigwin32/archive/1102e9b82e8bd50913b6a78035bfb399ebd8cf97.tar.gz'; Hash = 'zigwin32-25.0.28-preview-6BfVhYKN5AOvXPVJq4bGZ7C5dM3PbUra4xhKAKOFJGcF' },
    @{ Name = 'freetype';    File = 'freetype.tar.gz';    Url = 'https://github.com/david-vanderson/freetype/archive/4938878b58e8481bc11ac52d6fe10a7cf6c3c7d5.tar.gz'; Hash = 'freetype-2.14.1-alzUkceCqgDRZIP8PnxnNCd8jwfbwY0k1VhlTV2O5Ivo' },
    @{ Name = 'dvui';        File = 'dvui.tar.gz';        Url = 'https://github.com/david-vanderson/dvui/archive/4ed19f847fd0ec6ec97f9600316d86c0e0cd255c.tar.gz'; Hash = 'dvui-0.6.0-dev-AQFJmaGoBAG4gedKz36Pkv4RuRs86V5BjXavPsYijdkp' }
)

Push-Location $root
try {
    foreach ($p in $packages) {
        $tar = "$root\.tmpbuild\deps\$($p.File)"
        $rel = ".tmpbuild/deps/$($p.File)"

        Write-Host "fetch $($p.Name)"
        & $curl --ssl-no-revoke -sSL -o $tar $p.Url
        if ($LASTEXITCODE -ne 0) { throw "curl failed for $($p.Name) ($LASTEXITCODE)" }

        $out = & zig fetch "file:./$rel"
        if ($LASTEXITCODE -ne 0) { throw "zig fetch failed for $($p.Name) ($LASTEXITCODE)" }

        $got = ($out | Select-Object -Last 1).Trim()
        if ($got -ne $p.Hash) {
            throw "hash mismatch for $($p.Name): got '$got', expected '$($p.Hash)'"
        }

        Copy-Item -Force $tar "$root\.zig-global-cache\p\$($p.Hash).tar.gz"
    }
}
finally {
    Pop-Location
}

Write-Host "OK  pre-seeded $($packages.Count) packages into $root\.zig-global-cache\p"
