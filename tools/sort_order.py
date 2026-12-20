"""Is the per-language default TIP decided by the User Profile sort value?

Fresh processes currently see Microsoft Pinyin as the ACTIVE 0804 profile
(GetProfile dwFlags bit0). MarinIME is only enabled. If the lowest sort value
wins, setting ours below Pinyin's makes every new thread - including every new
console window - activate MarinIME by default, which is exactly what the user
needs: no Win+Space dance, just open a window and type.

HKCU only, no admin. Restores nothing on purpose - the caller decides.
"""

import sys
import winreg

KEY = r"Control Panel\International\User Profile\zh-Hans-CN"
PINYIN = "0804:{81D4E9C9-1D3B-41BC-9E6C-4B40BF79E35E}{FA550B04-5AD7-411F-A5AC-CA038EC515D7}"
MARIN = "0804:{7A1B4C9E-2D3F-4E5A-9B6C-1D2E3F4A5B6C}{9E7C4B1A-3D2F-4E5A-8B6C-1D2E3F4A5B6D}"


def read():
    with winreg.OpenKey(winreg.HKEY_CURRENT_USER, KEY) as k:
        out = {}
        for name in (PINYIN, MARIN):
            try:
                val, kind = winreg.QueryValueEx(k, name)
                out[name] = (val, kind)
            except FileNotFoundError:
                out[name] = (None, None)
        return out


def main():
    mode = sys.argv[1] if len(sys.argv) > 1 else "show"
    before = read()
    print("before:")
    for name, (val, kind) in before.items():
        tag = "Pinyin" if name == PINYIN else "MarinIME"
        print(f"  {tag}: {val} (kind={kind})")

    if mode == "promote":
        with winreg.OpenKey(winreg.HKEY_CURRENT_USER, KEY, 0,
                            winreg.KEY_SET_VALUE) as k:
            # keep the value kinds Windows wrote
            _, pkind = before[PINYIN]
            _, mkind = before[MARIN]
            winreg.SetValueEx(k, MARIN, 0, mkind or winreg.REG_DWORD, 0)
            winreg.SetValueEx(k, PINYIN, 0, pkind or winreg.REG_DWORD, 1)
        print("\nafter promote (MarinIME=0, Pinyin=1):")
        for name, (val, kind) in read().items():
            tag = "Pinyin" if name == PINYIN else "MarinIME"
            print(f"  {tag}: {val} (kind={kind})")
    elif mode == "restore":
        with winreg.OpenKey(winreg.HKEY_CURRENT_USER, KEY, 0,
                            winreg.KEY_SET_VALUE) as k:
            _, pkind = before[PINYIN]
            _, mkind = before[MARIN]
            winreg.SetValueEx(k, MARIN, 0, mkind or winreg.REG_DWORD, 2)
            winreg.SetValueEx(k, PINYIN, 0, pkind or winreg.REG_DWORD, 1)
        print("\nrestored (MarinIME=2, Pinyin=1)")


if __name__ == "__main__":
    main()
