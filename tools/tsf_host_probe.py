"""Full TSF host probe v4 - the missing condition: REAL KEYSTROKES through TSF.

v3 proved that profile activation alone never instantiates a TIP: even the
positive control (Microsoft Pinyin) did not spawn ChsIME.exe with a focused
window and an activated profile. Reason: msctf is LAZY. It does not create a
text service because a profile is active; it creates one when a KEY actually
arrives, because only then does it need the TIP's key event sink.

Every real TSF host does this in its window procedure:

    case WM_KEYDOWN:
        if (pKeystrokeMgr->TestKeyDown(wParam, lParam, &fEaten) == S_OK && fEaten)
            pKeystrokeMgr->KeyDown(wParam, lParam, &fEaten);   // deliver to TIP

v2/v3 never sent a single key to TSF, so no TIP was ever needed. v4 adds the
keystroke path plus the earlier fixes (shown+focused window, profile active
before thread-manager activation).

Vtable orders from msctf.idl (two independent mirrors agreed):
  ITfThreadMgr    aa80e801-2021-11d2-93e0-0060b067b86e
     3 Activate, 5 CreateDocumentMgr, 8 SetFocus, 9 AssociateFocus
  ITfDocumentMgr aa80e7f4-2021-11d2-93e0-0060b067b86e
     3 CreateContext, 4 Push
  ITfKeystrokeMgr aa80e7f0-2021-11d2-93e0-0060b067b86e
     3 AdviseKeyEventSink, 4 UnadviseKeyEventSink, 5 GetForeground,
     6 TestKeyDown, 7 TestKeyUp, 8 KeyDown, 9 KeyUp
  ITfInputProcessorProfiles 1F02B6C5-7842-4EE6-8A0B-9A24183A95CA
     10 ActivateLanguageProfile, 17 EnableLanguageProfile, 18 IsEnabledLanguageProfile
CLSID_TF_ThreadMgr {529A9E6B-6587-4F23-AB9E-9C7D683E3C50} verified in HKCR (msctf.dll).
"""

import ctypes
import ctypes.wintypes
import os
import sys
import time
from ctypes import WINFUNCTYPE, POINTER, byref, cast, c_void_p, c_long, c_ulong, c_ushort, c_ubyte, c_int, c_uint, c_wchar_p

OUR_CLSID = "{7A1B4C9E-2D3F-4E5A-9B6C-1D2E3F4A5B6C}"
OUR_PROFILE = "{9E7C4B1A-3D2F-4E5A-8B6C-1D2E3F4A5B6D}"
MS_PINYIN_CLSID = "{81D4E9C9-1D3B-41BC-9E6C-4B40BF79E35E}"
MS_PINYIN_PROFILE = "{FA550B04-5AD7-411F-A5AC-CA038EC515D7}"
TABLE_CLSID = "{E429B25A-E5D3-4D1F-9BE3-0C608477E3A1}"
TABLE_PROFILE = "{037B2C25-480C-4D7F-B027-D6CA6B69788A}"
TABLE_LANGID = 0x0404
ZH_LANGID = 0x0804

CLSID_TF_THREAD_MGR = "{529A9E6B-6587-4F23-AB9E-9C7D683E3C50}"
IID_ITF_THREAD_MGR = "{AA80E801-2021-11D2-93E0-0060B067B86E}"
IID_ITF_KEYSTROKE_MGR = "{AA80E7F0-2021-11D2-93E0-0060B067B86E}"
CLSID_TF_INPUT_PROCESSOR_PROFILES = "{33C53A50-F456-4884-B049-85FD643ECFED}"
IID_ITF_INPUT_PROCESSOR_PROFILES = "{1F02B6C5-7842-4EE6-8A0B-9A24183A95CA}"
GUID_TFCAT_TIP_KEYBOARD = "{34745C63-B2F0-4784-8B67-5E12C8701A31}"

LOG = os.path.join(os.environ["LOCALAPPDATA"], "MarinIME", "marin_debug.log")
WM_KEYDOWN = 0x0100
WM_KEYUP = 0x0101

