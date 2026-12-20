#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 asic79
# SPDX-License-Identifier: GPL-3.0-or-later
"""Build the room-music ROM bank (2 banks = 32 KB) for the SOUND-MUSIC PoC.

Layout:
    +0      num_tracks (1 byte)
    +1      per track, 5 bytes: [room_id(1)][offset u16][length u16]
    +1+5n   frame data (the tracks' compact .ayc.bin, concatenated)

The replayer (src/zak.asm music_tick / mread) reads the frames straight
from cart ROM banks 2/3 via RMR2 - nothing is copied to RAM (the memory
rules: RAM banks 6/7 are reserved).  Offsets are relative to the start of
the music blob (bank 2, 0x0000).  This is the 50 Hz PoC format; the 300 Hz
player and format (src/aymus.inc, tools/aymus.py, tools/mkmusbanks.py -
cart pages 8+ via the upper-ROM window) replace it when the game is
switched over (SOUND-MUSIC-QUALITY, 2026-11-20).

Usage: python3 tools/mkmusic.py [out]
"""
import struct
import sys

# (room_id, compact frames file).  PoC subset; the full 12-track set is
# tech debt (BOARD.md).  room 58 = title screen, room 46 = the boot room.
TRACKS = [
    (58, "build/ay/01.ayc.bin"),
    (46, "build/ay/03.ayc.bin"),
]


def build(out):
    n = len(TRACKS)
    table = bytearray([n])
    off = 1 + n * 5
    blobs = []
    for room, path in TRACKS:
        frames = open(path, "rb").read()
        table.append(room)
        table += struct.pack("<HH", off, len(frames))
        off += len(frames)
        blobs.append(frames)
    body = bytes(table) + b"".join(blobs)
    assert off <= 0x8000, f"music blob {off} bytes exceeds 32 KB"
    body += bytes(0x8000 - len(body))
    # two cartridge banks (RMR2 0xBA = bank 2, 0xBB = bank 3)
    open(out + "2.bin", "wb").write(body[:0x4000])
    open(out + "3.bin", "wb").write(body[0x4000:])
    print(f"{out}2.bin + {out}3.bin: 32768 bytes "
          f"({n} tracks, frame data ends at {off:#x})")


if __name__ == "__main__":
    build(sys.argv[1] if len(sys.argv) > 1 else "build/music")
