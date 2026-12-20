"""TSF host probe v5 - a REAL RichEdit control as the host.

Why v5: v2-v4 were synthetic hosts (raw ITfThreadMgr + hand-made context) and
never instantiated ANY TIP - not even msctf's own UI TIPs - so they proved
nothing about our DLL. Meltype and WindInput both validate their TIPs inside a
**RichEdit** control: RichEdit (msftedit.dll, RICHEDIT50W) is a shipping TSF
host - it owns the thread manager, an ITextStoreACP, composition and the
keystroke routing. If our TIP is sound, it must come alive in here.

Research conclusion being tested (ConHost + WindInput, see memory 2026-10-22):
  ITfThreadMgr::Activate is what loads TIPs into the host process, and hosts
  re-activate when the window gains focus / the language profile changes.
  RichEdit does exactly that when the control is created and gets focus.

Sequence:
  1. LoadLibraryW(msftedit.dll), create a parent window + RICHEDIT50W child
  2. Show + force foreground (AttachThreadInput trick - console apps cannot
     steal the foreground directly)
  3. Activate our language profile (the user "switches IME")
  4. SetFocus(RichEdit) -> RichEdit creates/activates its TSF thread manager
  5. Type "nihao" with real SendInput keystrokes
  6. Read the RichEdit text: if the TIP composed, the pinyin shows up in the
     control - a real end-to-end observable that needs no logs
  7. Also report whether marin_tsf.dll is loaded in this process + log lines

Vtable orders from msctf.idl (two independent mirrors agreed):
  ITfInputProcessorProfiles 1F02B6C5-7842-4EE6-8A0B-9A24183A95CA
     10 ActivateLanguageProfile, 11 GetActiveLanguageProfile,
     17 EnableLanguageProfile, 18 IsEnabledLanguageProfile
CLSID_TF_InputProcessorProfiles {33C53A50-F456-4884-B049-85FD643ECFED} (HKCR).
"""

import ctypes
import ctypes.wintypes
import os
import sys
import time
from ctypes import WINFUNCTYPE, POINTER, byref, cast, c_void_p, c_char, c_long, c_ulong, c_ushort, c_ubyte, c_int, c_uint, c_wchar_p

OUR_CLSID = "{7A1B4C9E-2D3F-4E5A-9B6C-1D2E3F4A5B6C}"
OUR_PROFILE = "{9E7C4B1A-3D2F-4E5A-8B6C-1D2E3F4A5B6D}"
MS_PINYIN_CLSID = "{81D4E9C9-1D3B-41BC-9E6C-4B40BF79E35E}"
MS_PINYIN_PROFILE = "{FA550B04-5AD7-411F-A5AC-CA038EC515D7}"
ZH_LANGID = 0x0804

CLSID_TF_INPUT_PROCESSOR_PROFILES = "{33C53A50-F456-4884-B049-85FD643ECFED}"
IID_ITF_INPUT_PROCESSOR_PROFILES = "{1F02B6C5-7842-4EE6-8A0B-9A24183A95CA}"

LOG = os.path.join(os.environ["LOCALAPPDATA"], "MarinIME", "marin_debug.log")
WM_KEYDOWN = 0x0100
WM_KEYUP = 0x0101
WM_GETTEXT = 0x000D
WM_GETTEXTLENGTH = 0x000E
INPUT_KEYBOARD = 1
KEYEVENTF_KEYUP = 0x0002

TIP = sys.argv[1] if len(sys.argv) > 1 else "ours"
if TIP == "ms":
    ACT_CLSID, ACT_PROFILE, TIP_LABEL, EXPECT_DLL = MS_PINYIN_CLSID, MS_PINYIN_PROFILE, "Microsoft Pinyin", "ChsIME.exe"
elif TIP == "plain":
    # Baseline: no IME activation at all - just verify keystrokes reach the
    # RichEdit. If "abc" does not appear, the input path itself is broken.
    ACT_CLSID, ACT_PROFILE, TIP_LABEL, EXPECT_DLL = None, None, "(no IME)", "(none)"
else:
    ACT_CLSID, ACT_PROFILE, TIP_LABEL, EXPECT_DLL = OUR_CLSID, OUR_PROFILE, "MarinIME", "marin_tsf.dll"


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


