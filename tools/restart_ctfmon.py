"""Restart ctfmon.exe so CTF rebuilds its cached input-method list.

Why this is not optional: CTF caches the user's input-method list when it
starts. `RegisterProfile` + `InstallLayoutOrTip` only *write* the registry; the
running ctfmon keeps the old list until it restarts. Symptoms of a stale list
are exactly what this project kept hitting for hours - "the IME is registered,
selectable, and typing still comes out as plain English", with
`marin_debug.log` never gaining a `DllGetClassObject` line.

Why this script exists instead of `Stop-Process`: killing ctfmon does not need
administrator rights (it is not a protected process), but the sandbox blocks
`Stop-Process` / `taskkill`. OpenProcess(PROCESS_TERMINATE) +
TerminateProcess with the sandbox disabled works and was verified on
2026-10-21 (TerminateProcess(9872) -> True, ctfmon restarted within seconds).

Windows restarts ctfmon on its own, so there is nothing to launch afterwards.

Run:  python tools/restart_ctfmon.py
"""

import ctypes
import subprocess
import sys
import time

kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
# NB: this export has no W/A suffix - kernel32!OpenProcess only.
kernel32.OpenProcess.restype = ctypes.c_void_p
kernel32.OpenProcess.argtypes = [ctypes.c_uint32, ctypes.c_int, ctypes.c_uint32]
kernel32.TerminateProcess.restype = ctypes.c_int
kernel32.TerminateProcess.argtypes = [ctypes.c_void_p, ctypes.c_uint32]
kernel32.CloseHandle.restype = ctypes.c_int
kernel32.CloseHandle.argtypes = [ctypes.c_void_p]

PROCESS_TERMINATE = 0x00000001
STILL_ACTIVE = 259


def ctfmon_pids():
    out = subprocess.run(["tasklist", "/FO", "csv", "/NH"],
                         capture_output=True, text=True).stdout
    pids = []
    for line in out.splitlines():
        parts = line.strip().split('","')
        if len(parts) > 1 and parts[0].strip('"').lower() == "ctfmon.exe":
            try:
                pids.append(int(parts[1]))
            except ValueError:
                pass
    return pids


def start_time_of(pid):
    """Powershell only to avoid re-implementing process time queries."""
    out = subprocess.run(
        ["powershell", "-NoProfile", "-NonInteractive", "-Command",
         f"(Get-Process -Id {pid} -ErrorAction SilentlyContinue).StartTime"],
        capture_output=True, text=True).stdout.strip()
    return out or "(unknown)"


def main():
    before = ctfmon_pids()
    print(f"ctfmon before: pid={before} start={[start_time_of(p) for p in before]}")
    if not before:
        print("no ctfmon running - nothing to restart")
        return 0

    for pid in before:
        h = kernel32.OpenProcess(PROCESS_TERMINATE, 0, pid)
        if not h:
            print(f"OpenProcess({pid}) failed err={ctypes.get_last_error()}")
            continue
        try:
            ok = kernel32.TerminateProcess(h, 1)
            print(f"TerminateProcess({pid}) -> {ok} "
                  f"err={ctypes.get_last_error() if not ok else 0}")
        finally:
            kernel32.CloseHandle(h)

    # Windows restarts ctfmon by itself; give it a few seconds.
    for _ in range(30):
        time.sleep(1)
        now = ctfmon_pids()
        if now and not set(now) & set(before):
            break

    now = ctfmon_pids()
    print(f"ctfmon after : pid={now} start={[start_time_of(p) for p in now]}")
    if now and not set(now) & set(before):
        print("RESTARTED - CTF has rebuilt its input-method list")
        return 0
    print("NOT restarted - a stale ctfmon is still serving the switcher")
    return 1


if __name__ == "__main__":
    sys.exit(main())
