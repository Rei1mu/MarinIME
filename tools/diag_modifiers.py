"""Is a modifier key stuck down right now?

`keymap.keyAction` returns .pass for a letter whenever Shift is reported as
down, so a stuck Shift makes every typed letter look like "the IME refuses to
eat the key" when in fact the harness (or a half-finished Win+Space) left the
modifier held. This prints the live async state of the modifiers.

    python tools\\diag_modifiers.py
"""

import ctypes

MODS = [
    ("VK_SHIFT", 0x10),
    ("VK_LSHIFT", 0xA0),
    ("VK_RSHIFT", 0xA1),
    ("VK_CONTROL", 0x11),
    ("VK_MENU(Alt)", 0x12),
    ("VK_LWIN", 0x5B),
    ("VK_RWIN", 0x5C),
    ("VK_SPACE", 0x20),
]


def main():
    user32 = ctypes.WinDLL("user32", use_last_error=True)
    user32.GetAsyncKeyState.restype = ctypes.c_short
    user32.GetAsyncKeyState.argtypes = [ctypes.c_int]

    user32.GetKeyState.restype = ctypes.c_short
    user32.GetKeyState.argtypes = [ctypes.c_int]

    print("%-14s %-8s %-22s %s" % ("key", "vk", "async (bit15=down)", "thread state"))
    for name, vk in MODS:
        a = user32.GetAsyncKeyState(vk) & 0xFFFF
        t = user32.GetKeyState(vk) & 0xFFFF
        down = "DOWN" if a & 0x8000 else "up"
        toggled = " toggled" if a & 0x0001 else ""
        print("%-14s 0x%02X     0x%04X %-8s%-9s 0x%04X" % (name, vk, a, down, toggled, t))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
