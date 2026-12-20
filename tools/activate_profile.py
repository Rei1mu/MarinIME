"""Ask CTF directly whether it can activate our language profile.

This replicates what the shell (InputSwitch) does when the user picks an IME:
ITfInputProcessorProfiles::ActivateLanguageProfile. Run from python so the
loaded TIP DLL can write its log (python processes are allowed to append to
%LOCALAPPDATA% on this machine; unknown exes are blocked by policy).

Vtable order comes from msctf.idl (verified against two independent mirrors):
IUnknown (0-2), Register(3), Unregister(4), AddLanguageProfile(5),
RemoveLanguageProfile(6), EnumInputProcessorInfo(7),
GetDefaultLanguageProfile(8), SetDefaultLanguageProfile(9),
ActivateLanguageProfile(10), GetActiveLanguageProfile(11),
GetLanguageProfileDescription(12), GetCurrentLanguage(13),
ChangeCurrentLanguage(14), GetLanguageList(15), EnumLanguageProfiles(16),
EnableLanguageProfile(17), IsEnabledLanguageProfile(18),
EnableLanguageProfileByDefault(19), SubstituteKeyboardLayout(20).
"""

import ctypes
from ctypes import WINFUNCTYPE, POINTER, byref, cast, c_void_p, c_ulong, c_ushort, c_ubyte, c_int, c_long

OUR_CLSID = "{7A1B4C9E-2D3F-4E5A-9B6C-1D2E3F4A5B6C}"
OUR_PROFILE = "{9E7C4B1A-3D2F-4E5A-8B6C-1D2E3F4A5B6D}"
ZH_LANGID = 0x0804
GUID_TFCAT_TIP_KEYBOARD = "{34745C63-B2F0-4784-8B67-5E12C8701A31}"

CLSID_TF_INPUT_PROCESSOR_PROFILES = "{33C53A50-F456-4884-B049-85FD643ECFED}"
IID_ITF_INPUT_PROCESSOR_PROFILES = "{1F02B6C5-7842-4EE6-8A0B-9A24183A95CA}"


class GUID(ctypes.Structure):
    _fields_ = [
        ("Data1", c_ulong),
        ("Data2", c_ushort),
        ("Data3", c_ushort),
        ("Data4", c_ubyte * 8),
    ]


def parse_guid(s):
    h = s.strip("{}")
    a, b, c, d, e = h.split("-")
    tail = [int(d[i:i + 2], 16) for i in range(0, 4, 2)] + \
           [int(e[i:i + 2], 16) for i in range(0, 12, 2)]
    return GUID(int(a, 16), int(b, 16), int(c, 16), (c_ubyte * 8)(*tail))


def guid_str(g):
    d4 = "".join("%02X" % b for b in g.Data4)
    return "{%08X-%04X-%04X-%s-%s}" % (g.Data1, g.Data2, g.Data3, d4[:4], d4[4:])


def hr(x):
    return "0x%08X" % (x & 0xFFFFFFFF)


ole32 = ctypes.windll.ole32
ole32.CoInitializeEx.restype = c_long
ole32.CoInitializeEx.argtypes = [c_void_p, c_ulong]

# COINIT_APARTMENTTHREADED = 2 (what the shell uses)
rc = ole32.CoInitializeEx(None, 2)
print("CoInitializeEx -> 0x%08X (S_FALSE=0x00000001 ok, already init)" % (rc & 0xFFFFFFFF))

profiles = c_void_p()
hrc = ole32.CoCreateInstance(
    byref(parse_guid(CLSID_TF_INPUT_PROCESSOR_PROFILES)),
    None,
    1,  # CLSCTX_INPROC_SERVER
    byref(parse_guid(IID_ITF_INPUT_PROCESSOR_PROFILES)),
    byref(profiles),
)
print("CoCreateInstance(TF_InputProcessorProfiles) -> %s" % hr(hrc))
if hrc != 0 or not profiles.value:
    raise SystemExit("cannot get ITfInputProcessorProfiles")

self_ptr = profiles.value
vtbl_addr = cast(profiles, POINTER(c_void_p)).contents.value
print("obj=%s vtbl=%s" % (hex(self_ptr), hex(vtbl_addr)))


def slot(n, proto):
    addr = cast(vtbl_addr + n * 8, POINTER(c_void_p)).contents.value
    return proto(addr)


# --- slot 18: IsEnabledLanguageProfile(rclsid, langid, guidProfile, BOOL*) ---
f_is_enabled = slot(
    18,
    WINFUNCTYPE(c_long, c_void_p, POINTER(GUID), c_ushort, POINTER(GUID), POINTER(c_int)),
)
enabled = c_int(-1)
hrc = f_is_enabled(self_ptr, byref(parse_guid(OUR_CLSID)), ZH_LANGID, byref(parse_guid(OUR_PROFILE)), byref(enabled))
print("IsEnabledLanguageProfile(ours)  -> %s  enabled=%d" % (hr(hrc), enabled.value))

# --- slot 11: GetActiveLanguageProfile(rclsid, LANGID*, GUID*) ---
f_get_active = slot(
    11,
    WINFUNCTYPE(c_long, c_void_p, POINTER(GUID), POINTER(c_ushort), POINTER(GUID)),
)
lang = c_ushort(0)
active = GUID()
hrc = f_get_active(self_ptr, byref(parse_guid(OUR_CLSID)), byref(lang), byref(active))
print("GetActiveLanguageProfile(ours) -> %s  langid=0x%04X profile=%s" % (hr(hrc), lang.value, guid_str(active)))

# --- slot 8: GetDefaultLanguageProfile(langid, catid, CLSID*, GUID*) ---
f_get_default = slot(
    8,
    WINFUNCTYPE(c_long, c_void_p, c_ushort, POINTER(GUID), POINTER(GUID), POINTER(GUID)),
)
d_clsid = GUID()
d_prof = GUID()
hrc = f_get_default(self_ptr, ZH_LANGID, byref(parse_guid(GUID_TFCAT_TIP_KEYBOARD)), byref(d_clsid), byref(d_prof))
print("GetDefaultLanguageProfile(0804,KEYBOARD) -> %s clsid=%s profile=%s" % (hr(hrc), guid_str(d_clsid), guid_str(d_prof)))

# --- slot 10: ActivateLanguageProfile(rclsid, langid, guidProfile) ---
f_activate = slot(
    10,
    WINFUNCTYPE(c_long, c_void_p, POINTER(GUID), c_ushort, POINTER(GUID)),
)
hrc = f_activate(self_ptr, byref(parse_guid(OUR_CLSID)), ZH_LANGID, byref(parse_guid(OUR_PROFILE)))
print("ActivateLanguageProfile(ours)  -> %s" % hr(hrc))

hrc = f_get_active(self_ptr, byref(parse_guid(OUR_CLSID)), byref(lang), byref(active))
print("GetActiveLanguageProfile again -> %s  langid=0x%04X profile=%s" % (hr(hrc), lang.value, guid_str(active)))