before = len(log_lines())

user32 = ctypes.windll.user32
kernel32 = ctypes.windll.kernel32
ole32 = ctypes.windll.ole32

# COM must be initialized BEFORE any window is created: RichEdit builds its TSF
# host (thread manager + context + text store) while the control is being
# created, and that silently fails on a thread without COM.
ole32.CoInitializeEx.restype = c_long
ole32.CoInitializeEx.argtypes = [c_void_p, c_ulong]
print("CoInitializeEx(STA) -> %s" % hr(ole32.CoInitializeEx(None, 2)))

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
user32.SendMessageW.restype = c_void_p
user32.SendMessageW.argtypes = [c_void_p, c_uint, c_void_p, c_void_p]
user32.GetWindowThreadProcessId.argtypes = [c_void_p, POINTER(c_ulong)]
user32.GetWindowThreadProcessId.restype = c_ulong
user32.AttachThreadInput.restype = c_int
user32.AttachThreadInput.argtypes = [c_ulong, c_ulong, c_int]
kernel32.GetCurrentThreadId.restype = c_ulong
kernel32.GetModuleHandleW.restype = c_void_p
kernel32.GetModuleHandleW.argtypes = [ctypes.c_wchar_p]
kernel32.LoadLibraryW.restype = c_void_p
kernel32.LoadLibraryW.argtypes = [ctypes.c_wchar_p]
ole32.CoInitializeEx.restype = c_long
ole32.CoInitializeEx.argtypes = [c_void_p, c_ulong]


class KEYBDINPUT(ctypes.Structure):
    _fields_ = [("wVk", c_ushort), ("wScan", c_ushort), ("dwFlags", c_ulong),
                ("time", c_ulong), ("dwExtraInfo", c_void_p)]


class INPUT(ctypes.Structure):
    _fields_ = [("type", c_ulong), ("ki", KEYBDINPUT)]


user32.PostMessageW.restype = c_int
user32.PostMessageW.argtypes = [c_void_p, c_uint, c_void_p, c_void_p]
user32.CreateWindowExW.restype = c_void_p
user32.CreateWindowExW.argtypes = [c_ulong, c_wchar_p, c_wchar_p, c_ulong, c_int, c_int,
                                   c_int, c_int, c_void_p, c_void_p, c_void_p, c_void_p]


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
    return user32.DefWindowProcW(hwnd, msg, wp, lp)


# RichEdit must be loaded before its window class exists.
re_lib = kernel32.LoadLibraryW("msftedit.dll")
print("LoadLibrary(msftedit.dll) -> %s" % hex(re_lib or 0))

wc = WNDCLASSEX()
wc.cbSize = ctypes.sizeof(WNDCLASSEX)
wc.lpfnWndProc = cast(wndproc, c_void_p)
wc.hInstance = kernel32.GetModuleHandleW(None)
wc.lpszClassName = "TSFRichEditHost"
atom = user32.RegisterClassExW(byref(wc))
hwnd = user32.CreateWindowExW(0, "TSFRichEditHost", "probe host", 0x10CF0000,
                              0, 0, 480, 320, None, None, wc.hInstance, None)
print("parent window -> %s" % hex(hwnd or 0))
if not hwnd:
    raise SystemExit("no parent window")

# WS_CHILD|WS_VISIBLE|WS_VSCROLL|ES_MULTILINE|ES_AUTOVSCROLL, fills the parent
RE_STYLE = 0x40000000 | 0x10000000 | 0x00200000 | 0x0004 | 0x0040
re_hwnd = user32.CreateWindowExW(0x200, "RICHEDIT50W", "", RE_STYLE,
                                 0, 0, 480, 320, hwnd, None, wc.hInstance, None)
print("RICHEDIT50W -> %s" % hex(re_hwnd or 0))
if not re_hwnd:
    raise SystemExit("no RichEdit control")

user32.ShowWindow(hwnd, 1)
user32.UpdateWindow(hwnd)