TIP = sys.argv[1] if len(sys.argv) > 1 else "ours"
if TIP == "ms":
    ACT_CLSID, ACT_PROFILE, ACT_LANGID, TIP_LABEL, EXPECT_DLL = MS_PINYIN_CLSID, MS_PINYIN_PROFILE, ZH_LANGID, "Microsoft Pinyin", "ChsIME.exe"
elif TIP == "table":
    ACT_CLSID, ACT_PROFILE, ACT_LANGID, TIP_LABEL, EXPECT_DLL = TABLE_CLSID, TABLE_PROFILE, TABLE_LANGID, "TableTextService", "TableTextService.dll"
else:
    ACT_CLSID, ACT_PROFILE, ACT_LANGID, TIP_LABEL, EXPECT_DLL = OUR_CLSID, OUR_PROFILE, ZH_LANGID, "MarinIME", "marin_tsf.dll"


class GUID(ctypes.Structure):
    _fields_ = [("Data1", c_ulong), ("Data2", c_ushort), ("Data3", c_ushort), ("Data4", c_ubyte * 8)]


def parse_guid(s):
    a, b, c, d, e = s.strip("{}").split("-")
    tail = [int(d[i:i + 2], 16) for i in range(0, 4, 2)] + [int(e[i:i + 2], 16) for i in range(0, 12, 2)]
    return GUID(int(a, 16), int(b, 16), int(c, 16), (c_ubyte * 8)(*tail))


def hr(x):
    return "0x%08X" % (x & 0xFFFFFFFF)


def slot(p, n, proto):
    vt = cast(p, POINTER(c_void_p)).contents.value
    return proto(cast(vt + n * 8, POINTER(c_void_p)).contents.value)


def log_lines():
    try:
        with open(LOG, "r", encoding="utf-8", errors="replace") as f:
            return f.read().splitlines()
    except OSError:
        return []


def chsime_pids():
    import subprocess
    out = subprocess.run(["tasklist", "/fi", "imagename eq ChsIME.exe", "/fo", "csv", "/nh"],
                         capture_output=True, encoding="gbk", errors="replace").stdout
    pids = []
    for line in out.splitlines():
        parts = line.split('","')
        if len(parts) > 1 and parts[1].isdigit():
            pids.append(int(parts[1]))
    return pids


before = len(log_lines())
chsime_before = chsime_pids()

user32 = ctypes.windll.user32
kernel32 = ctypes.windll.kernel32
ole32 = ctypes.windll.ole32

# Filled in once the keystroke manager exists; the window procedure needs it.
KM = c_void_p()
TIM = c_void_p()


def pump(seconds):
    deadline = time.time() + seconds
    msg = ctypes.wintypes.MSG()
    while time.time() < deadline:
        while user32.PeekMessageW(byref(msg), None, 0, 0, 1):
            user32.TranslateMessage(byref(msg))
            user32.DispatchMessageW(byref(msg))
        time.sleep(0.02)


# ---------------------------------------------------------------- real window
WNDPROC = WINFUNCTYPE(c_long, c_void_p, c_uint, c_void_p, c_void_p)


class WNDCLASSEX(ctypes.Structure):
    _fields_ = [
        ("cbSize", c_uint), ("style", c_uint), ("lpfnWndProc", c_void_p),
        ("cbClsExtra", c_int), ("cbWndExtra", c_int), ("hInstance", c_void_p),
        ("hIcon", c_void_p), ("hCursor", c_void_p), ("hbrBackground", c_void_p),
        ("lpszMenuName", c_wchar_p), ("lpszClassName", c_wchar_p), ("hIconSm", c_void_p),
    ]


