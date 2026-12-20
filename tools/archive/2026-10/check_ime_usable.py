import ctypes
from ctypes import wintypes

class GUID(ctypes.Structure):
    _fields_ = [
        ("Data1", wintypes.DWORD),
        ("Data2", wintypes.WORD),
        ("Data3", wintypes.WORD),
        ("Data4", wintypes.BYTE * 8),
    ]

def parse_guid(s):
    s = s.strip("{} ")
    parts = s.split("-")
    d1 = int(parts[0], 16)
    d2 = int(parts[1], 16)
    d3 = int(parts[2], 16)
    d4 = bytes.fromhex(parts[3] + parts[4])
    return GUID(d1, d2, d3, (wintypes.BYTE * 8)(*d4))

DLL = r"D:\dev\MarinIME\zig-out\bin\marin_tsf.dll"
print("=== Loading DLL ===")
dll = ctypes.WinDLL(DLL)
print("loaded OK")

print("=== Export presence ===")
for name in ("DllGetClassObject", "DllCanUnloadNow", "DllRegisterServer", "DllUnregisterServer"):
    try:
        getattr(dll, name)
        print(f"  {name}: present")
    except AttributeError:
        print(f"  {name}: MISSING")

print("=== Diagnostic: DllGetClassObject with two candidate IIDs ===")
S_OK, S_FALSE, E_NOINTERFACE, E_NOTIMPL = 0x0, 0x1, 0x80004002, 0x80004001
clsid = parse_guid("{7A1B4C9E-2D3F-4E5A-9B6C-1D2E3F4A5B6C}")
dll.DllGetClassObject.argtypes = [ctypes.POINTER(GUID), ctypes.POINTER(GUID), ctypes.POINTER(ctypes.c_void_p)]
dll.DllGetClassObject.restype = ctypes.c_long

def try_iid(label, guid_str):
    iid = parse_guid(guid_str)
    ppv = ctypes.c_void_p()
    hr = dll.DllGetClassObject(ctypes.byref(clsid), ctypes.byref(iid), ctypes.byref(ppv))
    print(f"  {label}: hr={hr:#010x}  ppv={'nonnull' if ppv.value else 'NULL'}")
    if hr == S_OK and ppv.value:
        # The interface pointer's first qword is a POINTER to the static vtable;
        # dereference it before indexing the COM slots. (Calling the raw memory
        # as a vtable would read the `ref`/`alloc` fields as function pointers.)
        vtbl_addr = ctypes.cast(ppv.value, ctypes.POINTER(ctypes.c_void_p)).contents.value
        vtbl = ctypes.cast(vtbl_addr, ctypes.POINTER(ctypes.c_void_p * 5)).contents
        release = ctypes.cast(vtbl[2], ctypes.CFUNCTYPE(ctypes.c_long, ctypes.c_void_p))
        r = release(ppv.value)
        print(f"    Release -> {r}")
    return hr

# The REAL IClassFactory IID (what a Windows COM host will actually pass):
real_hr = try_iid("REAL IID_IClassFactory {00000001-...}", "{00000001-0000-0000-C000-000000000046}")
# The IIC the (buggy) code's qiDispatch actually compares against:
bug_hr = try_iid("CODE'S IID_IClassFactory {00000111-...}", "{00000111-0000-0000-C000-000000000046}")

print()
if real_hr == S_OK:
    print("USABLE: the real IID_IClassFactory is accepted -> COM can instantiate the service.")
elif real_hr == E_NOINTERFACE and bug_hr == S_OK:
    print("BUG CONFIRMED: the real IID fails (E_NOINTERFACE) but the code's own typo'd IID succeeds.")
    print("Root cause: IID_IClassFactory constant has Data1=0x00000111 instead of 0x00000001.")
else:
    print(f"UNEXPECTED: real={real_hr:#x} code={bug_hr:#x}")
