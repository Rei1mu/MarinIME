"""Delete one file with elevation, reusing the ShellExecuteW("runas") route.

Same rationale as tools/elevate_register.py: the account is filtered to Medium
integrity, so a file written by an earlier *elevated* process (the stale
marin_debug.log an old build left in %ProgramFiles%\\MarinIME) cannot be
removed from a plain shell. The UAC prompt still has to be approved.

    python tools/elevate_delete.py "<absolute path>"
"""

import ctypes
import ctypes.wintypes as wt
import os
import sys
import time

SEE_MASK_NOCLOSEPROCESS = 0x00000040
SW_SHOWNORMAL = 1


def main():
    if len(sys.argv) != 2:
        print("usage: elevate_delete.py <absolute path>")
        return 2
    target = sys.argv[1]
    if not os.path.isabs(target):
        print("refusing: not an absolute path")
        return 2

    shell32 = ctypes.WinDLL("shell32", use_last_error=True)
    shell32.ShellExecuteW.restype = ctypes.c_void_p
    shell32.ShellExecuteW.argtypes = [
        wt.HWND, wt.LPCWSTR, wt.LPCWSTR, wt.LPCWSTR, wt.LPCWSTR, ctypes.c_int,
    ]
    # cmd /c del refuses nothing here; the point is only to run elevated.
    args = '/c del "{}"'.format(target)
    rc = shell32.ShellExecuteW(None, "runas", "cmd.exe", args, None, SW_SHOWNORMAL)
    value = int(rc or 0)
    if value <= 32:
        print(f"ShellExecuteW returned {value} (UAC declined or blocked)")
        return 1

    print("elevated delete launched; waiting...")
    for _ in range(40):
        if not os.path.exists(target):
            print(f"removed {target}")
            return 0
        time.sleep(0.5)
    print(f"still present after waiting: {target}")
    return 1


if __name__ == "__main__":
    sys.exit(main())
