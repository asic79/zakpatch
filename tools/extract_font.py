#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 asic79
# SPDX-License-Identifier: GPL-3.0-or-later
"""Extract the engine's own 8x8 charset from the Zak DOS interpreter.

The classic v1/v2 engines carry their font inside the executable; zak.exe holds
it at 0x10d14 as 96 printable glyphs, 8 bytes each, leftmost pixel in bit 7.
The offset is verified two ways: glyph 65 must be the 'A' bitmap
183c667e66666600, and glyphs 65..80 must read A..P when drawn.
"""
from __future__ import annotations

import pathlib

ROOT = pathlib.Path(__file__).resolve().parent.parent
EXE = ROOT / "dos" / "zak.exe"
OUT = ROOT / "build" / "font8.bin"

GLYPHS = 96
FONT_OFF = 0x10e1c - (ord("A") - 32) * 8
A_GLYPH = bytes.fromhex("183c667e66666600")


def main() -> int:
    exe = EXE.read_bytes()
    font = exe[FONT_OFF:FONT_OFF + GLYPHS * 8]
    assert len(font) == GLYPHS * 8, "font window runs past the end of zak.exe"
    a = font[(ord("A") - 32) * 8:(ord("A") - 32) * 8 + 8]
    assert a == A_GLYPH, f"'A' bitmap {a.hex()} does not match the known engine glyph"
    OUT.write_bytes(font)
    print(f"font8.bin: {GLYPHS} glyphs ({len(font)} bytes) from {EXE.name} at {FONT_OFF:#x}, 'A' verified")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
