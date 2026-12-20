import ctypes
import ctypes.wintypes as wt

psapi = ctypes.WinDLL("psapi")
k32 = ctypes.windll.kernel32
k32.GetCurrentProcess.restype = ctypes.c_void_p
psapi.EnumProcessModules.argtypes = [
    ctypes.c_void_p, ctypes.POINTER(ctypes.c_void_p),
    wt.DWORD, ctypes.POINTER(wt.DWORD)]
psapi.EnumProcessModules.restype = wt.BOOL
psapi.GetModuleFileNameExW.argtypes = [
    ctypes.c_void_p, ctypes.c_void_p, wt.LPWSTR, wt.DWORD]
psapi.GetModuleFileNameExW.restype = wt.DWORD

TARGETS = ("marin_tsf", "qingjian")

# snapshot of live pids
import subprocess
pids = set()
out = subprocess.check_output(["tasklist", "/FO", "CSV", "/NH"], text=True)
for line in out.splitlines():
    parts = [p.strip('"') for p in line.split('","')]
    if len(parts) >= 2:
        try:
            pids.add(int(parts[1]))
        except ValueError:
            pass

PROCESS_QUERY = 0x0400
PROCESS_VM_READ = 0x0010

print(f"{'PID':>7} {'process':<18} module")
for pid in sorted(pids):
    h = k32.OpenProcess(PROCESS_QUERY | PROCESS_VM_READ, False, pid)
    if not h:
        continue
    try:
        arr = (ctypes.c_void_p * 1024)()
        need = wt.DWORD()
        if not psapi.EnumProcessModules(h, arr, ctypes.sizeof(arr),
                                        ctypes.byref(need)):
            continue
        hits = []
        for i in range(need.value // ctypes.sizeof(ctypes.c_void_p)):
            buf = ctypes.create_unicode_buffer(512)
            psapi.GetModuleFileNameExW(h, arr[i], buf, 512)
            low = buf.value.lower()
            if any(t in low for t in TARGETS):
                hits.append(buf.value)
        if hits:
            name = ""
            for line in subprocess.check_output(
                    ["tasklist", "/FI", f"PID eq {pid}", "/FO", "CSV", "/NH"],
                    text=True).splitlines():
                parts = [p.strip('"') for p in line.split('","')]
                if len(parts) >= 1:
                    name = parts[0]
            for m in hits:
                print(f"{pid:>7} {name:<18} {m}")
    finally:
        k32.CloseHandle(h)
