using System;
using System.Runtime.InteropServices;

[ComImport, Guid("7A1B4C9E-2D3F-4E5A-9B6C-1D2E3F4A5B6C")]
class TestIMEServer { }

[ComImport, Guid("871717A2-47AF-11D0-A9CC-0000F80A50E2"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
interface IUnknown {
    [PreserveSig] int QueryInterface(ref Guid riid, out IntPtr ppv);
    [PreserveSig] int AddRef();
    [PreserveSig] int Release();
}

class Program {
    static void Main() {
        try {
            var obj = (IUnknown)Activator.CreateInstance(Type.GetTypeFromCLSID(new Guid("7A1B4C9E-2D3F-4E5A-9B6C-1D2E3F4A5B6C")));
            Console.WriteLine("SUCCESS: COM object created!");
            obj.Release();
        } catch (Exception ex) {
            Console.WriteLine("FAILED: " + ex.Message);
        }
    }
}
