#!/usr/bin/env python3
"""Patch Horohi/soloist libpulse.so.0 to avoid ALSA dmix poll spin-loop.

At offset 0x6c38 inside shim_stream_set_output(stream, enable):
  original: a1 7a 1e 12  ->  and w1, w21, #0xfffffffd  (leaves POLLIN armed)
  patched:  01 00 80 52  ->  mov w1, #0x0              (clears all io_event flags)

Usage:
  patch-libpulse-dmix.py [--check|--revert|--backup] /path/to/libpulse.so.0
"""
import os
import shutil
import sys

OFFSET = 0x6C38
ORIG_BYTES = bytes.fromhex("a17a1e12")
PATCH_BYTES = bytes.fromhex("01008052")


def main() -> int:
    check = False
    revert = False
    backup = False
    args = []
    for arg in sys.argv[1:]:
        if arg == "--check":
            check = True
        elif arg == "--revert":
            revert = True
        elif arg == "--backup":
            backup = True
        elif arg.startswith("-"):
            print(f"Unknown option: {arg}", file=sys.stderr)
            print(__doc__.strip(), file=sys.stderr)
            return 2
        else:
            args.append(arg)

    if len(args) != 1 or (check and revert):
        print(__doc__.strip(), file=sys.stderr)
        return 2

    path = args[0]
    bak = path + ".orig"

    if revert:
        if not os.path.exists(bak):
            print(f"Backup not found: {bak}", file=sys.stderr)
            return 1
        shutil.copy2(bak, path)
        print(f"Reverted {path} from {bak}")
        return 0

    with open(path, "rb") as f:
        data = bytearray(f.read())

    if len(data) <= OFFSET + 4:
        print(f"File too small: {path}", file=sys.stderr)
        return 1

    cur = bytes(data[OFFSET : OFFSET + 4])
    if check:
        if cur == PATCH_BYTES:
            print(f"OK (patched) at 0x{OFFSET:x}: {cur.hex()}")
            return 0
        print(
            f"NOT patched at 0x{OFFSET:x}: {cur.hex()} "
            f"(expected {PATCH_BYTES.hex()})",
            file=sys.stderr,
        )
        return 1

    if cur == PATCH_BYTES:
        print(f"Already patched at 0x{OFFSET:x}: {cur.hex()}")
        return 0
    if cur != ORIG_BYTES:
        print(
            f"Unexpected bytes at 0x{OFFSET:x}: {cur.hex()} "
            f"(expected {ORIG_BYTES.hex()}). Refusing to patch.",
            file=sys.stderr,
        )
        return 1

    if backup and not os.path.exists(bak):
        shutil.copy2(path, bak)
        print(f"Backup saved to {bak}")

    data[OFFSET : OFFSET + 4] = PATCH_BYTES
    mode = os.stat(path).st_mode & 0o777
    tmp = path + ".tmp"
    with open(tmp, "wb") as f:
        f.write(data)
    os.chmod(tmp, mode)
    os.replace(tmp, path)
    print(f"Patched {path} at 0x{OFFSET:x}: {ORIG_BYTES.hex()} -> {PATCH_BYTES.hex()}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
