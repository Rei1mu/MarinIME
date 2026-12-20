"""Check that marin_engine.exe really carries a *usable* application manifest.

    python tools/verify_manifest.py zig-out/bin/marin_engine.exe

Why this exists: embedding a manifest is not the same as having Windows read
it. `zig rc` (resinator) has no winuser.h builtins, so writing

    1 RT_MANIFEST "engine.manifest"

produces a resource whose type is the *string* "RT_MANIFEST" instead of the
number 24. The bytes are there — `grep requireAdministrator` on the binary even
matches — but the loader only looks for numeric type 24 / id 1, so the engine
still started unelevated and the whole feature silently did nothing.

This parses the PE resource directory the way the loader does: type 24 ->
id 1 -> first language -> data entry, then prints what the manifest says.
Exit code 0 means the manifest is where Windows expects it.
"""

import struct
import sys


def main(path):
    with open(path, "rb") as f:
        data = f.read()

    pe = struct.unpack_from("<I", data, 0x3C)[0]
    if data[pe:pe + 4] != b"PE\0\0":
        print("not a PE")
        return 1
    coff = pe + 4
    nsections = struct.unpack_from("<H", data, coff + 2)[0]
    opt_size = struct.unpack_from("<H", data, coff + 16)[0]
    opt = coff + 20
    magic = struct.unpack_from("<H", data, opt)[0]
    is_pe32_plus = magic == 0x20B
    # data directories start at offset 112 (PE32+) / 96 (PE32) into the
    # optional header; the resource directory is index 2.
    dd = opt + (112 if is_pe32_plus else 96)
    rsrc_rva, rsrc_size = struct.unpack_from("<II", data, dd + 2 * 8)
    print("resource dir rva=0x%x size=%d" % (rsrc_rva, rsrc_size))
    if rsrc_rva == 0:
        print("NO RESOURCE DIRECTORY")
        return 1

    sections = []
    sec = opt + opt_size
    for i in range(nsections):
        off = sec + i * 40
        name = data[off:off + 8].rstrip(b"\0").decode("ascii", "replace")
        vsize, vaddr, rawsize, rawptr = struct.unpack_from("<IIII", data, off + 8)
        sections.append((name, vaddr, vsize, rawptr, rawsize))

    def rva2off(rva):
        for name, vaddr, vsize, rawptr, rawsize in sections:
            if vaddr <= rva < vaddr + max(vsize, rawsize):
                return rawptr + (rva - vaddr)
        return None

    base = rva2off(rsrc_rva)
    if base is None:
        print("resource rva not mapped")
        return 1

    def entries(dir_off):
        named, ids = struct.unpack_from("<HH", data, base + dir_off + 12)
        out = []
        for i in range(named + ids):
            e = base + dir_off + 16 + i * 8
            name_id, target = struct.unpack_from("<II", data, e)
            out.append((name_id, target))
        return out

    types = entries(0)
    print("top-level resource types:", [t[0] for t in types])
    manifest = [t for t in types if t[0] == 24]
    if not manifest:
        print("FAIL: no RT_MANIFEST (24)")
        return 1
    _, target = manifest[0]
    if target & 0x80000000:
        ids = entries(target & 0x7FFFFFFF)
        print("RT_MANIFEST ids:", [i[0] for i in ids])
        one = [i for i in ids if i[0] == 1]
        if not one:
            print("FAIL: no manifest id 1")
            return 1
        _, leaf = one[0]
    else:
        leaf = target
    if leaf & 0x80000000:
        # Third level: the language entries. Each one's target is a data
        # entry (IMAGE_RESOURCE_DATA_ENTRY), not another directory.
        langs = entries(leaf & 0x7FFFFFFF)
        print("RT_MANIFEST languages:", [l[0] for l in langs])
        if not langs:
            print("FAIL: manifest has no language entry")
            return 1
        leaf = langs[0][1]
        if leaf & 0x80000000:
            print("FAIL: unexpected extra directory level")
            return 1
    data_off, data_size, codepage, _ = struct.unpack_from("<IIII", data, base + leaf)
    raw = rva2off(data_off)
    if raw is None:
        print("FAIL: manifest data rva 0x%x not mapped" % data_off)
        return 1
    text = data[raw:raw + data_size].decode("utf-8", "replace")
    print("manifest bytes:", data_size)
    for key in ("requireAdministrator", "requestedExecutionLevel", "uiAccess"):
        print("  contains %-24s %s" % (key, key in text))
    ok = "requireAdministrator" in text and 'level="requireAdministrator"' in text
    print("RESULT:", "PASS" if ok else "FAIL")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1]))