@WNDPROC
def wndproc(hwnd, msg, wp, lp):
    # The real host pattern: ask TSF whether the key is eaten, then deliver it.
    if msg in (WM_KEYDOWN, WM_KEYUP) and KM.value:
        down = msg == WM_KEYDOWN
        eaten = c_int(0)
        fn = slot(KM, 8 if down else 9,
                  WINFUNCTYPE(c_long, c_void_p, c_void_p, c_void_p, POINTER(c_int)))
        hrc = fn(KM.value, wp, lp, byref(eaten))
        print("    ITfKeystrokeMgr::%s(vk=0x%02X) -> %s eaten=%d"
              % ("KeyDown" if down else "KeyUp", wp & 0xFF, hr(hrc), eaten.value))
        if eaten.value:
            return 1
    return user32.DefWindowProcW(hwnd, msg, wp, lp)


user32.DefWindowProcW.restype = c_long
user32.DefWindowProcW.argtypes = [c_void_p, c_uint, c_void_p, c_void_p]
user32.ShowWindow.argtypes = [c_void_p, c_int]
user32.UpdateWindow.argtypes = [c_void_p]
user32.SetForegroundWindow.argtypes = [c_void_p]
user32.SetForegroundWindow.restype = c_int
user32.GetForegroundWindow.restype = c_void_p
user32.GetFocus.restype = c_void_p
user32.SetFocus.argtypes = [c_void_p]
user32.SetFocus.restype = c_void_p
user32.PeekMessageW.argtypes = [POINTER(ctypes.wintypes.MSG), c_void_p, c_uint, c_uint, c_uint]
user32.TranslateMessage.argtypes = [POINTER(ctypes.wintypes.MSG)]
user32.DispatchMessageW.argtypes = [POINTER(ctypes.wintypes.MSG)]
user32.SendMessageW.argtypes = [c_void_p, c_uint, c_void_p, c_void_p]
user32.SendMessageW.restype = c_void_p
ole32.CoInitializeEx.restype = c_long
ole32.CoInitializeEx.argtypes = [c_void_p, c_ulong]

wc = WNDCLASSEX()
wc.cbSize = ctypes.sizeof(WNDCLASSEX)
wc.lpfnWndProc = cast(wndproc, c_void_p)
wc.hInstance = kernel32.GetModuleHandleW(None)
wc.lpszClassName = "TSFProbeHost"
atom = user32.RegisterClassExW(byref(wc))
hwnd = user32.CreateWindowExW(0, "TSFProbeHost", "probe", 0x10CF0000, 0, 0, 320, 240, None, None, wc.hInstance, None)
print("RegisterClassEx -> %s" % atom)
print("CreateWindowEx -> %s" % hex(hwnd or 0))
if not hwnd:
    raise SystemExit("no window")

user32.ShowWindow(hwnd, 1)          # SW_SHOWNORMAL
user32.UpdateWindow(hwnd)

# ---- GAP: the window must be the FOREGROUND window, not merely thread-focused.
# TSF gates key delivery on foreground (AdviseKeyEventSink's fForeground), so a
# non-foreground thread's keys never reach any TIP and msctf has no reason to
# instantiate one. SetForegroundWindow normally fails here because a console
# app cannot steal the foreground - the AttachThreadInput trick makes it legal.
kernel32.GetCurrentThreadId.restype = c_ulong
user32.GetWindowThreadProcessId.argtypes = [c_void_p, POINTER(c_ulong)]
user32.GetWindowThreadProcessId.restype = c_ulong
user32.AttachThreadInput.restype = c_int
user32.AttachThreadInput.argtypes = [c_ulong, c_ulong, c_int]

my_tid = kernel32.GetCurrentThreadId()
fgwnd0 = user32.GetForegroundWindow()
fg_pid = c_ulong(0)
fg_tid = user32.GetWindowThreadProcessId(fgwnd0, byref(fg_pid)) if fgwnd0 else 0
print("my_tid=%d  foreground=%s tid=%d" % (my_tid, hex(fgwnd0 or 0), fg_tid))
if fg_tid and fg_tid != my_tid:
    a1 = user32.AttachThreadInput(my_tid, fg_tid, 1)
    fg = user32.SetForegroundWindow(hwnd)
    user32.AttachThreadInput(my_tid, fg_tid, 0)
    print("AttachThreadInput=%d  SetForegroundWindow -> %s" % (a1, fg))
