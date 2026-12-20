"""Symbolize a module-relative crash offset using the PDB next to the DLL.

Usage: python tools/symbolize.py <dll> <hex-offset>
"""
import ctypes
import sys
from ctypes import wintypes


class SYMBOL_INFOW(ctypes.Structure):
    _fields_ = [
        ("SizeOfStruct", wintypes.ULONG),
        ("TypeIndex", wintypes.ULONG),
        ("Reserved", ctypes.c_ulonglong * 2),
        ("Index", wintypes.ULONG),
        ("Size", wintypes.ULONG),
        ("ModBase", ctypes.c_ulonglong),
        ("Flags", wintypes.ULONG),
        ("Value", ctypes.c_ulonglong),
        ("Address", ctypes.c_ulonglong),
        ("Register", wintypes.ULONG),
        ("Scope", wintypes.ULONG),
        ("Tag", wintypes.ULONG),
        ("NameLen", wintypes.ULONG),
        ("MaxNameLen", wintypes.ULONG),
        ("Name", wintypes.WCHAR * 512),
    ]


class LINE64(ctypes.Structure):
    _fields_ = [
        ("SizeOfStruct", wintypes.ULONG),
        ("Key", ctypes.c_void_p),
        ("LineNumber", wintypes.ULONG),
        ("FileName", ctypes.c_char_p),
        ("Address", ctypes.c_ulonglong),
    ]


def main():
    dll = sys.argv[1]
    off = int(sys.argv[2], 16)
    k32 = ctypes.windll.kernel32
    dbg = ctypes.windll.dbghelp
    dbg.SymInitializeW.argtypes = [wintypes.HANDLE, wintypes.LPWSTR, wintypes.BOOL]
    dbg.SymLoadModuleExW.restype = ctypes.c_ulonglong
    dbg.SymLoadModuleExW.argtypes = [wintypes.HANDLE, wintypes.HANDLE, wintypes.LPWSTR,
                                     wintypes.LPWSTR, ctypes.c_ulonglong, wintypes.DWORD,
                                     ctypes.c_void_p, wintypes.DWORD]
    dbg.SymFromAddrW.restype = wintypes.BOOL
    dbg.SymFromAddrW.argtypes = [wintypes.HANDLE, ctypes.c_ulonglong,
                                 ctypes.POINTER(ctypes.c_ulonglong), ctypes.c_void_p]
    dbg.SymGetLineFromAddrW64.restype = wintypes.BOOL
    dbg.SymGetLineFromAddrW64.argtypes = [wintypes.HANDLE, ctypes.c_ulonglong,
                                          ctypes.POINTER(wintypes.ULONG), ctypes.c_void_p]
    h = k32.GetCurrentProcess()
    dbg.SymSetOptions(0x10 | 0x80000000 | 0x2)  # LOAD_LINES|DEFERRED? keep simple: LOAD_LINES|UNDNAME
    if not dbg.SymInitializeW(h, None, False):
        print("SymInitialize failed", ctypes.get_last_error())
        return 2
    base = dbg.SymLoadModuleExW(h, None, dll, None, 0, 0, None, 0)
    if not base:
        print("SymLoadModuleEx failed", ctypes.get_last_error())
        return 2
    print(f"module base = {base:#x}, offset = {off:#x}")

    si = SYMBOL_INFOW()
    si.SizeOfStruct = ctypes.sizeof(SYMBOL_INFOW)
    si.MaxNameLen = 512
    disp = ctypes.c_ulonglong(0)
    addr = base + off
    if dbg.SymFromAddrW(h, addr, ctypes.byref(disp), ctypes.byref(si)):
        print(f"function : {si.Name}  (+{disp.value:#x})")
    else:
        print(f"SymFromAddrW failed {ctypes.get_last_error():#x}")

    line = LINE64()
    line.SizeOfStruct = ctypes.sizeof(LINE64)
    ld = ctypes.c_ulong(0)
    if dbg.SymGetLineFromAddrW64(h, addr, ctypes.byref(ld), ctypes.byref(line)):
        print(f"file     : {line.FileName.decode('utf-8', 'replace')}")
        print(f"line     : {line.LineNumber}")
    else:
        print(f"SymGetLineFromAddrW64 failed {ctypes.get_last_error():#x}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
