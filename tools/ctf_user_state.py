"""What does CTF keep per-user for each installed TIP?

The per-user tree under HKCU\\SOFTWARE\\Microsoft\\CTF\\TIP is what decides
whether msctf ever *creates* a text service (as opposed to merely listing it).
This prints, for every installed TIP, the language/profile keys that actually
exist and the Enable value on each - plus the user's input-method list order.

    python tools\\ctf_user_state.py
"""

import winreg

CTF = r"SOFTWARE\Microsoft\CTF\TIP"
LANGKEY = r"Control Panel\International\User Profile\zh-Hans-CN"

TARGETS = [
    ("MarinIME", "{7A1B4C9E-2D3F-4E5A-9B6C-1D2E3F4A5B6C}"),
    ("QingJian", "{4FDCA82D-E923-49BF-9E75-BB906B93B8BB}"),
    ("MSPinyin", "{81D4E9C9-1D3B-41BC-9E6C-4B40BF79E35E}"),
]


def subkeys(key):
    out = []
    i = 0
    while True:
        try:
            out.append(winreg.EnumKey(key, i))
        except OSError:
            return out
        i += 1


def values(key):
    out = {}
    i = 0
    while True:
        try:
            name, data, _kind = winreg.EnumValue(key, i)
            out[name or "(default)"] = data
        except OSError:
            return out
        i += 1


def walk_tip(label, clsid):
    print("=" * 74)
    print("%s  %s" % (label, clsid))
    print("=" * 74)
    try:
        tip = winreg.OpenKeyEx(winreg.HKEY_CURRENT_USER, CTF + "\\" + clsid, 0, winreg.KEY_READ)
    except OSError:
        print("  HKCU\\...\\CTF\\TIP\\{clsid}  -> ABSENT (CTF has no per-user state)")
        print()
        return
    try:
        print("  HKCU per-user tree exists. Subkeys: %s" % (subkeys(tip) or "(none)"))
        try:
            lp = winreg.OpenKeyEx(tip, "LanguageProfile", 0, winreg.KEY_READ)
        except OSError:
            print("  no LanguageProfile under the per-user tree")
            print()
            return
        for lang in subkeys(lp):
            lk = winreg.OpenKeyEx(lp, lang, 0, winreg.KEY_READ)
            print("  LanguageProfile\\%s" % lang)
            for prof in subkeys(lk):
                pk = winreg.OpenKeyEx(lk, prof, 0, winreg.KEY_READ)
                v = values(pk)
                en = v.get("Enable", "<missing>")
                print("      \\%-40s Enable=%s  values=%s" % (prof, en, sorted(v)))
            winreg.CloseKey(lk)
        winreg.CloseKey(lp)
    finally:
        winreg.CloseKey(tip)
    print()


def walk_user_list():
    print("=" * 74)
    print("User input-method list  HKCU\\%s" % LANGKEY)
    print("=" * 74)
    try:
        k = winreg.OpenKeyEx(winreg.HKEY_CURRENT_USER, LANGKEY, 0, winreg.KEY_READ)
    except OSError:
        print("  (absent)")
        return
    rows = []
    for name, data in sorted(values(k).items(), key=lambda kv: str(kv[1])):
        rows.append((data, name))
    for pos, name in rows:
        marker = ""
        if "7A1B4C9E" in name.upper():
            marker = "   <== MarinIME"
        elif "4FDCA82D" in name.upper():
            marker = "   <== QingJian"
        elif "81D4E9C9" in name.upper():
            marker = "   <== MSPinyin"
        print("  %-6s %s%s" % (pos, name, marker))
    winreg.CloseKey(k)
    print()


def main():
    for label, clsid in TARGETS:
        walk_tip(label, clsid)
    walk_user_list()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
