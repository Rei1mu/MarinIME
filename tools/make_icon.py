"""Generate assets/marin.ico — the tile the Windows input indicator shows.

Why this file exists
--------------------
`RegisterProfile` writes an `IconFile` that the taskbar input indicator renders
for a profile whose TIP is not loaded in the foreground process (Explorer never
loads marin_tsf.dll, so this is the normal case). Pointing it at Microsoft
Pinyin's ResourceDll made the indicator show *its* tile — the one whose glyph
reads 拼 — in both modes.

Qingjian ships its own .ico for exactly this reason. So do we now.

The glyph is 中拼: the mode word plus the scheme word, drawn at a legible size
for every frame instead of letting Windows downscale one big image.

Usage:  python tools/make_icon.py
Output: assets/marin.ico
"""

import os
import struct
import sys

from PIL import Image, ImageDraw, ImageFont

SIZES = [16, 20, 24, 32, 48, 64, 128, 256]
BG = (0x00, 0x78, 0xD4, 255)   # same blue as the engine's tray icon
FG = (255, 255, 255, 255)
# The scheme word only. The 中/英 word is NOT part of this file: Windows paints
# it from the keyboard open/close compartment, next to this tile. Putting both
# words in one icon is what the user rejected ("不是做在一块").
GLYPH = "拼"
FONT_CANDIDATES = [
    r"C:\Windows\Fonts\msyh.ttc",
    r"C:\Windows\Fonts\msyhbd.ttc",
    r"C:\Windows\Fonts\simhei.ttf",
]
ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
OUT = os.path.join(ROOT, "assets", "marin.ico")


def pick_font() -> str:
    for path in FONT_CANDIDATES:
        if os.path.exists(path):
            return path
    sys.exit("no CJK font found")


def render(size: int, font_path: str) -> Image.Image:
    img = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    d = ImageDraw.Draw(img)
    radius = max(2, int(size * 0.18))
    d.rounded_rectangle([0, 0, size - 1, size - 1], radius=radius, fill=BG)
    # One glyph fills most of the tile.
    px = max(8, int(size * 0.62))
    font = ImageFont.truetype(font_path, px)
    d.text((size / 2, size / 2), GLYPH, font=font, fill=FG, anchor="mm")
    return img


def bmp_frame(img) -> bytes:
    """One ICO frame as a 32bpp DIB (BITMAPINFOHEADER + XOR + AND mask).

    Small frames MUST be DIBs. Windows' icon parser does not handle a PNG
    stream in a 16/20/24 px frame; the shell's extractor walks past the end of
    the buffer and corrupts the heap (observed as ntdll 0xc0000374 in conhost,
    Notepad and SearchHost on 2026-10-23). Qingjian's .ico uses DIBs up to 48 px
    and PNG only above — that is the shape that works.
    """
    w, h = img.size
    px = img.convert("RGBA").load()
    rows = []
    for y in range(h - 1, -1, -1):  # bottom-up
        row = bytearray()
        for x in range(w):
            r, g, b, a = px[x, y]
            row += bytes((b, g, r, a))
        rows.append(bytes(row))
    xor = b"".join(rows)
    # AND mask: 1bpp, all zero = fully opaque; rows padded to 4 bytes.
    mask_stride = ((w + 31) // 32) * 4
    and_mask = b"\x00" * (mask_stride * h)
    bih = struct.pack(
        "<IiiHHIIiiII",
        40,          # biSize
        w,           # biWidth
        h * 2,       # biHeight: XOR + AND
        1,           # biPlanes
        32,          # biBitCount
        0,           # biCompression = BI_RGB
        len(xor) + len(and_mask),
        0, 0, 0, 0,
    )
    return bih + xor + and_mask


def png_frame(img) -> bytes:
    import io

    buf = io.BytesIO()
    img.save(buf, format="PNG", optimize=True)
    return buf.getvalue()


def write_ico(frames, path: str) -> None:
    """Assemble an ICO: DIB frames for the small sizes, PNG above 48 px."""
    blobs = [bmp_frame(img) if img.width <= 48 else png_frame(img) for img in frames]

    header = struct.pack("<HHH", 0, 1, len(frames))
    offset = 6 + 16 * len(frames)
    entries = b""
    for img, blob in zip(frames, blobs):
        w = 0 if img.width >= 256 else img.width
        h = 0 if img.height >= 256 else img.height
        entries += struct.pack("<BBBBHHII", w, h, 0, 0, 1, 32, len(blob), offset)
        offset += len(blob)

    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "wb") as f:
        f.write(header + entries + b"".join(blobs))


def main() -> None:
    font_path = pick_font()
    frames = [render(s, font_path) for s in SIZES]
    write_ico(frames, OUT)
    print(f"wrote {OUT} ({os.path.getsize(OUT)} bytes, {len(frames)} frames)")

    # A PNG preview next to it, so the result is inspectable without an ICO
    # viewer.
    preview = os.path.join(ROOT, "assets", "marin_icon_preview.png")
    frames[-1].save(preview)
    print(f"wrote {preview}")


if __name__ == "__main__":
    main()
