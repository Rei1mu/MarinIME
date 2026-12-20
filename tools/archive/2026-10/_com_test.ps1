$ErrorActionPreference = 'Stop'
$src = @"
using System;
using System.Runtime.InteropServices;
public class ComTest {
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Auto)]
    public static extern IntPtr LoadLibrary(string name);
    [DllImport("kernel32.dll", CharSet = CharSet.Auto)]
    public static extern IntPtr GetProcAddress(IntPtr hModule, string procName);
    [DllImport("kernel32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    public static extern bool FreeLibrary(IntPtr hModule);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)]
    public delegate int DllGetClassObjectFn(ref Guid rclsid, ref Guid riid, out IntPtr ppv);
}
"@
Add-Type -TypeDefinition $src
$dll = 'D:\dev\MarinIME\zig-out\bin\marin_tsf.dll'
$h = [ComTest]::LoadLibrary($dll)
if ($h -eq [IntPtr]::Zero) { Write-Output "LoadLibrary FAILED (error=$([System.Runtime.InteropServices.Marshal]::GetLastWin32Error()))"; exit 1 }
Write-Output ("LoadLibrary OK  hModule=0x{0:X}" -f $h.ToInt64())

$p = [ComTest]::GetProcAddress($h, 'DllGetClassObject')
Write-Output ("GetProcAddress DllGetClassObject  ptr=0x{0:X}" -f $p.ToInt64())
$fn = [System.Runtime.InteropServices.Marshal]::GetDelegateForFunctionPointer($p, [ComTest+DllGetClassObjectFn])

$clsid = [Guid]'{7A1B4C9E-2D3F-4E5A-9B6C-1D2E3F4A5B6C}'
$riid  = [Guid]'00000003-0000-0000-C000-000000000046'   # IID_IClassFactory
$ppv   = [IntPtr]::Zero
try {
    $hr = $fn.Invoke([ref]$clsid, [ref]$riid, [ref]$ppv)
    Write-Output ("DllGetClassObject HRESULT = 0x{0:X8}  classFactory={1}" -f $hr, $ppv)
    if ($hr -eq 0 -and $ppv -ne [IntPtr]::Zero) {
        Write-Output ">>> SUCCESS: COM can instantiate the MarinIME input processor (CLSID resolves to a live class factory)."
    } elseif ($hr -band 0xFFFF0000 -eq 0x80004005) {
        Write-Output ">>> E_FAIL: DLL loaded but DllGetClassObject returned E_FAIL for this CLSID."
    } else {
        Write-Output ">>> non-zero HRESULT above; interpret the code."
    }
} catch {
    Write-Output ("DllGetClassObject threw: {0}" -f $_.Exception.Message)
}
[void][ComTest]::FreeLibrary($h)
Write-Output "done"
