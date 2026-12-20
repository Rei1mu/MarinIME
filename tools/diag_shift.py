import ctypes
import time

u32 = ctypes.windll.user32
k32 = ctypes.windll.kernel32

print("GetAsyncKeyState(VK_SHIFT=0x10) high bit:",
      bool(u32.GetAsyncKeyState(0x10) & 0x8000))
print("GetKeyState(VK_SHIFT) high bit:",
      bool(u32.GetKeyState(0x10) & 0x8000))
print("GetAsyncKeyState(VK_LWIN=0x5B) high bit:",
      bool(u32.GetAsyncKeyState(0x5B) & 0x8000))
print("GetAsyncKeyState(VK_CONTROL=0x11) high bit:",
      bool(u32.GetAsyncKeyState(0x11) & 0x8000))
print("GetAsyncKeyState(VK_MENU=0x12) high bit:",
      bool(u32.GetAsyncKeyState(0x12) & 0x8000))

# toggle-state bits (low bit) too, for completeness
for name, vk in (("SHIFT", 0x10), ("LWIN", 0x5B), ("CONTROL", 0x11),
                 ("MENU", 0x12), ("CAPITAL", 0x14)):
    st = u32.GetAsyncKeyState(vk) & 0xFFFF
    print(f"  {name}: async=0x{st:04x} keystate=0x{u32.GetKeyState(vk) & 0xFFFF:04x}")
