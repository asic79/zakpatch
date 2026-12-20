# SPDX-FileCopyrightText: 2026 asic79
# SPDX-License-Identifier: GPL-3.0-or-later

"""Decode a Zak McKracken room picture in the V1 charset format.

The DOS release this project uses is the V1 interpreter (confirmed by the
reference engine logging _game.version == 1). The room resource carries the
picture as a C64-style character-cell layer:

    word 0x0A  offset of the character bitmaps (2048 bytes decoded = 256 cells
               of 8 rows, 1 bit per pixel)
    word 0x0C  offset of the picture map, one byte per cell: which character
    word 0x0E  offset of the colour map, one byte per cell: cell colour (&7)
    word 0x10  offset of the mask map, one byte per cell
    word 0x18  offset of the mask characters
    bytes 6-9  base colours 0-2; colour 3 comes from the colour map per cell

All five blocks are compressed with decodeV1Gfx:

    4 "common" colour bytes, then per byte:
    bit 7 set    common colour [(b >> 5) & 3], run = (b & 0x1F) + 1
    bit 6 set    colour from the next byte, run = (b & 0x3F) + 1
    else         run + 1 literal bytes

A cell is 8x8 pixels; each row byte holds four 2-bit colour selectors, each
selector painting TWO adjacent pixels (multicolour). The screen colour is
colorMap_v1zakEGA[ selected base colour ].

Verified against the engine's own screen dump for room 2 (vs002.raw).
"""
from __future__ import annotations

import sys as _zsys, pathlib as _zp; _zsys.path.insert(0, str(_zp.Path(__file__).resolve().parent))
from zakpaths import ROOT, SCUMMVM, SCRATCH  # REPO-PATHS
import pathlib
import sys

from PIL import Image

ROOT = pathlib.Path(__file__).resolve().parent.parent
DUMPS = (SCUMMVM / "dumps")

# ScummVM palette.cpp v1ColorMaps[1]: ZAK EGA/Tandy/MCGA/CGA-composite
ZAK_EGA_MAP = [0x00, 0x0F, 0x04, 0x03, 0x05, 0x02, 0x01, 0x0E,
               0x0C, 0x06, 0x0D, 0x08, 0x07, 0x0A, 0x09, 0x07]


def decode_v1_gfx(res: bytes, off: int, size: int) -> bytes:
    """The engine's decodeV1Gfx: RLE with four common colours."""
    pos = off
    common = res[pos:pos + 4]
    pos += 4
    out = bytearray()
    while len(out) < size:
        run = res[pos]
        pos += 1
        if run & 0x80:
            color = common[(run >> 5) & 3]
            run &= 0x1F
            out += bytes([color]) * (run + 1)
        elif run & 0x40:
            run &= 0x3F
            color = res[pos]
            pos += 1
            out += bytes([color]) * (run + 1)
        else:
            out += res[pos:pos + run + 1]
            pos += run + 1
    return bytes(out[:size])


def decode_room_picture(res: bytes, sel_tag: bool = False) -> dict:
    wc, hc = res[4], res[5]                 # cells
    w, h = wc * 8, hc * 8
    off = lambda i: int.from_bytes(res[i:i + 2], "little")
    charmap = decode_v1_gfx(res, off(0x0A), 2048)
    picmap = decode_v1_gfx(res, off(0x0C), wc * hc)
    colormap = decode_v1_gfx(res, off(0x0E), wc * hc)
    maskmap = decode_v1_gfx(res, off(0x10), wc * hc)
    colors = [res[6], res[7], res[8]]       # colours[3] comes per cell row

    pixels = [[0] * w for _ in range(h)]
    for strip in range(wc):                 # one strip = one cell column
        for cy in range(hc):
            colors3 = colormap[cy + strip * hc] & 7
            pal = [colors[0], colors[1], colors[2], colors3]
            charidx = picmap[cy + strip * hc] * 8
            for i in range(8):
                c = charmap[charidx + i]
                row = pixels[cy * 8 + i]
                base = strip * 8
                for k in range(4):
                    sel = (c >> (6 - 2 * k)) & 3
                    v = -sel if sel_tag and sel in (1, 2) else ZAK_EGA_MAP[pal[sel]]
                    row[base + 2 * k] = v
                    row[base + 2 * k + 1] = v
    return {
        "pixels": pixels, "width": w, "height": h,
        "charmap": charmap, "picmap": picmap, "colormap": colormap,
        "maskmap": maskmap,
    }