else:
    fg = user32.SetForegroundWindow(hwnd)
    print("SetForegroundWindow -> %s" % fg)
pump(1.0)
print("GetForegroundWindow -> %s (hwnd=%s)  focus=%s  foreground? %s" % (
    hex(user32.GetForegroundWindow() or 0), hex(hwnd), hex(user32.GetFocus() or 0),
    "YES" if user32.GetForegroundWindow() == hwnd else "NO"))

ole32.CoInitializeEx(None, 2)        # COINIT_APARTMENTTHREADED

# ------------------------------------------------------------- thread manager
hrc = ole32.CoCreateInstance(byref(parse_guid(CLSID_TF_THREAD_MGR)), None, 1,
                             byref(parse_guid(IID_ITF_THREAD_MGR)), byref(TIM))
print("CoCreateInstance(TF_ThreadMgr) -> %s" % hr(hrc))
if hrc != 0 or not TIM.value:
    raise SystemExit("no thread manager")

profiles = c_void_p()
hrc = ole32.CoCreateInstance(byref(parse_guid(CLSID_TF_INPUT_PROCESSOR_PROFILES)), None, 1,
                             byref(parse_guid(IID_ITF_INPUT_PROCESSOR_PROFILES)), byref(profiles))
print("CoCreateInstance(TF_InputProcessorProfiles) -> %s" % hr(hrc))

# NOTE: do NOT activate the profile before the thread manager exists. A fresh
# ITfThreadMgr initialises its active profile from the user default and wipes an
# earlier activation (GetActiveLanguageProfile then returns S_FALSE/langid=0,
# and msctf routes keys to nobody -> eaten=0, no TIP instantiated). Activate
# AFTER the thread manager is up - that is what a real host does.

tid = c_ulong(0)
hrc = slot(TIM, 3, WINFUNCTYPE(c_long, c_void_p, POINTER(c_ulong)))(TIM.value, byref(tid))
print("ITfThreadMgr::Activate -> %s tid=%d" % (hr(hrc), tid.value))

dim = c_void_p()
hrc = slot(TIM, 5, WINFUNCTYPE(c_long, c_void_p, POINTER(c_void_p)))(TIM.value, byref(dim))
print("ITfThreadMgr::CreateDocumentMgr -> %s" % hr(hrc))

ctx = c_void_p()
cookie = c_ulong(0)
hrc = slot(dim, 3, WINFUNCTYPE(c_long, c_void_p, c_ulong, c_ulong, c_void_p,
                               POINTER(c_void_p), POINTER(c_ulong)))(
    dim.value, tid.value, 0, None, byref(ctx), byref(cookie))
print("ITfDocumentMgr::CreateContext -> %s" % hr(hrc))

hrc = slot(dim, 4, WINFUNCTYPE(c_long, c_void_p, c_void_p))(dim.value, ctx.value)
print("ITfDocumentMgr::Push -> %s" % hr(hrc))

prev = c_void_p()
hrc = slot(TIM, 9, WINFUNCTYPE(c_long, c_void_p, c_void_p, c_void_p, POINTER(c_void_p)))(
    TIM.value, hwnd, dim.value, byref(prev))
print("ITfThreadMgr::AssociateFocus -> %s" % hr(hrc))

hrc = slot(TIM, 8, WINFUNCTYPE(c_long, c_void_p, c_void_p))(TIM.value, dim.value)
print("ITfThreadMgr::SetFocus -> %s" % hr(hrc))

# The keystroke manager is what makes TSF see keys at all.
hrc = slot(TIM, 0, WINFUNCTYPE(c_long, c_void_p, POINTER(GUID), POINTER(c_void_p)))(
    TIM.value, byref(parse_guid(IID_ITF_KEYSTROKE_MGR)), byref(KM))
print("ITfThreadMgr::QueryInterface(ITfKeystrokeMgr) -> %s" % hr(hrc))

