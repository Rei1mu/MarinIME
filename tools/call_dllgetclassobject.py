"""Call the installed DLL's DllGetClassObject from a NORMAL process.

The Zig probe process cannot append to the log file (every write open returns
ERROR_ACCESS_DENIED while reads succeed - this machine restricts unknown
executables), which made "the log never gains a line" unprovable from that
probe. Python is a known binary and CAN write the log, so if this run produces
a "DllGetClassObject called" line, log.zig works in ordinary host processes and
the empty log from real applications means they genuinely never load the DLL.

    python tools/call_dllgetclassobject.py
"""

import ctypes
import os
import sys
from ctypes import wintypes

DLL = os.path.join(os.environ["ProgramFiles"], "MarinIME", "marin_tsf.dll")
LOG = os.path.join(os.environ["LOCALAPPDATA"], "MarinIME", "marin_debug.log")


class GUID(ctypes.Structure):
    _fields_ = [
        ("Data1", ctypes.c_ulong),
        ("Data2", ctypes.c_ushort),
        ("Data3", ctypes.c_ushort),
        ("Data4", ctypes.c_ubyte * 8),
    ]


def guid(s):
    # "{7A1B4C9E-2D3F-4E5A-9B6C-1D2E3F4A5B6C}" -> GUID
    parts = s.strip("{}").split("-")
    d4 = bytes.fromhex("".join(parts[3:]))
    return GUID(int(parts[0], 16), int(parts[1], 16), int(parts[2], 16),
                (ctypes.c_ubyte * 8)(*d4))


CLSID_MARIN = guid("{7A1B4C9E-2D3F-4E5A-9B6C-1D2E3F4A5B6C}")
IID_ICLASSFACTORY = guid("{00000001-0000-0000-C000-000000000046}")


def log_size():
    try:
        return os.path.getsize(LOG)
    except OSError:
        return -1


def main():
    before = log_size()
    print(f"log size before: {before}")

    dll = ctypes.WinDLL(DLL)
    dll.DllGetClassObject.restype = ctypes.HRESULT
    dll.DllGetClassObject.argtypes = [
        ctypes.POINTER(GUID), ctypes.POINTER(GUID), ctypes.POINTER(ctypes.c_void_p),
    ]

    factory = ctypes.c_void_p()
    hr = dll.DllGetClassObject(ctypes.byref(CLSID_MARIN), ctypes.byref(IID_ICLASSFACTORY),
                               ctypes.byref(factory))
    print(f"DllGetClassObject hr=0x{hr & 0xFFFFFFFF:08X} factory=0x{factory.value:X}")

    if hr == 0 and factory.value:
        # Correct COM shape: first field of the object is the vtable pointer.
        vtbl = ctypes.cast(factory.value, ctypes.POINTER(ctypes.c_void_p))[0]
        print(f"factory vtable = 0x{vtbl:X}")
        AddRef = ctypes.WINFUNCTYPE(ctypes.c_ulong, ctypes.c_void_p)(vtbl and 0 or 0)
        # Resolve AddRef by slot: read slot 1 from the vtable.
        vt = ctypes.cast(vtbl, ctypes.POINTER(ctypes.c_void_p))
        addref = ctypes.WINFUNCTYPE(ctypes.c_ulong, ctypes.c_void_p)(vt[1])
        release = ctypes.WINFUNCTYPE(ctypes.c_ulong, ctypes.c_void_p)(vt[2])
        r = addref(factory.value)
        print(f"AddRef -> {r}")
        r = release(factory.value)
        print(f"Release -> {r}")

    after = log_size()
    print(f"log size after:  {after}")
    if after > before:
        with open(LOG, "r", encoding="utf-8", errors="replace") as f:
            f.seek(before)
            print("--- new log lines ---")
            print(f.read())
    else:
        print("NO new log lines - log.write is not working in this process")
    return 0


if __name__ == "__main__":
    sys.exit(main())
