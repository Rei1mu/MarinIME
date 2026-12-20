"""Which TIPs on this machine register a given TFCAT category GUID?

A category GUID that no working TIP registers is not evidence of a capability
we should claim - it is evidence of a bogus GUID. This enumerates every CLSID
under HKLM\\SOFTWARE\\Microsoft\\CTF\\TIP and reports, for each category GUID of
interest, exactly who registered it.

    python tools\\who_registers_cat.py [guid ...]

With no arguments it checks the full set MarinIME used to register (the 16 from
the pre-QingJian-alignment build) plus the two known-bad ones.
"""

import sys
import winreg

TIP = r"SOFTWARE\Microsoft\CTF\TIP"

DEFAULT_GUIDS = {
    "534C48C1-0607-4098-A521-4FC899C73E90": "CATEGORY_OF_TIP (claimed)",
    "364215DA-75BC-11D7-A6EF-00065B84435C": "TIPCAP_WOW16",
    "9B7BE3A9-E8AB-4D47-A8FE-254FA423436D": "PROP_AUDIODATA",
    "7C6A82AE-B0D7-4F14-A745-14F28B009D61": "PROP_INKDATA",
    "24AF3031-852D-40A2-BC09-8992898CE722": "PROPSTYLE_CUSTOM",
    "565FB8D8-6BD4-4CA1-B223-0F2CCB8F4F96": "PROPSTYLE_STATIC",
    "85F9794B-4D19-40D8-8864-4E747371A66D": "PROPSTYLE_STATICCOMPACT",
    "B95F181B-EA4C-4AF1-8056-7C321ABBB091": "DISPLAYATTRIBUTEPROPERTY",
    "34745C63-B2F0-4784-8B67-5E12C8701A31": "TIP_KEYBOARD (kept)",
    "49D2F9CE-1F5E-11D7-A6D3-00065B84435C": "TIPCAP_SECUREMODE (kept)",
    "49D2F9CF-1F5E-11D7-A6D3-00065B84435C": "TIPCAP_UIELEMENTENABLED (kept)",
    "CCF05DD7-4A87-11D7-A6E2-00065B84435C": "TIPCAP_INPUTMODECOMPARTMENT (kept)",
    "364215D9-75BC-11D7-A6EF-00065B84435C": "TIPCAP_COMLESS (kept)",
    "13A016DF-560B-46CD-947A-4C3AF1E0E35D": "TIPCAP_IMMERSIVESUPPORT (kept)",
    "25504FB4-7BAB-4BC1-9C69-CF81890F0EF5": "TIPCAP_SYSTRAYSUPPORT (kept)",
    "046B8C80-1647-40F7-9B21-B93B81AABC1B": "DISPLAYATTRIBUTEPROVIDER (kept)",
    "3AF314A2-D79F-4B1B-9992-15086D339B05": "TIPCAP_DUALMODE (removed earlier)",
    "74769EE9-4A66-4F9D-90D6-BF8B7C3EB461": "TIPCAP_LOCALSERVER (removed earlier)",
}

# A friendly name per TIP CLSID, so the report is readable.
TIP_NAMES = {
    "7A1B4C9E-2D3F-4E5A-9B6C-1D2E3F4A5B6C": "MarinIME",
    "4FDCA82D-E923-49BF-9E75-BB906B93B8BB": "QingJian",
    "81D4E9C9-1D3B-41BC-9E6C-4B40BF79E35E": "MS Pinyin",
}


def subkeys(key):
    out = []
    i = 0
    while True:
        try:
            out.append(winreg.EnumKey(key, i))
        except OSError:
            return out
        i += 1


def tip_name(clsid):
    if clsid.upper() in TIP_NAMES:
        return TIP_NAMES[clsid.upper()]
    try:
        k = winreg.OpenKeyEx(
            winreg.HKEY_LOCAL_MACHINE,
            r"SOFTWARE\Classes\CLSID\{%s}" % clsid,
            0,
            winreg.KEY_READ,
        )
        try:
            name, _d, _k = winreg.EnumValue(k, 0)
            return name or clsid
        except OSError:
            return clsid
        finally:
            winreg.CloseKey(k)
    except OSError:
        return clsid


def main():
    wanted = sys.argv[1:] or list(DEFAULT_GUIDS)
    wanted_up = [g.upper().strip("{}") for g in wanted]
    label = {g.upper().strip("{}"): DEFAULT_GUIDS.get(g.upper(), "") for g in wanted}

    found = {g: [] for g in wanted_up}
    try:
        root = winreg.OpenKeyEx(winreg.HKEY_LOCAL_MACHINE, TIP, 0, winreg.KEY_READ)
    except OSError:
        print("cannot open HKLM\\%s" % TIP)
        return 1

    tips = subkeys(root)
    print("Installed TIPs under HKLM\\%s : %d" % (TIP, len(tips)))
    print()
    for clsid in tips:
        try:
            cat = winreg.OpenKeyEx(root, clsid + r"\Category\Item", 0, winreg.KEY_READ)
        except OSError:
            continue
        try:
            for item in subkeys(cat):
                try:
                    ik = winreg.OpenKeyEx(cat, item, 0, winreg.KEY_READ)
                except OSError:
                    continue
                for c in subkeys(ik):
                    cu = c.upper().strip("{}")
                    if cu in found:
                        found[cu].append((clsid, item))
                winreg.CloseKey(ik)
        finally:
            winreg.CloseKey(cat)
    winreg.CloseKey(root)

    for g in wanted_up:
        who = found[g]
        tag = label.get(g) or ""
        if not who:
            print("  %-40s %-34s  registered by: NOBODY" % (g, tag))
        else:
            names = []
            for clsid, item in who:
                names.append("%s (item=%s)" % (tip_name(clsid), item[:8] + "..."))
            print("  %-40s %-34s  registered by: %s" % (g, tag, "; ".join(names)))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
