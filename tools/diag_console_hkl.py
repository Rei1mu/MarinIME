import ctypes
from ctypes import wintypes

u32 = ctypes.windll.user32
k32 = ctypes.windll.kernel32

EnumWindowsProc = ctypes.WINFUNCTYPE(wintypes.BOOL, wintypes.HWND, wintypes.LPARAM)
cons = []

def cb(h, l):
    cls = ctypes.create_unicode_buffer(256)
    u32.GetClassNameW(h, cls, 256)
    if cls.value == "ConsoleWindowClass":
        pid = wintypes.DWORD()
        tid = u32.GetWindowThreadProcessId(h, ctypes.byref(pid))
        kl = u32.GetKeyboardLayout(tid)
        title = ctypes.create_unicode_buffer(256)
        u32.GetWindowTextW(h, title, 256)
        cons.append((h, pid.value, tid, kl & 0xFFFFFFFF, title.value))
    return True

u32.EnumWindows(EnumWindowsProc(cb), 0)
print("=== Console windows ===")
for h, pid, tid, kl, title in cons:
    print(f"hwnd={h:#x} pid={pid} tid={tid} hkl={kl:#010x} title={title!r}")

fg = u32.GetForegroundWindow()
cls = ctypes.create_unicode_buffer(256)
u32.GetClassNameW(fg, cls, 256)
pid = wintypes.DWORD()
tid = u32.GetWindowThreadProcessId(fg, ctypes.byref(pid))
kl = u32.GetKeyboardLayout(tid) & 0xFFFFFFFF
title = ctypes.create_unicode_buffer(256)
u32.GetWindowTextW(fg, title, 256)
print(f"Foreground: pid={pid.value} tid={tid} hkl={kl:#010x} class={cls.value!r} title={title.value!r}")

# all HKLs on system
n = u32.GetKeyboardLayoutList(0, None)
buf = (wintypes.HKL * n)()
u32.GetKeyboardLayoutList(n, buf)
print("=== System HKL list ===")
for h in buf:
    print(f"  {h & 0xFFFFFFFF:#010x}")
