"""Print the PE machine type of one or more files.

    python tools/pe_machine.py <file> ...
0x014c = i386 (32-bit), 0x8664 = x64 (64-bit).
"""

import struct
import sys

KIND = {0x014C: "x86 (32-bit)", 0x8664: "x64 (64-bit)", 0xAA64: "arm64"}


def machine(path):
    with open(path, "rb") as f:
        d = f.read()
    if d[:2] != b"MZ":
        return "not a PE"
    pe = struct.unpack_from("<I", d, 0x3C)[0]
    if d[pe:pe + 4] != b"PE\x00\x00":
        return "not a PE"
    m = struct.unpack_from("<H", d, pe + 4)[0]
    return f"machine=0x{m:04X}  {KIND.get(m, '?')}"


def main():
    status = 0
    for p in sys.argv[1:]:
        try:
            print(f"{p}: {machine(p)}")
        except OSError as exc:
            print(f"{p}: {exc}")
            status = 1
    return status


if __name__ == "__main__":
    sys.exit(main())
