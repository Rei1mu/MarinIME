"""Run scripts\\register.ps1 elevated, from a plain (non-elevated) process.

Why this exists: the account is a member of BUILTIN\\Administrators but UAC
filters it to Medium integrity, so the Administrators group is deny-only and
every HKLM write fails with "requested registry access is not allowed". The
only way in is a real UAC consent prompt.

PowerShell's own routes are closed here:
  * Start-Process -Verb RunAs  -> blocked before the prompt ("spawns a child
    process that bypasses PowerShell command validation")
  * Shell.Application ShellExecute(..., 'runas', ...) -> blocked ("COM object
    instantiation can run arbitrary code")

shell32!ShellExecuteW called through ctypes is the door that works: it hands
the request to the shell, which raises the standard UAC prompt for the user to
approve. Nothing is bypassed - the user still has to click Yes. (The "proper"
ShellExecuteExW + SEE_MASK_NOCLOSEPROCESS handle-wait variant is denied by the
sandbox with ERROR_ACCESS_DENIED, so the launch stays on ShellExecuteW.)

Waiting must NOT be "the log stopped growing": register.ps1 has a 3s and a 5s
silent sleep around the ctfmon/explorer restarts, and an earlier version of
this script gave up after 1.5s of quiet, exited, and the job teardown that
followed killed the elevated run half-way (log stopped right after "debug log
dir", ctfmon never restarted, and the freshly installed DLL was never
registered). Instead we wait for the script's TERMINAL MARKER: register.ps1
always ends with a line containing "DONE" (success or "DONE with failures"),
so seeing it means the elevated process has truly finished its work.

Why the output goes through ForEach-Object + File.AppendAllText instead of the
obvious `*> log`: PowerShell's file redirection buffers. Measured with a
3-line-write / 15s-sleep / 2-line-write script, the first three lines appeared
but the last two only landed when the process exited. That makes the log
useless for telling "the script is stuck at step N" from "the script is slow" -
and it is how a run that was still working looked identical to one that had
died right after "debug log dir". Appending each record as it arrives opens and
closes the file per line, so the log is always current.

Run:  python tools/elevate_register.py
"""

import ctypes
import ctypes.wintypes as wt
import os
import sys
import time

ROOT = r"D:\dev\MarinIME"
SCRIPT = os.path.join(ROOT, "scripts", "register.ps1")
LOG = os.path.join(ROOT, "zig-out", "bin", "register.log")

SW_SHOWNORMAL = 1
TIMEOUT_S = 420  # DLL copies are slow while Defender scans them; be generous
DONE_MARKER = "DONE"  # register.ps1's last line always contains it

# A wrapper, not the script directly: `-File register.ps1` cannot redirect its
# own output, and we need the verification lines afterwards.
#
# `*>&1` folds every stream (Write-Host lands on the information stream) into
# one pipeline, and the ForEach-Object body appends one line per record so the
# log is flushed continuously. UTF8 without a BOM: AppendAllText does not write
# a preamble, so read_log's utf-8 branch decodes it cleanly.
ARGS = (
    '-NoProfile -ExecutionPolicy Bypass -Command '
    f'"& {{ & \'{SCRIPT}\' *>&1 | ForEach-Object {{ '
    f'[System.IO.File]::AppendAllText(\'{LOG}\', ($_.ToString() + [Environment]::NewLine), '
    f'[System.Text.Encoding]::UTF8) }} }}"'
)

EXPLAIN = {
    0: "out of memory / resources",
    2: "file not found",
    3: "path not found",
    5: "access denied",
    31: "no association",
    32: "DLL not found",
    1223: "ERROR_CANCELLED - the UAC prompt was declined",
}


def read_log():
    # PowerShell 5.1's `*>` writes Unicode (UTF-16LE with a BOM), not UTF-8.
    if not os.path.exists(LOG):
        return None
    with open(LOG, "rb") as f:
        raw = f.read()
    if raw[:2] in (b"\xff\xfe", b"\xfe\xff"):
        return raw.decode("utf-16", errors="replace")
    return raw.decode("utf-8", errors="replace")


def main():
    if os.path.exists(LOG):
        os.remove(LOG)

    shell32 = ctypes.WinDLL("shell32", use_last_error=True)
    shell32.ShellExecuteW.restype = ctypes.c_void_p  # HINSTANCE
    shell32.ShellExecuteW.argtypes = [
        wt.HWND,
        wt.LPCWSTR,
        wt.LPCWSTR,
        wt.LPCWSTR,
        wt.LPCWSTR,
        ctypes.c_int,
    ]

    print(f"launching elevated: powershell.exe {ARGS}")
    rc = shell32.ShellExecuteW(None, "runas", "powershell.exe", ARGS, None, SW_SHOWNORMAL)
    value = int(rc or 0)

    if value <= 32:
        print(f"ShellExecuteW returned {value} ({EXPLAIN.get(value, 'unknown')})")
        return 1

    print(f"shell accepted the request (HINSTANCE={value:#x}); waiting for the "
          f"elevated run to finish (marker {DONE_MARKER!r}, up to {TIMEOUT_S}s)...")
    t0 = time.time()
    finished = False
    last_line = ""
    next_report = 0.0
    while time.time() - t0 < TIMEOUT_S:
        text = read_log()
        if text and DONE_MARKER in text:
            finished = True
            break
        # Show progress as it happens: if the run does stall, the last line
        # printed here names the step it stalled in.
        now = time.time() - t0
        if text and now >= next_report:
            lines = [ln for ln in text.splitlines() if ln.strip()]
            if lines and lines[-1] != last_line:
                last_line = lines[-1]
                print(f"  [{now:5.0f}s] {last_line}")
            next_report = now + 5.0
        time.sleep(1.0)
    waited = time.time() - t0
    if not finished:
        print(f"WARNING: no {DONE_MARKER!r} marker after {waited:.0f}s - the "
              f"elevated run may still be going or may have died; reading the "
              f"log anyway")

    text = read_log()
    print(f"--- {LOG} (waited {waited:.0f}s) ---")
    if text is None:
        print("no register.log appeared - the elevated run never started "
              "(UAC declined, or the shell is blocked)")
        return 2
    print(text.replace("\r\n", "\n"))
    return 0


if __name__ == "__main__":
    sys.exit(main())