# force foreground (console app -> AttachThreadInput first). Keep the attach:
# detaching immediately after SetForegroundWindow lets the system undo the
# activation, and injected keystrokes then never reach the window.
my_tid = kernel32.GetCurrentThreadId()
fgwnd0 = user32.GetForegroundWindow()
fg_pid = c_ulong(0)
fg_tid = user32.GetWindowThreadProcessId(fgwnd0, byref(fg_pid)) if fgwnd0 else 0
if fg_tid and fg_tid != my_tid:
    user32.AttachThreadInput(my_tid, fg_tid, 1)
    fg = user32.SetForegroundWindow(hwnd)
    print("AttachThreadInput(kept) + SetForegroundWindow -> %s" % fg)
pump(1.0)
print("foreground? %s  active? %s  (hwnd=%s)" % (
    "YES" if user32.GetForegroundWindow() == hwnd else "NO",
    "YES" if user32.GetActiveWindow() == hwnd else "NO", hex(hwnd)))

# ------------------------------------------------------- switch the IME first
profiles = c_void_p()
hrc = ole32.CoCreateInstance(byref(parse_guid(CLSID_TF_INPUT_PROCESSOR_PROFILES)), None, 1,
                             byref(parse_guid(IID_ITF_INPUT_PROCESSOR_PROFILES)), byref(profiles))
print("CoCreateInstance(TF_InputProcessorProfiles) -> %s" % hr(hrc))
if TIP != "plain":
    hrc = slot(profiles, 10, WINFUNCTYPE(c_long, c_void_p, POINTER(GUID), c_ushort, POINTER(GUID)))(
        profiles.value, byref(parse_guid(ACT_CLSID)), ZH_LANGID, byref(parse_guid(ACT_PROFILE)))
    print("ActivateLanguageProfile(%s) -> %s" % (TIP_LABEL, hr(hrc)))
pump(0.5)

# ------------------------------------- focus the RichEdit (creates its TSF ctx)
user32.SetFocus(re_hwnd)
print("SetFocus(RichEdit) -> focus=%s" % hex(user32.GetFocus() or 0))
pump(1.5)

# ---- diagnostics: is TSF actually alive on this thread, and what does msctf
# think is the foreground TIP? (ITfThreadMgr is a per-thread singleton, so the
# one we create here IS the one RichEdit is using.)
CLSID_TF_THREAD_MGR = "{529A9E6B-6587-4F23-AB9E-9C7D683E3C50}"
IID_ITF_THREAD_MGR = "{AA80E801-2021-11D2-93E0-0060B067B86E}"
IID_ITF_KEYSTROKE_MGR = "{AA80E7F0-2021-11D2-93E0-0060B067B86E}"
tim = c_void_p()
hrc = ole32.CoCreateInstance(byref(parse_guid(CLSID_TF_THREAD_MGR)), None, 1,
                             byref(parse_guid(IID_ITF_THREAD_MGR)), byref(tim))
print("CoCreateInstance(TF_ThreadMgr) -> %s (same per-thread object as RichEdit's)" % hr(hrc))
if tim.value:
    focus_dm = c_void_p()
    hrc = slot(tim, 7, WINFUNCTYPE(c_long, c_void_p, POINTER(c_void_p)))(tim.value, byref(focus_dm))
    print("ITfThreadMgr::GetFocus -> %s dim=%s (non-NULL = RichEdit has a focused doc mgr)"
          % (hr(hrc), hex(focus_dm.value or 0)))
    km = c_void_p()
    hrc = slot(tim, 0, WINFUNCTYPE(c_long, c_void_p, POINTER(GUID), POINTER(c_void_p)))(
        tim.value, byref(parse_guid(IID_ITF_KEYSTROKE_MGR)), byref(km))
    print("QueryInterface(ITfKeystrokeMgr) -> %s" % hr(hrc))
    if km.value:
        fgclsid = GUID()
        hrc = slot(km, 5, WINFUNCTYPE(c_long, c_void_p, POINTER(GUID)))(km.value, byref(fgclsid))
        print("ITfKeystrokeMgr::GetForeground -> %s clsid.Data1=%d" % (hr(hrc), fgclsid.Data1))
