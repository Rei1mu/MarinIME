using System;
using System.Runtime.InteropServices;
public static class ComTest {
    [DllImport(@"D:\dev\MarinIME\zig-out\bin\marin_tsf.dll", CallingConvention = CallingConvention.StdCall)]
    public static extern int DllGetClassObject(ref Guid clsid, ref Guid iid, out IntPtr ppv);
    [DllImport(@"D:\dev\MarinIME\zig-out\bin\marin_tsf.dll", CallingConvention = CallingConvention.StdCall)]
    public static extern int DllCanUnloadNow();
    [DllImport(@"D:\dev\MarinIME\zig-out\bin\marin_tsf.dll", CallingConvention = CallingConvention.StdCall)]
    public static extern int DllRegisterServer();
    [DllImport(@"D:\dev\MarinIME\zig-out\bin\marin_tsf.dll", CallingConvention = CallingConvention.StdCall)]
    public static extern int DllUnregisterServer();
    public delegate int QiFn(IntPtr self, ref Guid iid, out IntPtr obj);
    public delegate int RefFn(IntPtr self);
    public static void Main() {
        Console.WriteLine("DllCanUnloadNow fresh = 0x" + DllCanUnloadNow().ToString("X"));
        Guid clsid = new Guid("7A1B4C9E-2D3F-4E5A-9B6C-1D2E3F4A5B6C");
        Guid iidCF = new Guid("00000111-0000-0000-C000-000000000046");
        Guid iidIUnknown = new Guid("00000000-0000-0000-C000-000000000046");
        IntPtr ppv = IntPtr.Zero;
        int hr = DllGetClassObject(ref clsid, ref iidCF, out ppv);
        Console.WriteLine("DllGetClassObject(CLSID, IClassFactory) hr=0x" + hr.ToString("X") + " ppv=" + ppv);
        if (hr != 0 || ppv == IntPtr.Zero) { Console.WriteLine("FAIL: factory not created"); return; }
        IntPtr vtbl = Marshal.ReadIntPtr(ppv);
        QiFn qi = (QiFn)Marshal.GetDelegateForFunctionPointer(Marshal.ReadIntPtr(vtbl, 0), typeof(QiFn));
        RefFn addref = (RefFn)Marshal.GetDelegateForFunctionPointer(Marshal.ReadIntPtr(vtbl, 4), typeof(RefFn));
        RefFn release = (RefFn)Marshal.GetDelegateForFunctionPointer(Marshal.ReadIntPtr(vtbl, 8), typeof(RefFn));
        IntPtr factoryPtr = IntPtr.Zero;
        int hr2 = qi(ppv, ref iidIUnknown, out factoryPtr);
        Console.WriteLine("factory.QueryInterface(IID_IUnknown) hr=0x" + hr2.ToString("X") + " out=" + factoryPtr);
        int r1 = addref(ppv);
        Console.WriteLine("AddRef -> " + r1);
        int r2 = release(ppv);
        Console.WriteLine("Release -> " + r2);
        Console.WriteLine("DllCanUnloadNow after release = 0x" + DllCanUnloadNow().ToString("X"));
        Console.WriteLine("DllRegisterServer = 0x" + DllRegisterServer().ToString("X"));
        Console.WriteLine("DllUnregisterServer = 0x" + DllUnregisterServer().ToString("X"));
    }
}
