"""Run an arbitrary PowerShell script elevated, from a plain process.

    python tools\elevate.py <script.ps1> [args...]

Same door as tools/elevate_register.py: shell32!ShellExecuteW through ctypes
hands the request to the shell, which raises the standard UAC prompt. Nothing is
bypassed - the user still has to click Yes. Output goes to
zig-out\\bin\\elevated.log next to this repo, and is printed when the run ends.

Why a separate generic runner: several diagnostics need HKLM write access
(deleting CTF category keys, flipping profile flags) and none of them deserves
its own copy of the ShellExecuteW dance.
"""

import ctypes
import ctypes.wintypes as wt
import os
import sys
import time

ROOT = r"D:\dev\MarinIME"
LOG = os.path.join(ROOT, "zig-out", "bin", "elevated.log")

SEE_MASK_NOCLOSEPROCESS = 0x00000040
SW_SHOWNORMAL = 1


def main():
    if len(sys.argv) < 2:
        print(__doc__)
        return 1
    script = sys.argv[1]
    if not os.path.isabs(script):
        script = os.path.join(ROOT, script)
    if not os.path.exists(script):
        print("no such script: %s" % script)
        return 1
    extra = " ".join("'%s'" % a for a in sys.argv[2:])

    if os.path.exists(LOG):
        os.remove(LOG)

    args = (
        "-NoProfile -ExecutionPolicy Bypass -Command "
        "\"& '%s' %s *> '%s'\"" % (script, extra, LOG)
    )
    print("launching elevated: powershell.exe %s" % args)

    shell32 = ctypes.WinDLL("shell32", use_last_error=True)
    shell32.ShellExecuteW.restype = ctypes.c_void_p
    shell32.ShellExecuteW.argtypes = [
        wt.HWND, wt.LPCWSTR, wt.LPCWSTR, wt.LPCWSTR, wt.LPCWSTR, ctypes.c_int,
    ]
    rc = shell32.ShellExecuteW(None, "runas", "powershell.exe", args, None, SW_SHOWNORMAL)
    value = int(rc or 0)
    if value <= 32:
        print("ShellExecuteW returned %d (access denied, or UAC declined)" % value)
        return 1
    print("shell accepted the request (HINSTANCE=%#x); waiting..." % value)

    deadline = time.time() + 120
    while time.time() < deadline:
        if os.path.exists(LOG):
            size = os.path.getsize(LOG)
            if size > 0:
                time.sleep(1.5)
                if os.path.getsize(LOG) == size:
                    break
        time.sleep(0.5)

    if not os.path.exists(LOG):
        print("no elevated.log appeared - the elevated run never started")
        return 2

    print("--- %s ---" % LOG)
    raw = open(LOG, "rb").read()
    if raw[:2] in (b"\xff\xfe", b"\xfe\xff"):
        text = raw.decode("utf-16", errors="replace")
    else:
        text = raw.decode("utf-8", errors="replace")
    print(text.replace("\r\n", "\n"))
    return 0


if __name__ == "__main__":
    sys.exit(main())
