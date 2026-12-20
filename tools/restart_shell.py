"""Restart the shell processes that bind to ctfmon at startup.

TextInputHost.exe (Win+Space flyout) and explorer.exe (taskbar indicator +
InputSwitch) both hold a ctfmon connection made when they started. After a
register/reload cycle ctfmon is fresh, but these two still talk to the dead
one - which is what "switching sometimes works, sometimes doesn't" is.

Order: TextInputHost first, then explorer (explorer auto-restarts).

    python tools/restart_shell.py
"""

import ctypes
import subprocess
import sys

k32 = ctypes.WinDLL("kernel32")
PROCESS_TERMINATE = 0x0001


def pids(name):
    out = subprocess.run(
        ["tasklist", "/fi", "imagename eq " + name, "/fo", "csv", "/nh"],
        capture_output=True,
        encoding="gbk",
    ).stdout
    res = []
    for line in out.splitlines():
        parts = line.strip().split('","')
        if len(parts) > 1 and parts[1].strip('"').isdigit():
            res.append(int(parts[1].strip('"')))
    return res


def main():
    status = 0
    for name in ("TextInputHost.exe", "explorer.exe"):
        for pid in pids(name):
            h = k32.OpenProcess(PROCESS_TERMINATE, False, pid)
            if not h:
                print(f"OpenProcess({name}, {pid}) failed err={ctypes.get_last_error()}")
                status = 1
                continue
            ok = k32.TerminateProcess(h, 0)
            k32.CloseHandle(h)
            print(f"terminate {name} pid={pid} -> {ok}")
    return status


if __name__ == "__main__":
    sys.exit(main())
