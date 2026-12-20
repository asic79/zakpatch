# SPDX-FileCopyrightText: 2026 asic79
# SPDX-License-Identifier: GPL-3.0-or-later

"""Build the screen and palettes for the raster-split test cartridge.

Three bands over 320x200, on the eight-by-eight grid agreed in the layout:

    lines   0- 15   mode 1, 320 wide   dialogue and sentence line
    lines  16-143   mode 0, 160 wide   room picture
    lines 144-199   mode 1, 320 wide   verb cells and inventory

The CPC stores a line as eighty bytes in both modes - mode 0 is 160 pixels at four
bits each, mode 1 is 320 pixels at two bits each - so the screen layout is
identical between bands and only the Gate Array mode register differs per band.
Lines are arranged in blocks of eight, each block 0x800 further on.
"""
from __future__ import annotations

import sys as _zsys, pathlib as _zp; _zsys.path.insert(0, str(_zp.Path(__file__).resolve().parent))
from zakpaths import ROOT, SCUMMVM, SCRATCH  # REPO-PATHS
import json
import pathlib
import sys

ROOM = int(sys.argv[1]) if len(sys.argv) > 1 else 2
# Optional output suffix (argv[2]): phase builds for additional rooms write
# suffixed artifacts so the legacy room's files are never clobbered.  Empty
# (the default) keeps the historical unsuffixed names.
SUFFIX = sys.argv[2] if len(sys.argv) > 2 else ""

ROOT = pathlib.Path(__file__).resolve().parent.parent
BUILD = ROOT / "build"
ROOMS = ROOT / "art" / "rooms"

W, H = 320, 200
LINE_BYTES = 80
BLOCK_STRIDE = 0x800

DIALOG = (0, 15)
ROOM_BAND = (16, 143)
VERB_BAND = (144, 199)

# Interface pens are four of the sixteen; the room's own pens 0-3 are restored
# before its band. Black background, white dialogue text, the game's verb green
# (EGA 2, 0x00aa00) and the sentence/inventory light magenta (EGA 13, 0xff55ff).
IFACE_PENS = [(0, 0, 0), (255, 255, 255), (0, 170, 0), (255, 85, 255)]


def plus_word(rgb: tuple[int, int, int]) -> int:
    r = round(rgb[0] * 15 / 255)
    g = round(rgb[1] * 15 / 255)
    b = round(rgb[2] * 15 / 255)
    return (g << 8) | (r << 4) | b


LINES_PER_BLOCK = 25          # eight blocks of 2000 bytes hold 25 lines of 80 bytes


