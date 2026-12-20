using System;
using System.Runtime.InteropServices;

public class LoadTest
{
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    public static extern IntPtr LoadLibrary(string name);

    [DllImport("kernel32.dll")]
    public static extern bool FreeLibrary(IntPtr handle);

    [DllImport("kernel32.dll")]
    public static extern uint GetLastError();

    public static void Main(string[] args)
    {
        string path = args.Length > 0 ? args[0] : @"D:\dev\MarinIME\zig-out\bin\marin_tsf.dll";
        IntPtr h = LoadLibrary(path);
        if (h != IntPtr.Zero)
        {
            Console.WriteLine("DLL loaded OK, handle=" + h);
            FreeLibrary(h);
        }
        else
        {
            Console.WriteLine("DLL load FAILED, error=" + GetLastError());
        }
    }
}
