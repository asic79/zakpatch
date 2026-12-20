# SPDX-FileCopyrightText: 2026 asic79
# SPDX-License-Identifier: GPL-3.0-or-later

"""Build a .CPR cartridge image.

Container, per CPCWiki "Format:CPR CPC Plus cartridge file format": RIFF with
form type "AMS!", one chunk per 16K cartridge block, chunk id "cb00".."cb31".
The RIFF form type is part of the RIFF chunk's data, so the first block chunk
starts at byte 12, not byte 8.
"""
from __future__ import annotations

import struct
import sys

BLOCK = 0x4000


def pack(banks: list[bytes]) -> bytes:
    if len(banks) > 32:
        raise ValueError("a cartridge holds at most 32 blocks")
    body = bytearray(b"AMS!")
    for n, data in enumerate(banks):
        if len(data) > BLOCK:
            raise ValueError(f"block {n} is {len(data)} bytes, limit {BLOCK}")
        data = data + bytes(BLOCK - len(data))
        body += b"cb%02d" % n
        body += struct.pack("<I", len(data))
        body += data
        if len(data) & 1:          # RIFF chunks are word aligned
            body += b"\x00"
    out = bytearray(b"RIFF") + struct.pack("<I", len(body)) + bytes(body)
    return bytes(out)


def main(argv: list[str]) -> int:
    if len(argv) < 3:
        print("usage: mkcpr.py OUT.cpr BLOCK0.bin [BLOCK1.bin ...]")
        return 2
    # GATE B (2026-11-21): an argument "N:path" places that file at block N
    # (the room pages from 16 up); any gap is an empty block.  Plain paths
    # are positional, as before.
    banks: list[bytes] = []
    for arg in argv[2:]:
        head, sep, tail = arg.partition(":")
        if sep and head.isdigit():
            at = int(head)
            if at < len(banks):
                raise ValueError(f"block {at} is already taken ({arg})")
            banks += [b""] * (at - len(banks))
            banks.append(open(tail, "rb").read())
        else:
            banks.append(open(arg, "rb").read())
    data = pack(banks)
    with open(argv[1], "wb") as f:
        f.write(data)
    print(f"{argv[1]}: {len(data)} bytes, {len(banks)} blocks")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
