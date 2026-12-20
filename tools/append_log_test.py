"""Can an ordinary child process append to the TIP log file?

The Zig probe got ERROR_ACCESS_DENIED on CreateFileW(FILE_APPEND_DATA) while
PowerShell's own Add-Content succeeded - which would mean either the harness
sandbox filters child processes, or something is wrong with how the probe
opens the file. This settles it with a third, independent writer.

    python tools/append_log_test.py
"""

import os
import sys

PATH = os.path.join(os.environ["LOCALAPPDATA"], "MarinIME", "marin_debug.log")


def main():
    try:
        with open(PATH, "a", encoding="utf-8") as f:
            f.write("[py] append test from a plain child process\n")
        print("append OK ->", PATH)
        return 0
    except OSError as exc:
        print(f"append FAILED: {exc} ({getattr(exc, 'winerror', '?')})")
        return 1


if __name__ == "__main__":
    sys.exit(main())