# Now switch the IME, the way the user does while the window is focused.
hrc = slot(profiles, 10, WINFUNCTYPE(c_long, c_void_p, POINTER(GUID), c_ushort, POINTER(GUID)))(
    profiles.value, byref(parse_guid(ACT_CLSID)), ACT_LANGID, byref(parse_guid(ACT_PROFILE)))
print("ActivateLanguageProfile(%s) -> %s" % (TIP_LABEL, hr(hrc)))
pump(0.5)

# Diagnostics: which TIP does msctf think is foreground, and which profile is
# actually active in THIS thread? Correct IDL signature:
#   slot 11 GetActiveLanguageProfile([in] REFCLSID rclsid, [out] LANGID*, [out] GUID*)
def active_profile(prof_obj):
    lang = c_ushort(0)
    apr = GUID()
    hrc = slot(prof_obj, 11, WINFUNCTYPE(c_long, c_void_p, POINTER(GUID), POINTER(c_ushort),
                                         POINTER(GUID)))(
        prof_obj.value, byref(parse_guid(ACT_CLSID)), byref(lang), byref(apr))
    return hrc, lang.value, apr


if KM.value:
    fgclsid = GUID()
    hrc = slot(KM, 5, WINFUNCTYPE(c_long, c_void_p, POINTER(GUID)))(KM.value, byref(fgclsid))
    print("ITfKeystrokeMgr::GetForeground -> %s clsid=%s" % (hr(hrc), str(fgclsid.Data1)))

h, lv, pv = active_profile(profiles)
print("GetActiveLanguageProfile(standalone) -> %s langid=0x%04X profile=%s" % (hr(h), lv, pv))

# Real hosts also obtain ITfInputProcessorProfiles FROM THE THREAD MANAGER.
# If the standalone object only sets the system default, activation through the
# thread manager's own copy is what actually changes this thread's profile.
profiles_tim = c_void_p()
hrc = slot(TIM, 0, WINFUNCTYPE(c_long, c_void_p, POINTER(GUID), POINTER(c_void_p)))(
    TIM.value, byref(parse_guid(IID_ITF_INPUT_PROCESSOR_PROFILES)), byref(profiles_tim))
print("ITfThreadMgr::QueryInterface(ITfInputProcessorProfiles) -> %s" % hr(hrc))
if profiles_tim.value:
    hrc = slot(profiles_tim, 10, WINFUNCTYPE(c_long, c_void_p, POINTER(GUID), c_ushort, POINTER(GUID)))(
        profiles_tim.value, byref(parse_guid(ACT_CLSID)), ACT_LANGID, byref(parse_guid(ACT_PROFILE)))
    print("ActivateLanguageProfile(%s) via thread mgr -> %s" % (TIP_LABEL, hr(hrc)))
    pump(0.5)
    h, lv, pv = active_profile(profiles_tim)
    print("GetActiveLanguageProfile(thread mgr) -> %s langid=0x%04X profile=%s" % (hr(h), lv, pv))
print("  (target: clsid=%s profile=%s)" % (ACT_CLSID, ACT_PROFILE))
pump(2.0)


# ------------------------------------------------------------- type real keys
def type_keys(text):
    for ch in text:
        vk = ord(ch.upper())
        print("  -> typing '%s'" % ch)
        user32.SendMessageW(hwnd, WM_KEYDOWN, vk, 0x001E0001)
        pump(0.25)
        user32.SendMessageW(hwnd, WM_KEYUP, vk, 0xC01E0001)
        pump(0.25)


print("=== typing 'nihao' through TSF ===")
type_keys("nihao")
pump(2.0)

# Realistic follow-up: click into a NEW text field, then type again.
dim2 = c_void_p()
hrc = slot(TIM, 5, WINFUNCTYPE(c_long, c_void_p, POINTER(c_void_p)))(TIM.value, byref(dim2))
print("ITfThreadMgr::CreateDocumentMgr #2 -> %s" % hr(hrc))
prev2 = c_void_p()
hrc = slot(TIM, 9, WINFUNCTYPE(c_long, c_void_p, c_void_p, c_void_p, POINTER(c_void_p)))(
    TIM.value, hwnd, dim2.value, byref(prev2))
