"""Undecorate the stdcall export names of the x86 adapter's PE export table.

Zig emits stdcall exports on x86 with their stack-size decoration:

    DllGetClassObject@12   DllRegisterServer@0   DllCanUnloadNow@0

COM asks for the undecorated name (msctf calls GetProcAddress(h,
"DllGetClassObject")), and this Windows build's loader does NOT do the
tolerant "@n" match: measured, GetProcAddress("DllGetClassObject") on the
decorated DLL returns NULL / ERROR_PROC_NOT_FOUND (127). The consequence is
total: no DllGetClassObject means no class object, no TIP instance, no
composition, no candidates - "listed but unusable" in every 32-bit host.

Changing the exported functions to cdel removes the decoration but breaks
the ABI: COM calls these stdcall (callee pops the stack), a cdecl body
returns without popping and corrupts the caller's stack. So the convention
stays stdcall and the NAME is fixed after linking, exactly what an MSVC
.def file does at link time:

    DllGetClassObject@12  ->  DllGetClassObject\\0   (NUL written over the '@')

The export table's name strings are plain NUL-terminated bytes referenced by
the AddressOfNames array; truncating in place keeps every RVA valid. Only the
four COM entry points are touched; other decorated symbols (Zig runtime
exports like DllMainCRTStartup) are left alone. A 64-bit build exports
undecorated names already and is a no-op here.

Usage:  python tools/undecorate_exports.py <dll> [<dll> ...]
"""

import struct
import sys

COM_EXPORTS = frozenset({
    "DllGetClassObject",
    "DllCanUnloadNow",
    "DllRegisterServer",
    "DllUnregisterServer",
})

PE32_MAGIC = 0x10B
PE32PLUS_MAGIC = 0x20B


def sections(d):
    """[(virtual_address, virtual_size, raw_pointer)] for every section."""
    pe = struct.unpack_from("<I", d, 0x3C)[0]
    if d[pe:pe + 4] != b"PE\x00\x00":
        raise ValueError("not a PE file")
    coff = pe + 4
    nsec = struct.unpack_from("<H", d, coff + 2)[0]
    opt = coff + 20
    magic = struct.unpack_from("<H", d, opt)[0]
    if magic == PE32_MAGIC:
        dirs = opt + 96
    elif magic == PE32PLUS_MAGIC:
        dirs = opt + 112
    else:
        raise ValueError("bad optional header magic 0x%x" % magic)
    exp_rva = struct.unpack_from("<I", d, dirs)[0]
    table_off = opt + struct.unpack_from("<H", d, coff + 16)[0]
    secs = []
    for i in range(nsec):
        s = table_off + 40 * i
        vs, va, srd, prd = struct.unpack_from("<IIII", d, s + 8)
        secs.append((va, vs, prd))
    return exp_rva, secs


def rva_to_offset(secs, rva):
    for va, vs, pr in secs:
        if va <= rva < va + vs:
            return pr + (rva - va)
    return None


def patch(path):
    with open(path, "rb") as f:
        d = bytearray(f.read())

    exp_rva, secs = sections(d)
    if not exp_rva:
        return []  # no export table (static lib / exe) - nothing to do
    o = rva_to_offset(secs, exp_rva)
    if o is None:
        raise ValueError("export directory unmapped")
    n_names = struct.unpack_from("<I", d, o + 24)[0]
    rva_names = struct.unpack_from("<I", d, o + 32)[0]
    names_off = rva_to_offset(secs, rva_names)

    patched = []
    for i in range(n_names):
        name_rva = struct.unpack_from("<I", d, names_off + 4 * i)[0]
        no = rva_to_offset(secs, name_rva)
        if no is None:
            continue
        end = d.index(0, no)
        name = d[no:end].decode("ascii", "replace")
        head, sep, _ = name.partition("@")
        if sep and head in COM_EXPORTS:
            d[no + len(head)] = 0  # NUL over the '@' - keeps the RVA, drops "@n"
            patched.append((name, head))

    if patched:
        with open(path, "wb") as f:
            f.write(bytes(d))
    return patched


def main(argv):
    status = 0
    for path in argv[1:]:
        try:
            patched = patch(path)
        except Exception as exc:  # noqa: BLE001 - report and keep going
            print("FAIL  %s: %s" % (path, exc))
            status = 1
            continue
        if patched:
            for old, new in patched:
                print("patched %s: %s -> %s" % (path, old, new))
        else:
            print("ok     %s: every COM export already undecorated" % path)
    return status


if __name__ == "__main__":
    sys.exit(main(sys.argv))