def composite_room(res: bytes, keep=None, sel_tag: bool = False) -> tuple[list[list[int]], int, int]:
    """Background + the objects drawn in the engine's reverse-slot order.

    keep: None draws EVERY object (all alternate states, stacked - the pen
    analysis wants every colour); a function of the object id selects the
    ones the engine draws (GFX-GLITCH, 2026-11-21: drawRoomObjects draws
    an object only when its state has kObjectStateIntrinsic).
    sel_tag (ROOM-COLOR-PENS): selector 1 / 2 pixels come out as -1 / -2
    (the header colours, which may have pens of their own)."""
    n = res[0x14]
    imgs = [int.from_bytes(res[28 + 2 * i:28 + 2 * i + 2], "little") for i in range(n)]
    codes = [int.from_bytes(res[28 + 2 * n + 2 * i:28 + 2 * n + 2 * i + 2], "little") for i in range(n)]
    pic = decode_room_picture(res, sel_tag)
    pixels, charmap = pic["pixels"], pic["charmap"]
    w, h = pic["width"], pic["height"]
    comp = [row[:] for row in pixels]
    for i in range(n - 1, -1, -1):
        co = codes[i]
        if keep is not None and not keep(res[co + 4] | res[co + 5] << 8):
            continue
        x = res[co + 7] * 8
        y = (res[co + 8] & 0x7F) * 8
        wc = res[co + 9]
        hc = (res[co + 13] & 0xF8) >> 3
        if x >= w or y >= h:
            continue
        m = decode_v1_gfx(res, imgs[i], wc * hc * 3)
        pic_p, col_p = m[:wc * hc], m[wc * hc:2 * wc * hc]
        for strip in range(wc):
            for cy in range(hc):
                pal4 = [res[6], res[7], res[8], col_p[cy * wc + strip] & 7]
                charidx = pic_p[cy * wc + strip] * 8
                for r in range(8):
                    c = charmap[charidx + r]
                    gy = y + cy * 8 + r
                    if gy >= h:
                        continue
                    for k in range(4):
                        sel = (c >> (6 - 2 * k)) & 3
                        gx = x + strip * 8 + 2 * k
                        if gx < w:
                            v = -sel if sel_tag and sel in (1, 2) else ZAK_EGA_MAP[pal4[sel]]
                            comp[gy][gx] = v
                            comp[gy][gx + 1] = v
    return comp, w, h


def main(argv: list[str]) -> int:
    name = argv[1] if len(argv) > 1 else "room002"
    mode = argv[2] if len(argv) > 2 else "composite"
    res = (ROOT / "data" / "rooms" / f"{name}.res").read_bytes()
    if mode == "background":
        pic = decode_room_picture(res)
        w, h, pixels = pic["width"], pic["height"], pic["pixels"]
    else:
        pixels, w, h = composite_room(res)
    print(f"{name} ({mode}): {w}x{h}")

    vs = (DUMPS / f"vs{name[4:]}.raw").read_bytes()
    vw = 320
    vh = len(vs) // vw
    same = sum(1 for y in range(vh) for x in range(vw)
               if pixels[y][x] == vs[y * vw + x])
    print(f"engine screen (left {vw} columns): agreement {same/(vw*vh)*100:.3f}%")

    pal = (DUMPS / f"pal{name[4:]}.raw").read_bytes()
    img = Image.new("RGB", (w, h))
    px = img.load()
    for y in range(h):
        for x in range(w):
            i = pixels[y][x]
            px[x, y] = (pal[3 * i], pal[3 * i + 1], pal[3 * i + 2])
    out = ROOT / "art" / f"v1{mode[:2]}_{name}.png"
    img.save(out)
    print(f"wrote {out}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