print("ITfThreadMgr::AssociateFocus #2 -> %s" % hr(hrc))
ctx2 = c_void_p()
cookie2 = c_ulong(0)
hrc = slot(dim2, 3, WINFUNCTYPE(c_long, c_void_p, c_ulong, c_ulong, c_void_p,
                                POINTER(c_void_p), POINTER(c_ulong)))(
    dim2.value, tid.value, 0, None, byref(ctx2), byref(cookie2))
print("ITfDocumentMgr::CreateContext #2 -> %s" % hr(hrc))
hrc = slot(dim2, 4, WINFUNCTYPE(c_long, c_void_p, c_void_p))(dim2.value, ctx2.value)
print("ITfDocumentMgr::Push #2 -> %s" % hr(hrc))
print("=== typing 'nihao' again in the new context ===")
type_keys("nihao")
pump(2.0)

# ------------------------------------------------------------------- report
k32 = ctypes.windll.kernel32
k32.GetModuleHandleW.restype = c_void_p
k32.GetModuleHandleW.argtypes = [ctypes.c_wchar_p]
print("")
print("=== host validity (msctf auto-instantiates these UI TIPs) ===")
for dll in ("msctf.dll", "tiptsf.dll", "msctfui.dll"):
    print("  %-14s loaded: %s" % (dll, "YES" if k32.GetModuleHandleW(dll) else "NO"))
print("=== target TIP ===")
print("  %-22s loaded: %s" % (EXPECT_DLL, "YES" if k32.GetModuleHandleW(EXPECT_DLL) else "NO"))


# Full module enumeration: does ANY text service DLL live in this process?
class MODULEENTRY32(ctypes.Structure):
    _fields_ = [("dwSize", c_ulong), ("th32ModuleID", c_ulong), ("th32ProcessID", c_ulong),
                ("GlblcntUsage", c_ulong), ("ProccntUsage", c_ulong), ("modBaseAddr", c_void_p),
                ("modBaseSize", c_ulong), ("hModule", c_void_p), ("szModule", c_char * 256),
                ("szExePath", c_char * 260)]


k32.CreateToolhelp32Snapshot.restype = c_void_p
k32.CreateToolhelp32Snapshot.argtypes = [c_ulong, c_ulong]
k32.Module32FirstW.argtypes = [c_void_p, POINTER(MODULEENTRY32)]
k32.Module32NextW.argtypes = [c_void_p, POINTER(MODULEENTRY32)]
snap = k32.CreateToolhelp32Snapshot(0x00000008, k32.GetCurrentProcessId())
names = []
if snap and snap != ctypes.c_void_p(-1).value:
    me = MODULEENTRY32()
    me.dwSize = ctypes.sizeof(MODULEENTRY32)
    if k32.Module32FirstW(snap, byref(me)):
        while True:
            names.append(me.szModule.decode("ascii", "replace"))
            if not k32.Module32NextW(snap, byref(me)):
                break
    k32.CloseHandle(snap)
print("=== all %d modules loaded in this process ===" % len(names))
print("  " + ", ".join(sorted(names)))

if TIP == "ms":
    chsime_after = chsime_pids()
    spawned = sorted(set(chsime_after) - set(chsime_before))
    print("=== positive control (ChsIME.exe) ===")
    print("  before: %s  after: %s  spawned: %s" % (chsime_before, chsime_after, spawned if spawned else "NONE"))

new = log_lines()[before:]
print("=== %d new log line(s) ===" % len(new))
for line in new:
    print("  " + line)

if TIP == "table":
    hrc = slot(profiles, 17, WINFUNCTYPE(c_long, c_void_p, POINTER(GUID), c_ushort, POINTER(GUID), c_int))(
        profiles.value, byref(parse_guid(ACT_CLSID)), ACT_LANGID, byref(parse_guid(ACT_PROFILE)), 0)
    print("EnableLanguageProfile(table, FALSE) -> %s (restored)" % hr(hrc))