def screen_offset(line: int, byte: int) -> int:
    """Logical line L sits in block L%8 at row L//8: the blocks interleave."""
    return (line % 8) * BLOCK_STRIDE + (line // 8) * LINE_BYTES + byte


def pack_mode0(left: int, right: int) -> int:
    """Two four-bit pixels in the CPC's interleaved bit order, not two nibbles."""
    return (((left & 1) << 7) | ((right & 1) << 6) |
            ((left & 4) << 3) | ((right & 4) << 2) |
            ((left & 2) << 2) | ((right & 2) << 1) |
            ((left & 8) >> 2) | ((right & 8) >> 3))


def room_pens() -> tuple[dict, dict]:
    """The room's own colours, from the decoded charset layers (tools/v1pic.py).

    Each distinct art colour gets its own hardware pen: mode 0 carries sixteen,
    the office uses ten, so nothing is quantized. Pen 0 is the art's black and
    pen 1 its white, so the same entries serve the text bands' background and
    ink if a room colour survives into them.

    Returns (rgb -> pen, ega index -> pen)."""
    import collections
    import sys

    sys.path.insert(0, str(ROOT / "tools"))
    from v1pic import composite_room

    res = (ROOT / "data" / "rooms" / f"room{ROOM:03d}.res").read_bytes()
    comp, _w, _h = composite_room(res)
    pal_path = (SCUMMVM / "dumps") / f"pal{ROOM:03d}.raw"
    if pal_path.exists():
        pal = pal_path.read_bytes()
    else:
        # Zak V1 DOS EGA: the engine's _currentPalette is tableEGAPalette
        # (palette.cpp:142-147) for EVERY room, entries 16..255 black
        # (scumm.cpp:253) - pal046.raw / pal058.raw are exactly this table
        # (reconstructed, STATUS.md 2026-11-19).  Rooms without a dump use
        # it directly (2026-11-20, room 50 for [fullF]).
        ega = [(0, 0, 0), (0, 0, 170), (0, 170, 0), (0, 170, 170),
               (170, 0, 0), (170, 0, 170), (170, 85, 0), (170, 170, 170),
               (85, 85, 85), (85, 85, 255), (85, 255, 85), (85, 255, 255),
               (255, 85, 85), (255, 85, 255), (255, 255, 85), (255, 255, 255)]
        pal = bytes(c for rgb in ega for c in rgb) + bytes(768 - 48)
        print(f"make_split: {pal_path.name} missing - the deterministic EGA palette")
    def rgb(i): return (pal[3 * i], pal[3 * i + 1], pal[3 * i + 2])

    hist = collections.Counter()
    for row in comp:
        hist.update(row)
    ordered = [c for c, _ in hist.most_common()]
    # black first, white second; the rest by pixel count
    ordered.sort(key=lambda c: (c != 0, c != 15))
    # STEP5B (2026-11-22): the stacked composite (every object state) can
    # cover a colour the DRAWN picture (intrinsic objects only, draw_room)
    # shows - append those after the existing order, so every room whose
    # colours were complete keeps its pens unchanged
    import mkobjinit
    tab = mkobjinit.build()
    drawn, _w2, _h2 = composite_room(res, keep=lambda oid: oid < len(tab) and tab[oid] & 0x80)
    ordered += sorted(set(c for row in drawn for c in row) - set(ordered))
    # ZOOM-COLOURS (2026-11-22): an object parked outside the room (x/y past
    # its edge) is left out of both composites, yet a script can move it in
    # (drawObject x,y - the dream's zoom pictures: the world map's blue sea
    # had no pen and drew black) - every object cell's colour-3 counts too
    from v1pic import decode_v1_gfx, ZAK_EGA_MAP
    n = res[0x14]
    extra = set()
    for i in range(n):
        im = int.from_bytes(res[28 + 2 * i:30 + 2 * i], "little")
        co = int.from_bytes(res[28 + 2 * n + 2 * i:30 + 2 * n + 2 * i], "little")
        wc, hc = res[co + 9], (res[co + 13] & 0xF8) >> 3
        if not wc or not hc:
            continue
        m = decode_v1_gfx(res, im, wc * hc * 3)
        extra.update(ZAK_EGA_MAP[b & 7] for b in m[wc * hc:2 * wc * hc])
    ordered += sorted(extra - set(ordered))
    if len(ordered) > 16:
        raise SystemExit(f"room uses {len(ordered)} colours; mode 0 carries sixteen")
    ega_to_pen = {c: i for i, c in enumerate(ordered)}
    rgb_to_pen = {rgb(c): i for i, c in enumerate(ordered)}
    # ROOM-COLOR-PENS (2026-11-27): roomOps colour (V1 Zak) replaces the
    # room's colours 1 and 2 (ScummVM drawStripV1Background: colors[1..2] =
    # _roomPalette[1..2]); the cart re-inks the pens selectors 1 and 2 use.
    # A header colour whose EGA colour is ALSO drawn by other means (a
    # cell's or an object's colour 3, colour 0, the other header colour)
    # shared that pen, and the re-ink recoloured those pixels too (the
    # office: colour 2 = C64 6 = EGA 1, 182 cells' colour 3 - the wall's blue
    # stripes went grey).  Such a header colour gets a pen of its own (same
    # ink), appended - the other pens keep their numbers.
    from v1pic import decode_room_picture
    cells = set(ZAK_EGA_MAP[b & 7] for b in decode_room_picture(res)["colormap"])
    hdr = [ZAK_EGA_MAP[res[6 + k] & 15] for k in range(3)]
    pens = list(ordered)
    hdr_pen = [ega_to_pen.get(hdr[1], 0), ega_to_pen.get(hdr[2], 0)]
    for k in (1, 2):
        if hdr[k] in cells | extra or hdr[k] == hdr[0] or hdr[k] == hdr[3 - k]:
            if len(pens) < 16:
                hdr_pen[k - 1] = len(pens)
                pens.append(hdr[k])
            else:
                print(f"make_split: room {ROOM}: no pen left for header colour {k} - shared")
    global ROOM_PENS, HDR_PENS
    ROOM_PENS = [rgb(c) for c in pens]
    HDR_PENS = hdr_pen
    return rgb_to_pen, ega_to_pen


def pack_mode1(pens: list[int]) -> int:
    """Four two-bit pixels in the hardware's interleaved bit order. Per MAME's
    amstrad_init_lookups (mode1_lookup), the displayed pen value of pixel k is
    bit(3-k)*2 + bit(7-k): the pen's high bit goes to bit 3-k, its low bit to
    bit 7-k. Packing the bits the other way round shifts every pen by one."""
    byte = 0
    for k, p in enumerate(pens):
        p &= 3
        if p & 1:
            byte |= 1 << (7 - k)
        if p & 2:
            byte |= 1 << (3 - k)
    return byte


def write_mode1_line(page: bytearray, line: int, pixels: list[int]) -> None:
    for byte in range(LINE_BYTES):
        page[screen_offset(line, byte)] = pack_mode1(pixels[byte * 4:byte * 4 + 4])


def draw_room(page: bytearray) -> None:
    """The room, from the decoded charset layers: the 640-wide art collapses
    exactly to 320 pair-columns (each pair one colour), and mode 0's 160-pixel
    band takes every second pair column. Each displayed pixel is a real art
    colour, one hardware pen per colour.

    Rooms carry 640 or 320 art pixels across (80 or 40 cells); the band's
    160 pixels sample pair columns 0, stride, 2*stride... with stride =
    width/320, so a 640-wide room samples every second pair column (the
    verified room-46 mapping) and a 320-wide room fits the band 1:1."""
    _rgb_to_pen, ega_to_pen = room_pens()
    import sys

    sys.path.insert(0, str(ROOT / "tools"))
    from v1pic import composite_room

    res = (ROOT / "data" / "rooms" / f"room{ROOM:03d}.res").read_bytes()
    # GFX-GLITCH (2026-11-21): only the objects the engine draws - state
    # has the intrinsic bit (packed bit 7 of build/obj_init.bin, the boot's
    # OBJTAB; tools/mkobjinit.py) - like the cart's obj_pass
    import mkobjinit
    tab = mkobjinit.build()
    comp, w, h = composite_room(res, keep=lambda oid: oid < len(tab) and tab[oid] & 0x80, sel_tag=True)
    height = ROOM_BAND[1] - ROOM_BAND[0] + 1
    # ROOM-COLOR-PENS: selectors 1 / 2 take the header pens (as the cart)
    pen = lambda v: HDR_PENS[-v - 1] if v < 0 else ega_to_pen[v]
    # SCROLL-ROOMS 2c (2026-11-21, owner option A): every room at full
    # detail - two screen bytes per 8-art-pixel cell (each mode-0 pixel one
    # art pixel pair) - and the band shows a 40-cell window: cells CAMERA ..
    # CAMERA+39 (camera 0 here; wider rooms scroll on the cart).  The old
    # mapping squeezed an 80-cell room into one screen (every second pair).
    if h != height or w % 8 or w < 320 or w > 960:
        raise SystemExit(f"unexpected room art geometry {w}x{h}")
    camera = 0
    for y in range(height):
        line = ROOM_BAND[0] + y
        row = comp[y]
        for byte in range(LINE_BYTES):
            x = 8 * camera + 4 * byte          # art x of the byte's left pixel
            left = pen(row[x])
            right = pen(row[x + 2])
            page[screen_offset(line, byte)] = pack_mode0(left, right)


def draw_dialogue(page: bytearray) -> None:
    """The object names the room data actually carries, in the top band.

    These come from data/rooms/room002.json, parsed out of the room's object code
    blocks - so the words on screen are the game's own, not a placeholder.
    """
    import json
    import sys

    sys.path.insert(0, "tools")
    from mkfont import build_font, draw_text

    names = []
    manifest = pathlib.Path(f"data/rooms/room{ROOM:03d}.json")
    if manifest.exists():
        for obj in json.loads(manifest.read_text())["objects"]:
            name = obj.get("name", "").rstrip("@")
            if name and name not in names:
                names.append(name)
    font = build_font()
    lines = ["  ".join(names[:6]), "  ".join(names[6:12])]
    for row, text in enumerate(lines):
        base = DIALOG[0] + row * 8   # two rows of eight fill the band exactly
        pixels = draw_text(font, text, 0, 0, 1)
        for y in range(8):
            write_mode1_line(page, base + y, pixels[y])


def draw_verbs(page: bytearray) -> None:
    """The game's own verb area, exactly as script 019 defines it and the DOS
    screenshot shows: the sentence line, three verb rows, then the inventory.

    Verb words, columns (char columns) and rows come from the new-verb records
    in data/scripts_dos/script019.bin; the inventory layout is ScummVM's
    initV2MouseOver - four slots in two columns (0-18 and 22-39), items in the
    sentence colour. Verbs green (pen 2), sentence and inventory magenta (pen 3).
    """
    import sys

    sys.path.insert(0, "tools")
    from mkfont import build_font, draw_text

    font = build_font()

    # The sentence line (row 18, the band's first row) is DYNAMIC - the Z80's
    # sentence_render owns it and starts it EMPTY (blank) in the boot path, so
    # the oracle bakes it blank.  The populated sentence ("Walk to ticket") is
    # verified separately by tools/verify_sentence2.py against mkfont.draw_text.
    # (The static "Walk to ticket" placeholder that used to live here made
    # [render] diverge from the live empty sentence line.)

    # The verb grid (rows 19-21) is DYNAMIC - the Z80's verb_render owns it from
    # the live VERBTAB (script 19's verbOps).  The boot path never populates
    # VERBTAB (script 19 is not in the boot closure [1,5,6,122]), so the oracle
    # bakes the grid blank - matching verb_render drawing nothing on an empty
    # table.  The populated grid ("Push"+"Open") is verified separately by the
    # synthetic verbOps boot (640/640 vs mkfont, commit 09e5419).
    verbs = []
    rows = {}
    for col, row, _slot, name in verbs:
        base = row * 8
        if not VERB_BAND[0] <= base <= VERB_BAND[1] - 7:
            raise SystemExit(f"verb '{name}' row {row} is outside the band")
        strip = rows.setdefault(base, [[0] * (LINE_BYTES * 4) for _ in range(8)])
        glyph = draw_text(font, name, col * 8, 0, 2)
        for y in range(8):
            for x in range(LINE_BYTES * 4):
                if glyph[y][x]:
                    strip[y][x] = 2
    for base, strip in rows.items():
        for y in range(8):
            write_mode1_line(page, base + y, strip[y])

    # Inventory: baked to the boot path's live state.  The Z80's inv_render owns
    # the four boxes from the live inventory list (find_inventory), but the boot
    # path picks up object 82 ("ticket"), so the oracle bakes that one item
    # (box 1, col 0) - matching what inv_render draws (the boot path picks up
    # object 82; the verb grid above bakes blank because VERBTAB is empty at
    # boot).  The populated inventory is verified separately by
    # tools/probe_inv.lua + verify_inv.py.
    # TEST CORRECTION (USERSTATE, 2026-11-22): baked BLANK.  The boot path
    # does own object 82, but script 1's cursorCommand 0x0600 turns the
    # interface off, and ScummVM v2 draws no inventory then (verbs.cpp:448
    # redrawV2Inventory; the port's rd_bands follows it).
    inventory = [
        (0, 22, ""), (22, 22, ""),
        (0, 23, ""), (22, 23, ""),
    ]
    for col, row, name in inventory:
        if not name:
            continue
        base = row * 8
        for y in range(8):
            write_mode1_line(page, base + y,
                             draw_text(font, name[:18], col * 8, 0, 3)[y])


def main() -> int:
    import os
    page = bytearray(16384)
    # TICKET (2026-11-22): the playable carts boot with the text bands blank
    # - nothing in the intro writes them, so the baked object names and the
    # boot test's "ticket" stayed on screen.  The test oracles keep theirs.
    blank = os.environ.get("ZAK_BLANK_TEXT") == "1"
    if not blank:
        draw_dialogue(page)
    draw_room(page)
    if not blank:
        draw_verbs(page)
    BUILD.mkdir(exist_ok=True)
    (BUILD / f"split_screen{SUFFIX}.bin").write_bytes(bytes(page))

    rgb_to_pen, _ega_to_pen = room_pens()
    room_pal = bytearray()
    for index in range(16):
        colour = ROOM_PENS[index] if index < len(ROOM_PENS) else (0, 0, 0)
        word = plus_word(colour)
        room_pal += bytes([word & 0xFF, word >> 8])
    (BUILD / f"pal_room{SUFFIX}.bin").write_bytes(bytes(room_pal))

    iface = bytearray()
    for colour in IFACE_PENS:
        word = plus_word(colour)
        iface += bytes([word & 0xFF, word >> 8])
    (BUILD / f"pal_iface{SUFFIX}.bin").write_bytes(bytes(iface))

    # Payloads for the Z80 room renderer (src/room_render.asm): the two text
    # bands in cartridge-copy order, and the EGA-index -> pen table.
    dlg = bytearray()
    for i in range(8):                       # lines 0-15 = block i, rows 0-1
        dlg += page[i * BLOCK_STRIDE:i * BLOCK_STRIDE + 2 * LINE_BYTES]
    (BUILD / f"band_dialogue{SUFFIX}.bin").write_bytes(bytes(dlg))
    verbs = bytearray()
    for i in range(8):                       # lines 144-199 = block i, rows 18-24
        verbs += page[i * BLOCK_STRIDE + 18 * LINE_BYTES:
                      i * BLOCK_STRIDE + 25 * LINE_BYTES]
    (BUILD / f"band_verbs{SUFFIX}.bin").write_bytes(bytes(verbs))

    _rgb_to_pen, ega_to_pen = room_pens()
    # + 2 (ROOM-COLOR-PENS): the pens of selectors 1 and 2 (the header
    # colours; their own pens when shared - room_pens)
    pen_for = bytes(ega_to_pen.get(ega, 0) for ega in range(16)) + bytes(HDR_PENS)
    (BUILD / f"pen_for{SUFFIX}.bin").write_bytes(pen_for)

    # Pen-bit interleave tables for the Z80 renderer: the left pixel of a
    # mode-0 byte takes pack_mode0(pen, 0), the right one pack_mode0(0, pen),
    # so byte = ltab[penL] | rtab[penR].
    (BUILD / f"ltab{SUFFIX}.bin").write_bytes(bytes(pack_mode0(p, 0) for p in range(16)))
    (BUILD / f"rtab{SUFFIX}.bin").write_bytes(bytes(pack_mode0(0, p) for p in range(16)))

    # Cartridge bank 1: the raw room resource, padded to a block.
    res = (ROOT / "data" / "rooms" / f"room{ROOM:03d}.res").read_bytes()
    (BUILD / f"bank1_res{SUFFIX}.bin").write_bytes(res)

    print(f"band dialogue {len(dlg)} bytes, band verbs {len(verbs)} bytes, "
          f"pen_for {len(pen_for)} bytes, bank1 resource {len(res)} bytes")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