if TIP != "plain":
    lang = c_ushort(0)
    apr = GUID()
    hrc = slot(profiles, 11, WINFUNCTYPE(c_long, c_void_p, POINTER(GUID), POINTER(c_ushort),
                                         POINTER(GUID)))(
        profiles.value, byref(parse_guid(ACT_CLSID)), byref(lang), byref(apr))
    print("GetActiveLanguageProfile -> %s langid=0x%04X profile.Data1=%d (target %s)"
          % (hr(hrc), lang.value, apr.Data1, TIP_LABEL))


def read_text():
    n = user32.SendMessageW(re_hwnd, WM_GETTEXTLENGTH, 0, 0)
    if not n:
        return ""
    buf = ctypes.create_unicode_buffer(n + 1)
    user32.SendMessageW(re_hwnd, WM_GETTEXT, n + 1, buf)
    return buf.value


def type_keys(text):
    # Real injected keystrokes (SendInput) - the only path that exercises the
    # system's actual key routing. Falls back to PostMessage if nothing lands.
    for ch in text:
        vk = ord(ch.upper())
        down = INPUT(INPUT_KEYBOARD, KEYBDINPUT(vk, 0, 0, 0, None))
        up = INPUT(INPUT_KEYBOARD, KEYBDINPUT(vk, 0, KEYEVENTF_KEYUP, 0, None))
        user32.SendInput(1, byref(down), ctypes.sizeof(INPUT))
        pump(0.12)
        user32.SendInput(1, byref(up), ctypes.sizeof(INPUT))
        pump(0.12)


def report(phase):
    print("")
    print("=== %s ===" % phase)
    print("  RichEdit text: %r" % read_text())
    print("  %s loaded in this process: %s" % (
        EXPECT_DLL, "YES" if kernel32.GetModuleHandleW(EXPECT_DLL) else "NO"))
    new = log_lines()[before:]
    print("  %d new log line(s):" % len(new))
    for line in new:
        print("    " + line)
    return new


def dump_modules(tag):
    """Which known text-service DLLs are loaded in this process?"""
    k32 = ctypes.windll.kernel32
    k32.GetModuleHandleW.restype = c_void_p
    k32.GetModuleHandleW.argtypes = [ctypes.c_wchar_p]
    print("  [%s] TIP DLLs loaded in this process:" % tag)
    for dll in ("msctf.dll", "tiptsf.dll", "msctfui.dll", "TableTextService.dll",
                "imkrtip.dll", "InputService.dll", "msutb.dll", "marin_tsf.dll",
                "marin_tsf_x86.dll", EXPECT_DLL):
        h = k32.GetModuleHandleW(dll)
        if h:
            print("      %-22s YES" % dll)
    print("      (any DLL not listed above = not loaded)")


# ---- THE experiment: ConHost's "force re-activate" pattern. Research says
# ITfThreadMgr::Activate is what loads TIPs, and hosts re-activate when the
# language profile changes. Our profile is active NOW, so re-activate and see.
tid2 = c_ulong(0)
hrc = slot(tim, 3, WINFUNCTYPE(c_long, c_void_p, POINTER(c_ulong)))(tim.value, byref(tid2))
print("ITfThreadMgr::Activate (re-activate with %s active) -> %s tid=%d" % (TIP_LABEL, hr(hrc), tid2.value))
pump(2.5)
h = kernel32.GetModuleHandleW("marin_tsf.dll") or kernel32.GetModuleHandleW("marin_tsf_x86.dll")
print(">>> marin_tsf*.dll loaded after re-Activate: %s" % ("YES" if h else "NO"))
newlines = log_lines()[before:]
print(">>> %d new log line(s):" % len(newlines))
for line in newlines:
    print("    " + line)
dump_modules("after re-Activate")

