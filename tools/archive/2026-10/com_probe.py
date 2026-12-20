import ctypes
from ctypes import wintypes

class GUID(ctypes.Structure):
    _fields_ = [("Data1", wintypes.DWORD), ("Data2", wintypes.WORD),
                ("Data3", wintypes.WORD), ("Data4", ctypes.c_byte * 8)]

def g(s):
    s = s.strip("{} ")
    p = s.split("-")
    return GUID(int(p[0],16), int(p[1],16), int(p[2],16),
                (ctypes.c_byte*8)(*bytes.fromhex(p[3]+p[4])))

CLSID = g("{7A1B4C9E-2D3F-4E5A-9B6C-1D2E3F4A5B6C}")
ICF   = g("{00000001-0000-0000-C000-000000000046}")
CLSCTX_INPROC_SERVER = 1

ole32 = ctypes.WinDLL("ole32", use_last_error=True)
ole32.CoInitializeEx.argtypes=[ctypes.c_void_p, wintypes.DWORD]; ole32.CoInitializeEx.restype=ctypes.c_long
ole32.CoCreateInstance.argtypes = [ctypes.POINTER(GUID), ctypes.c_void_p,
                                   wintypes.DWORD, ctypes.POINTER(GUID), ctypes.POINTER(ctypes.c_void_p)]
ole32.CoCreateInstance.restype = ctypes.c_long
ole32.CoUninitialize.restype = ctypes.c_long

kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
kernel32.FormatMessageW.argtypes = [wintypes.DWORD, ctypes.c_void_p, wintypes.DWORD,
                                    ctypes.c_ulong, wintypes.LPWSTR, wintypes.DWORD, ctypes.c_void_p]
kernel32.FormatMessageW.restype = wintypes.DWORD
FMT = 0x1 | 0x1000
def hrstr(hr):
    buf = ctypes.create_unicode_buffer(512)
    if kernel32.FormatMessageW(FMT, None, hr & 0xFFFFFFFF, 0, buf, 512, None) > 0:
        return buf.value.strip().replace("\n"," ").replace("\r","")
    return f"0x{hr & 0xFFFFFFFF:08X}"

print("=== CoInitializeEx (MTA) ===")
r = ole32.CoInitializeEx(None, 0)   # COINIT_MULTITHREADED
print(f"  CoInitializeEx -> hr=0x{r & 0xFFFFFFFF:08X} ({hrstr(r)})")

print("=== Real COM CoCreateInstance (registry-driven DLL load) ===")
ppv = ctypes.c_void_p()
hr = ole32.CoCreateInstance(ctypes.byref(CLSID), None, CLSCTX_INPROC_SERVER,
                            ctypes.byref(ICF), ctypes.byref(ppv))
print(f"  CoCreateInstance -> hr=0x{hr & 0xFFFFFFFF:08X}  ({hrstr(hr)})  ppv={'nonnull' if ppv.value else 'NULL'}")
if hr == 0 and ppv.value:
    vt = ctypes.cast(ctypes.cast(ppv.value, ctypes.POINTER(ctypes.c_void_p)).contents.value,
                     ctypes.POINTER(ctypes.c_void_p*6)).contents
    rel = ctypes.cast(vt[2], ctypes.CFUNCTYPE(ctypes.c_long, ctypes.c_void_p))
    print(f"  IClassFactory.Release -> {rel(ppv.value)}")
    ci = ctypes.cast(vt[3], ctypes.CFUNCTYPE(ctypes.c_long, ctypes.c_void_p, ctypes.POINTER(GUID), ctypes.POINTER(ctypes.c_void_p)))
    ppv2 = ctypes.c_void_p()
    hr2 = ci(None, ctypes.byref(ICF), ctypes.byref(ppv2))
    print(f"  CreateInstance -> hr=0x{hr2 & 0xFFFFFFFF:08X} ppv={'nonnull' if ppv2.value else 'NULL'}")
ole32.CoUninitialize()

print()
print("=== Per-user TIP Enable states (HKCU CTF\\TIP) ===")
reg = ctypes.WinDLL("advapi32", use_last_error=True)
reg.RegOpenKeyExW.argtypes=[ctypes.c_void_p, wintypes.LPCWSTR, wintypes.DWORD, wintypes.DWORD, wintypes.DWORD, ctypes.POINTER(wintypes.HANDLE)]
reg.RegOpenKeyExW.restype=wintypes.DWORD
reg.RegEnumKeyExW.argtypes=[wintypes.HANDLE, wintypes.DWORD, ctypes.c_wchar_p, ctypes.POINTER(wintypes.DWORD), ctypes.POINTER(wintypes.DWORD), ctypes.POINTER(wintypes.FILETIME)]
reg.RegEnumKeyExW.restype=wintypes.DWORD
reg.RegQueryValueExW.argtypes=[wintypes.HANDLE, wintypes.LPCWSTR, ctypes.c_void_p, ctypes.POINTER(wintypes.DWORD), ctypes.c_void_p, ctypes.POINTER(wintypes.DWORD)]
reg.RegQueryValueExW.restype=wintypes.DWORD
reg.RegCloseKey.argtypes=[wintypes.HANDLE]; reg.RegCloseKey.restype=wintypes.DWORD
KEY_READ=0x20019; CU=0x80000001

def openk(hive, sub):
    h=wintypes.HANDLE(); r=reg.RegOpenKeyExW(hive, sub, 0, KEY_READ, 0, ctypes.byref(h))
    if r!=0: print(f"  [dbg] RegOpenKeyExW({sub}) -> 0x{r:08X}")
    return h if r==0 else None

def enumkeys(h):
    out=[]; i=0
    while True:
        name=ctypes.create_unicode_buffer(260); nlen=wintypes.DWORD(259)
        if reg.RegEnumKeyExW(h, i, name, ctypes.byref(nlen), None, None)!=0: break
        out.append(name.value); i+=1
    return out

t=openk(CU, r"Software\Microsoft\CTF\TIP")
if t:
    for name in enumkeys(t):
        sh=openk(t, name)
        enable="?"
        if sh:
            lp=openk(sh, r"LanguageProfile")
            if lp:
                for lang in enumkeys(lp):
                    pj=openk(lp, lang)
                    if pj:
                        jk=openk(pj, name)
                        if jk:
                            typ=wintypes.DWORD(); sz=wintypes.DWORD(4)
                            if reg.RegQueryValueExW(jk, "Enable", None, ctypes.byref(typ), None, ctypes.byref(sz))==0:
                                buf=(ctypes.c_byte*4)()
                                reg.RegQueryValueExW(jk, "Enable", None, ctypes.byref(typ), ctypes.byref(buf), ctypes.byref(sz))
                                enable=str(ctypes.cast(buf, ctypes.POINTER(wintypes.DWORD)).contents[0])
                            reg.RegCloseKey(jk)
                        reg.RegCloseKey(pj)
                reg.RegCloseKey(lp)
            reg.RegCloseKey(sh)
        print(f"  TIP {name}: Enable={enable}")
    reg.RegCloseKey(t)
else:
    print("  (no TIP key)")
