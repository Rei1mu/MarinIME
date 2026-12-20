"""Add callconv(.winapi) to every Win32 extern fn declaration under src/.

Why: on x64 there is a single calling convention, so `extern "user32" fn X()`
implicitly uses the right one. On x86 the default is cdecl (`_X`) while every
Win32 API is stdcall (`_X@N`), so the x86 adapter failed to link with ~54
"undefined symbol" errors. Naming the convention explicitly is correct on
both bitnesses and is a no-op on x64.

Only declarations of the form  extern "<lib>" fn Name(...) Ret;  are touched.
Function-pointer typedefs (`*const fn (...) callconv(.winapi) ...`) are not
extern declarations and already spell out their convention.
"""

import re
import sys
from pathlib import Path

DECL = re.compile(r'extern\s+"([^"]+)"\s+fn\s+([A-Za-z_]\w*)\s*\(')


def fix_file(path: Path) -> int:
    text = path.read_text(encoding="utf-8")
    out = []
    pos = 0
    changed = 0
    while True:
        m = DECL.search(text, pos)
        if not m:
            break
        # Find the parameter list's closing paren.
        i = m.end() - 1  # at '('
        depth = 0
        while i < len(text):
            ch = text[i]
            if ch == "(":
                depth += 1
            elif ch == ")":
                depth -= 1
                if depth == 0:
                    break
            i += 1
        if i >= len(text):
            break  # malformed; leave alone
        close_paren = i
        # Statement terminator: extern declarations are one per ';'.
        semi = text.find(";", close_paren)
        if semi < 0:
            break
        ret = text[close_paren + 1 : semi]
        if "callconv" in ret or "callconv" in text[m.start() : close_paren]:
            pos = semi + 1
            continue
        insert_at = close_paren + 1
        out.append(text[pos:insert_at])
        out.append(" callconv(.winapi) ")
        pos = insert_at
        changed += 1
    if changed == 0:
        return 0
    out.append(text[pos:])
    path.write_text("".join(out), encoding="utf-8")
    return changed


def main():
    total = 0
    for p in sorted(Path("src").rglob("*.zig")):
        n = fix_file(p)
        if n:
            print(f"{p}: {n} declaration(s)")
            total += n
    print(f"total: {total}")
    return 0 if total else 1


if __name__ == "__main__":
    sys.exit(main())