# ---- Hypothesis: msctf decides which TIPs to instantiate from the THREAD's
# current LANGUAGE, not from the active profile. A console/python thread starts
# with an English (0x0409) language, so a Chinese-only TIP is never a candidate.
cur = c_ushort(0)
hrc = slot(profiles, 13, WINFUNCTYPE(c_long, c_void_p, POINTER(c_ushort)))(profiles.value, byref(cur))
print("GetCurrentLanguage -> %s langid=0x%04X" % (hr(hrc), cur.value))
if TIP != "plain" and cur.value != ZH_LANGID:
    hrc = slot(profiles, 14, WINFUNCTYPE(c_long, c_void_p, c_ushort))(profiles.value, ZH_LANGID)
    print("ChangeCurrentLanguage(0x0804) -> %s" % hr(hrc))
    pump(0.5)
    hrc = slot(profiles, 13, WINFUNCTYPE(c_long, c_void_p, POINTER(c_ushort)))(profiles.value, byref(cur))
    print("GetCurrentLanguage now -> %s langid=0x%04X" % (hr(hrc), cur.value))
    # and re-activate the thread manager with the language + profile both zh-CN
    hrc = slot(tim, 3, WINFUNCTYPE(c_long, c_void_p, POINTER(c_ulong)))(tim.value, byref(tid2))
    print("ITfThreadMgr::Activate (after ChangeCurrentLanguage) -> %s" % hr(hrc))
    pump(2.5)
    h = kernel32.GetModuleHandleW("marin_tsf.dll") or kernel32.GetModuleHandleW("marin_tsf_x86.dll")
    print(">>> marin_tsf*.dll loaded after language switch + re-Activate: %s" % ("YES" if h else "NO"))
    newlines = log_lines()[before:]
    print(">>> %d new log line(s):" % len(newlines))
    for line in newlines:
        print("    " + line)
    dump_modules("after language switch")


# Input-path isolation: does the control accept a directly posted WM_CHAR?
user32.SendMessageW(re_hwnd, 0x0102, ord("X"), 1)     # WM_CHAR 'X'
pump(0.3)
print("after SendMessageW(WM_CHAR 'X'): text=%r" % read_text())
# And a directly posted WM_KEYDOWN (RichEdit will translate it itself)
user32.SendMessageW(re_hwnd, WM_KEYDOWN, ord("Y"), 0x00150001)
pump(0.3)
print("after SendMessageW(WM_KEYDOWN 'Y'): text=%r" % read_text())


# Phase 1: IME already switched, focus enters the edit control, type.
print("=== typing 'nihao' into the RichEdit ===")
type_keys("nihao")
pump(2.0)
new = report("phase 1: profile active -> focus RichEdit -> type")
dump_modules("phase 1")

# Phase 2: realistic IME switch WHILE focused (hosts re-activate TSF on focus
# changes) - move focus away and back, then type again.
user32.SetFocus(hwnd)
pump(0.5)
if TIP != "plain":
    hrc = slot(profiles, 10, WINFUNCTYPE(c_long, c_void_p, POINTER(GUID), c_ushort, POINTER(GUID)))(
        profiles.value, byref(parse_guid(ACT_CLSID)), ZH_LANGID, byref(parse_guid(ACT_PROFILE)))
    print("")
    print("re-ActivateLanguageProfile(%s) -> %s ; SetFocus back to RichEdit" % (TIP_LABEL, hr(hrc)))
user32.SetFocus(re_hwnd)
pump(1.5)
print("=== typing 'nihao' again ===")
type_keys("nihao")
pump(2.0)
new2 = report("phase 2: switch IME while focused, type again")

# Phase 3: re-create the control entirely (fresh host, fresh thread manager).
user32.SetFocus(None)
re2 = user32.CreateWindowExW(0x200, "RICHEDIT50W", "", RE_STYLE,
                             0, 0, 480, 320, hwnd, None, wc.hInstance, None)
print("")
print("=== phase 3: brand-new RichEdit control -> %s ===" % hex(re2 or 0))
if re2:
    user32.SetFocus(re2)
    pump(1.5)
    print("=== typing 'nihao' into the new control ===")
    type_keys("nihao")
    pump(2.0)
    n = user32.SendMessageW(re2, WM_GETTEXTLENGTH, 0, 0)
    buf = ctypes.create_unicode_buffer(n + 1) if n else None
    if buf:
        user32.SendMessageW(re2, WM_GETTEXT, n + 1, buf)
    print("  new control text: %r" % (buf.value if buf else ""))
    print("  %s loaded in this process: %s" % (
        EXPECT_DLL, "YES" if kernel32.GetModuleHandleW(EXPECT_DLL) else "NO"))
    allnew = log_lines()[before:]
    print("  %d new log line(s) total:" % len(allnew))
    for line in allnew:
        print("    " + line)
