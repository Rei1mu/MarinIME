"""Call the two ITfInputProcessorProfiles methods Weasel uses and we do not.

Weasel's installer (WeaselSetup/imesetup.cpp) does, after regsvr32:

    pProfiles->EnableLanguageProfile(clsid, langid, guidProfile, TRUE);
    pProfiles->EnableLanguageProfileByDefault(clsid, langid, guidProfile, TRUE);

Weasel registers 5 language profiles this way. MarinIME never calls either and
instead hand-writes `HKCU\\SOFTWARE\\Microsoft\\CTF\\TIP\\{clsid}\\LanguageProfile
\\...\\Enable = 1`. That is the registry outcome the API is supposed to produce,
but writing it by hand does not put CTF in the state where it will create the
text service - so `ActivateProfile` returns S_OK, `GetActiveProfile` reports
MarinIME as the active INPUTPROCESSOR, and the DLL is still never loaded.

`EnableLanguageProfile` is per-user (HKCU), so this needs no administrator.
`EnableLanguageProfileByDefault` is machine-wide (HKLM) and does.

The interface is ITfInputProcessorProfiles, NOT the ITfInputProcessorProfileMgr
used everywhere else in this project:

  IID_ITfInputProcessorProfiles = 1F02B6C5-7842-4EE6-8A0B-9A24183A95CA

vtable order (after IUnknown), from msctf.idl:
  3 Register            4 Unregister          5 AddLanguageProfile
  6 RemoveLanguageProfile                    7 EnumInputProcessorInfo
  8 GetDefaultLanguageProfile                 9 SetDefaultLanguageProfile
 10 ActivateLanguageProfile                  11 GetActiveLanguageProfile
 12 GetLanguageProfileDescription            13 GetCurrentLanguage
 14 ChangeCurrentLanguage                    15 GetLanguageList
 16 EnumLanguageProfiles                     17 EnableLanguageProfile
 18 IsEnabledLanguageProfile                 19 EnableLanguageProfileByDefault
 20 SubstituteKeyboardLayout

Run:  python tools/enable_profile.py
"""

import ctypes
import sys
from ctypes import wintypes

CLSID_MARIN = "{7A1B4C9E-2D3F-4E5A-9B6C-1D2E3F4A5B6C}"
PROFILE_MARIN = "{9E7C4B1A-3D2F-4E5A-8B6C-1D2E3F4A5B6D}"
CLSID_TF_INPUTPROCESSORPROFILES = "{33C53A50-F456-4884-B049-85FD643ECFED}"
IID_ITfInputProcessorProfiles = "{1F02B6C5-7842-4EE6-8A0B-9A24183A95CA}"

LANGID_ZH_CN = 0x0804

# A real in-proc Microsoft TIP, as a canary that this interface behaves as
# expected before we touch our own profile.
CANARY = ("{8613E14C-D0C0-4161-AC0F-1DD2563286BC}",  # Tablet PC Correction
          "{B37D4237-8D1A-412E-9026-538FE16DF216}", 0x0409)

ole32 = ctypes.WinDLL("ole32")


class GUID(ctypes.Structure):
    _fields_ = [("D1", wintypes.DWORD), ("D2", wintypes.WORD),
                ("D3", wintypes.WORD), ("D4", ctypes.c_ubyte * 8)]


def guid(s):
    import uuid
    g = GUID()
    ctypes.memmove(ctypes.byref(g), uuid.UUID(s).bytes_le, 16)
    return g


def hr(x):
    return "S_OK" if x == 0 else "%#010x" % (x & 0xFFFFFFFF)


def fmt_guid_bytes(b):
    import uuid
    return str(uuid.UUID(bytes_le=b)).upper()


def main():
    ole32.CoInitializeEx(None, 2)

    obj = ctypes.c_void_p()
    r = ole32.CoCreateInstance(
        ctypes.byref(guid(CLSID_TF_INPUTPROCESSORPROFILES)), None, 1,
        ctypes.byref(guid(IID_ITfInputProcessorProfiles)),
        ctypes.byref(obj))
    print(f"CoCreateInstance(ITfInputProcessorProfiles) -> {hr(r)}")
    if r != 0 or not obj:
        raise SystemExit("wrong IID - the interface could not be obtained")

    v = ctypes.cast(obj, ctypes.POINTER(ctypes.POINTER(ctypes.c_void_p))).contents
    IsEnabled = ctypes.WINFUNCTYPE(ctypes.c_long, ctypes.c_void_p,
                                   ctypes.POINTER(GUID), wintypes.WORD,
                                   ctypes.POINTER(GUID),
                                   ctypes.POINTER(ctypes.c_int))(v[18])
    Enable = ctypes.WINFUNCTYPE(ctypes.c_long, ctypes.c_void_p,
                                ctypes.POINTER(GUID), wintypes.WORD,
                                ctypes.POINTER(GUID),
                                ctypes.c_int)(v[17])
    EnableByDefault = ctypes.WINFUNCTYPE(
        ctypes.c_long, ctypes.c_void_p, ctypes.POINTER(GUID), wintypes.WORD,
        ctypes.POINTER(GUID), ctypes.c_int)(v[19])

    # Canary first: if IsEnabledLanguageProfile is really slot 18, this must
    # return a plain 0/1 for a TIP that is definitely disabled.
    for label, clsid, profile, langid in (("canary TabletPC", *CANARY),
                                          ("MarinIME", CLSID_MARIN,
                                           PROFILE_MARIN, LANGID_ZH_CN)):
        flag = ctypes.c_int(-1)
        r = IsEnabled(obj, ctypes.byref(guid(clsid)), langid,
                     ctypes.byref(guid(profile)), ctypes.byref(flag))
        print(f"\n{label} (langid=0x{langid:04x})")
        print(f"  IsEnabledLanguageProfile -> {hr(r)} value={flag.value}")

    def enable(label, clsid, profile, langid):
        r = Enable(obj, ctypes.byref(guid(clsid)), langid,
                   ctypes.byref(guid(profile)), 1)
        print(f"\n{label}: EnableLanguageProfile(TRUE) -> {hr(r)}")
        r2 = EnableByDefault(obj, ctypes.byref(guid(clsid)), langid,
                            ctypes.byref(guid(profile)), 1)
        print(f"{label}: EnableLanguageProfileByDefault(TRUE) -> {hr(r2)}")
        flag = ctypes.c_int(-1)
        r3 = IsEnabled(obj, ctypes.byref(guid(clsid)), langid,
                      ctypes.byref(guid(profile)), ctypes.byref(flag))
        print(f"{label}: IsEnabledLanguageProfile now -> {hr(r3)} value={flag.value}")
        return r == 0

    ok = enable("MarinIME", CLSID_MARIN, PROFILE_MARIN, LANGID_ZH_CN)
    print("\nMarinIME profile enabled for this user" if ok
          else "\nEnableLanguageProfile FAILED")


if __name__ == "__main__":
    main()
