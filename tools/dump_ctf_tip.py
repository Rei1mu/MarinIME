"""Structural dump + diff of two CTF TIP registry trees.

Usage:
    python tools\dump_ctf_tip.py <clsid-or-name> [<clsid-or-name>]

Names understood:
    marin   -> {7A1B4C9E-2D3F-4E5A-9B6C-1D2E3F4A5B6C}
    qj      -> {4FDCA82D-E923-49BF-9E75-BB906B93B8BB}   (QingJian)
    pinyin  -> {81D4E9C9-1D3B-41BC-9E6C-4B40BF79E35E}   (Microsoft Pinyin)

Prints, for every key under the TIP root (in both the 64-bit view and the
Wow6432Node mirror), the subkey names and the value names + data. Value data is
normalised (GUIDs upper-cased, paths lower-cased) so a diff between two TIPs
shows only meaningful differences.

This is the tool that answers "what is different about our registration" by
direct observation instead of theory.
"""

import sys
import winreg

NAMED = {
    "marin": "{7A1B4C9E-2D3F-4E5A-9B6C-1D2E3F4A5B6C}",
    "qj": "{4FDCA82D-E923-49BF-9E75-BB906B93B8BB}",
    "qingjian": "{4FDCA82D-E923-49BF-9E75-BB906B93B8BB}",
    "pinyin": "{81D4E9C9-1D3B-41BC-9E6C-4B40BF79E35E}",
    "mspinyin": "{81D4E9C9-1D3B-41BC-9E6C-4B40BF79E35E}",
}

ROOTS = [
    ("64", winreg.HKEY_LOCAL_MACHINE, r"SOFTWARE\Microsoft\CTF\TIP"),
    ("wow", winreg.HKEY_LOCAL_MACHINE, r"SOFTWARE\Wow6432Node\Microsoft\CTF\TIP"),
    ("hkcu", winreg.HKEY_CURRENT_USER, r"SOFTWARE\Microsoft\CTF\TIP"),
    ("hklm-clsid", winreg.HKEY_LOCAL_MACHINE, r"SOFTWARE\Classes\CLSID"),
    ("wow-clsid", winreg.HKEY_LOCAL_MACHINE, r"SOFTWARE\Classes\Wow6432Node\CLSID"),
    ("hkcu-clsid", winreg.HKEY_CURRENT_USER, r"SOFTWARE\Classes\CLSID"),
]

# Value names that are pure noise for this comparison.
SKIP_VALUES = {"Description"}


def norm(v):
    if isinstance(v, bytes):
        try:
            v = v.decode("utf-16-le").rstrip("\x00")
        except Exception:
            return "<bytes:%d>" % len(v)
    s = str(v)
    if "{" in s and "}" in s:
        return s.upper()
    if "\\" in s or "/" in s or s.lower().endswith(".dll"):
        return s.lower()
    return s


def dump_key(hive, base, clsid, view):
    """Yield (relpath, [subkeys], {valuename: normdata}) for every key."""
    root = base + "\\" + clsid
    try:
        top = winreg.OpenKeyEx(hive, root, 0, winreg.KEY_READ)
    except OSError:
        return
    stack = [(top, "")]
    try:
        while stack:
            key, rel = stack.pop()
            try:
                subs = []
                i = 0
                while True:
                    try:
                        subs.append(winreg.EnumKey(key, i))
                    except OSError:
                        break
                    i += 1
                vals = {}
                i = 0
                while True:
                    try:
                        name, data, _kind = winreg.EnumValue(key, i)
                    except OSError:
                        break
                    vals[name or "(default)"] = norm(data)
                    i += 1
            except OSError:
                continue
            yield (view, rel, sorted(subs), vals)
            for s in subs:
                try:
                    stack.append((winreg.OpenKeyEx(key, s, 0, winreg.KEY_READ), rel + "\\" + s if rel else s))
                except OSError:
                    pass
            winreg.CloseKey(key)
    finally:
        winreg.CloseKey(top)


def render(label, clsid):
    lines = []
    for view, hive, base in ROOTS:
        found = False
        for v, rel, subs, vals in dump_key(hive, base, clsid, view):
            found = True
            lines.append("[%s] %s" % (view, rel or "(root)"))
            for k, val in sorted(vals.items()):
                if k in SKIP_VALUES:
                    continue
                lines.append("      %-24s = %s" % (k, val))
            for s in subs:
                lines.append("      <key> %s" % s)
        if found:
            lines.append("")
    return lines


def main():
    if len(sys.argv) < 2:
        print(__doc__)
        return 1
    labels = sys.argv[1:]
    blobs = {}
    for lab in labels:
        clsid = NAMED.get(lab.lower(), lab)
        blobs[lab] = render(lab, clsid)
        print("=" * 78)
        print("### %s  (%s)" % (lab, clsid))
        print("=" * 78)
        out = blobs[lab]
        print("\n".join(out) if out else "  (nothing registered under this CLSID)")
        print()

    if len(labels) == 2:
        a, b = labels
        print("=" * 78)
        print("### DIFF  %s vs %s" % (a, b))
        print("=" * 78)
        import difflib
        d = list(difflib.unified_diff(blobs[a], blobs[b], a, b, lineterm="", n=1))
        print("\n".join(d) if d else "  (identical shape)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
