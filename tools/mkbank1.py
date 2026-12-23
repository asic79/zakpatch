#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 asic79
# SPDX-License-Identifier: GPL-3.0-or-later
"""Generate build/bank1_layout.inc, build/rooms.inc and build/bank1_merged.bin.

Bank 1 of the merged cartridge: the script bundle first (the boot copy reads it
from 0x0000), then one room resource per listed room (the renderer stages the
loaded one via the room directory).  The layout constants are baked into
src/zak.asm through the include, and the bundle/room concatenation is what
src/bank1_merged.asm includes.

The room directory (build/rooms.inc) is what makes the cartridge multi-room:
room number -> slot, and per-slot the cart offset/length of the resource plus
the per-room render artifacts.  Room 46 keeps the legacy unsuffixed artifact
files (pal_room.bin, pen_for.bin, band_dialogue.bin - the reference room, and
the names every existing consumer reads); every additional room N reads the
suffixed set written by `make_split.py N _N`.
"""
import pathlib
import struct
import sys

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from bundle_ids import ENTRY_IDS, EXIT_IDS   # the one id table (2026-11-20)
from roomblobs import roomdata_blobs, objdir_inplace   # GATE B step 3b; STEP5A
import json
import mkobjinit                               # OBJ-775: build/obj_init.bin
import zxpack                                  # CART-COMPRESS: the room packer
from v1pic import decode_v1_gfx                # MASK-PRE: the object mask planes

ROOT = pathlib.Path(__file__).resolve().parent.parent
(ROOT / "build" / "obj_init.bin").write_bytes(mkobjinit.build())   # every zak.asm build runs mkbank1
# SPLIT1-IRQ H2 (2026-11-21): the cart's boot state without the object
# owner/state records (tags 3/4) - the boot skips them since OBJ-775 (OBJTAB
# comes from obj_init), so they were 1.5 KB of dead bank-0 ROM.  The full
# boot_state.bin stays for v1ref and mkobjinit's cross-check.
_bs = (ROOT / "build" / "boot_state.bin").read_bytes()
_out, _i = bytearray(), 0
while _bs[_i] != 0xFF:
    if _bs[_i] in (1, 2):
        _out += _bs[_i:_i + 4]
    _i += 4
(ROOT / "build" / "boot_state_cart.bin").write_bytes(bytes(_out) + b"\xff")

# "nores" (2026-11-20, the [playGame] harness): leave the room RESOURCES
# out of bank 1.  Only the RENDER_EN=1 renderer reads them (roomrec's
# ROOM_OFF); a harness reads the bundle's room-data blobs instead, and rooms
# 46/58/1/2 do not fit next to the game's bundle in one 16 KB bank.
NORES = "nores" in sys.argv[1:]
# GATE B step 4 (HARNESS-SPAGES): the multi-page script layout is OPT-IN -
# only the full cart (RENDER_EN=1) reads it; harness builds without `nores`
# (play, playF) keep the single-bank bundle their bundle_find reads
SPAGES_ON = "spages" in sys.argv[1:]
rooms = [int(a) for a in sys.argv[1:] if a not in ("nores", "spages")] or [46]
bundle = (ROOT / "build" / "script_bundle.bin").read_bytes()

# artifact-file suffix per room: room 46 is the legacy reference room.
# PAGE0-SPACE (2026-12-19, SAVELOAD-BLANK): its set moves to the art bank
# as every other room's (labels band_dlg_46 / pen_for_46 / pal_room_46) -
# its files keep their unsuffixed names (FILE_SFX); cart page 0 loses
# zak.asm's band_dlg copy (1,280 B)
SUFFIXES = {}
FILE_SFX = {46: ""}

# 2026-11-20 (FULLCART-SCRIPT-STORAGE step 1): bank 1 starts with a 0x40-byte
# reserved block - the full cart's IM1 vector stub (`jp split_handler` at
# 0x0038, written by extract_bank5.py once bank 0's symbols exist) must be
# there whenever bank 1 is paged in at 0x0000 - and the bundle follows it.
BUNDLE_OFF = 0x40
inc = f"BUNDLE_LEN equ {len(bundle)}\nBUNDLE_OFF equ {BUNDLE_OFF}\n"
image = bytearray(BUNDLE_OFF) + bytearray(bundle)
offset = BUNDLE_OFF + len(bundle)
records = []
# 2026-11-20 (ROOM-RES-BANK): unless `nores`, the room resources (read only
# by the full cart's renderer, staged into RAM bank 4) live in their OWN
# cart ROM banks - 6, then 7 (first fit) - so bank 1 holds the bundle and
# the schedule only (the [playGame] bundle alone is 15.6 KB).  ROOMn_OFF is
# the offset within that bank; roomresb names the bank per slot.  RMR2
# reaches cart banks 0..7 only: 6 and 7 are the last two.
RES_BANKS = [6, 7]          # still written (empty stub heads), for the builds'
                            # positional mkcpr lists - free for scripts (step 4)
# GATE B step 3a (2026-11-21, owner: option 1): the room resources live in
# cart PAGES 16-31, read through the upper-ROM window at 0xC000 (select
# 0x80 + page at 0xDFxx).  A room never crosses a page; ROOMn_OFF is the
# offset within its page; roomresb names the page per slot.  The window is
# never at 0x0000, so these pages need no IM1 stub head.
RES_PAGES = list(range(16, 31))   # ACTOR-SYS: page 31 = the actor page
page_images = {pg: bytearray() for pg in RES_PAGES}
roomwin = {}            # room -> its page layout (build/roomwin.json, the comparators)
# NO-DMA-INT (2026-11-21): renders run with interrupts on, so any bank paged
# in at 0x0000 then needs the IM1 stub at 0x0038 - the resource banks (and
# the art bank below) start with bank 1's reserved 0x40-byte head
# (extract_bank5.py writes `jp split_handler` into it)
STUB_HEAD = 0x40
res_images = {b: bytearray(STUB_HEAD) for b in RES_BANKS}
res_bank_of = {}
OBJMAX = 35         # src/zak.asm's live object table (OBJXY/OBJID) capacity
pending = {}            # CART-COMPRESS: room -> its resource (placed after the loop)
RES_ADDR = 0x4000       # src/zak.asm RES (asserted there, room_unpack)


def room_segments(res):
    """CART-COMPRESS: the resource's parts read IN PLACE through the window
    (never from RES): each OBCD, the ENCD and EXCD (mkbundle's split: up to
    the other one or the end), and the boxes (BOXDATA[1:] holds the same
    bytes).  -> [(kind, res_off, len)], in resource order, disjoint."""
    n = res[0x14]
    segs = {}
    for i in range(n):
        off = res[28 + 2 * n + 2 * i] | res[29 + 2 * n + 2 * i] << 8
        segs[off] = ("obcd", off, res[off] | res[off + 1] << 8)
    encd = res[0x1A] | res[0x1B] << 8
    excd = res[0x18] | res[0x19] << 8
    if encd:
        segs[encd] = ("encd", encd, (excd if excd > encd else len(res)) - encd)
    if excd:
        segs[excd] = ("excd", excd, (encd if encd > excd else len(res)) - excd)
    bo = res[0x15]
    cnt = res[bo]
    segs[bo] = ("box", bo, 1 + 8 * cnt + cnt * (cnt + 1))
    out = [segs[k] for k in sorted(segs)]
    for a, b in zip(out, out[1:]):
        if a[1] + a[2] > b[1]:
            raise SystemExit(f"room segments overlap: {a} {b}")
    if out and out[-1][1] + out[-1][2] > len(res):
        raise SystemExit(f"room segment past the resource: {out[-1]}")
    return out


def room_chunk(room, res, base):
    """CART-COMPRESS (HYPOTHESES CART-COMPRESS H1): the chunk placed at page
    offset `base`, -> (bytes, ROOM_OFF, roomwin record).
      [raw: the in-place parts (OBCDs, ENCD, EXCD)][BOXDATA][object dir]
      [8-byte header][packed resource][copy list]
    ROOM_OFF = the packed stream (the header just before it, as before).
    The packed stream is the resource with the in-place parts zeroed
    (tools/zxpack.py); the loader unpacks it into RES and then copies the
    parts in from the window -
    [count][RES address(2) len(2) window(2)] - so RES is the resource
    byte for byte.  The header's window addresses
    (OBJDATA, BOXDATA, ENCD, EXCD) and the directory point at the raw
    copies."""
    segs = room_segments(res)
    box, _obj = roomdata_blobs(res)
    raw = bytearray()
    where = {}                              # res_off -> window offset (page)
    for kind, off, ln in segs:
        if kind == "box":
            continue
        where[off] = base + len(raw)
        raw += res[off:off + ln]
    box_at = base + len(raw)
    where[[o for k, o, _l in segs if k == "box"][0]] = box_at + 1
    n = res[0x14]
    dir_at = box_at + len(box)
    objdir = bytearray([n])
    for i in range(n):
        off = res[28 + 2 * n + 2 * i] | res[29 + 2 * n + 2 * i] << 8
        oid = res[off + 4] | res[off + 5] << 8
        size = res[off] | res[off + 1] << 8
        objdir += struct.pack("<BBHH", oid & 0xFF, oid >> 8,
                              (where[off] - dir_at) & 0xFFFF, size)
    zeroed = bytearray(res)
    for _k, off, ln in segs:
        zeroed[off:off + ln] = bytes(ln)
    packed = zxpack.encode(bytes(zeroed))
    copy = bytearray([len(segs)])
    for _k, off, ln in segs:              # [RES address][len][window]
        copy += struct.pack("<HHH", RES_ADDR + off, ln, 0xC000 + where[off])
    # the loader's result, simulated: RES must be the resource exactly
    sim = bytearray(zxpack.decode(packed))
    chunk_pre = bytes(raw) + box + bytes(objdir)
    for _k, off, ln in segs:
        w = where[off] - base
        sim[off:off + ln] = chunk_pre[w:w + ln]
    if bytes(sim) != res:
        raise SystemExit(f"room {room}: the packed chunk does not rebuild the resource")
    encd = res[0x1A] | res[0x1B] << 8
    excd = res[0x18] | res[0x19] << 8
    # SPEED-PLAN step 1 (MASK-PRE, 2026-11-26): each object's mask plane
    # (its image's third plane) pre-decoded, column-major (hc bytes a column)
    # - om_stub copies it instead of decoding the image.  [n x window
    # address (0 = none)] then the planes; the header's word at ROOM_OFF-10
    # points at the table.
    # OM-SIG H3 (2026-12-09): [n class bytes] before the table (its address
    # minus n): class[i] = 0xFF without a plane, else the first record j <= i
    # with the same col, row, wc, hc and plane bytes and no record between
    # them whose plane overlaps that rectangle with other bytes (om_stub
    # copies planes over each other) - sg_stub's map bit for record i.
    cls_at = dir_at + len(objdir)
    mt_at = cls_at + n
    planes = bytearray()
    mtab = bytearray()
    keys = []
    for i in range(n):
        co = res[28 + 2 * n + 2 * i] | res[29 + 2 * n + 2 * i] << 8
        rec = res[co:co + 14]
        wc = rec[9] if len(rec) == 14 else 0
        hc = (rec[13] & 0xF8) >> 3 if len(rec) == 14 else 0
        if not wc or not hc:
            mtab += b"\0\0"
            keys.append(None)
            continue
        img = res[28 + 2 * i] | res[29 + 2 * i] << 8
        pl = wc * hc
        plane = decode_v1_gfx(res, img, 3 * pl)[2 * pl:3 * pl]
        mtab += struct.pack("<H", 0xC000 + mt_at + 2 * n + len(planes))
        cm = bytes(plane[y * wc + x] for x in range(wc) for y in range(hc))
        planes += cm
        keys.append((rec[7], rec[8] & 0x7F, wc, hc, cm))
    def _over(a, b):
        return (a[0] < b[0] + b[2] and b[0] < a[0] + a[2]
                and a[1] < b[1] + b[3] and b[1] < a[1] + a[3])
    cls = bytearray()
    for i, k in enumerate(keys):
        c = i
        if k is not None:
            for j in range(i - 1, -1, -1):
                if keys[j] == k:
                    c = cls[j]
                    break
                if keys[j] is not None and _over(keys[j], k):
                    break                   # another plane over it in between
        cls.append(0xFF if k is None else c)
    # SG-LIST (2026-12-11, K2a): the plane records' (class, object id) for
    # sg_stub - [m x (class, id lo, id hi)][m], record order, just before
    # the header (m at ROOM_OFF - 11); m = 0xFF past 128 records (sg_stub
    # then always rebuilds, as before)
    plist = bytearray()
    if n > 128:
        plist.append(0xFF)
    else:
        for i in range(n):
            if cls[i] != 0xFF:
                co = res[28 + 2 * n + 2 * i] | res[29 + 2 * n + 2 * i] << 8
                plist += bytes([cls[i], res[co + 4], res[co + 5]])
        plist.append(len(plist) // 3)
    # RRO-LIST (2026-12-12): every record's static draw-check bytes for
    # obj_pass's ol_chk (src/zak.asm, page 0) - [n x (id lo, id hi, parent |
    # parent-state << 7)], record order, just below the plane list: record
    # i at ROOM_OFF - 11 - 3m - 3(n - i) (m = the plane count, 0 for 0xFF).
    # The staged record's run-time patches (dm_stub, op_stub) write only +7
    # and +8's low bits, so these stay the resource's own.
    rlist = bytearray()
    for i in range(n):
        co = res[28 + 2 * n + 2 * i] | res[29 + 2 * n + 2 * i] << 8
        par = res[co + 10]
        if par > n or par > 0x7F:
            raise SystemExit(f"room {room}: record {i} parent {par} (n {n}) - RRO-LIST")
        rlist += bytes([res[co + 4], res[co + 5], par | (res[co + 8] & 0x80)])
    masks = bytes(cls) + bytes(mtab) + bytes(planes) + bytes(rlist) + bytes(plist)
    hdr_at = cls_at + len(masks) + 2
    roff = hdr_at + 8
    header = struct.pack("<HHHHH", 0xC000 + mt_at, 0xC000 + dir_at, 0xC000 + box_at,
                         0xC000 + where[encd] if encd else 0,
                         0xC000 + where[excd] if excd else 0)
    rec = {"page": None, "res": roff, "len": len(res), "packed": len(packed),
           "box": box_at, "obj": dir_at,
           "encd": where[encd] if encd else 0, "excd": where[excd] if excd else 0,
           "segs": [[where[off], off, ln, k] for k, off, ln in segs if k != "box"]}
    rec["masks"] = [cls_at, len(masks)]
    return chunk_pre + masks + header + packed + bytes(copy), roff, rec


for room in rooms:
    res = (ROOT / f"data/rooms/room{room:03d}.res").read_bytes()
    # NAME-PAD (2026-11-23): an object name's '@' padding (room reserved for
    # setObjectName renames, which this port does not model) -> NUL.  The
    # engine prints no '@' and counts none (charset.cpp printChar, verbs.cpp);
    # the names here are display-only, every offset stays the same.
    _rb = bytearray(res)
    for _i in range(_rb[0x14]):
        _p = (_rb[28 + 2 * _rb[0x14] + 2 * _i] | _rb[29 + 2 * _rb[0x14] + 2 * _i] << 8) + 15
        while _rb[_p]:
            _p += 2                   # the verb table
        _p += 1
        while _rb[_p]:
            if _rb[_p] == 0x40:
                _rb[_p] = 0
            _p += 1
    res = bytes(_rb)
    if res[0x14] > OBJMAX:
        raise SystemExit(f"room {room}: {res[0x14]} objects > OBJMAX {OBJMAX}")
    # FULLF-DIV10384 (2026-11-20): every drawn object decodes into OBJ_TMP
    # (src/zak.asm, 4 KB in RAM bank 4, 3*wc*hc bytes, no runtime bound) -
    # the old 384-byte buffer was overrun by room 58's title (594 B).
    # PERF-DEC (2026-12-07): OBJ_TMP_MAX 0x7F6 (the decode cache's tags take
    # bank 4's last 10 bytes)
    _n = res[0x14]
    for _i in range(_n):
        _co = res[28 + 2 * _n + 2 * _i] | res[29 + 2 * _n + 2 * _i] << 8
        _r = res[_co:_co + 14]
        if len(_r) == 14 and _r[7] < 80 and (_r[8] & 0x7F) < 16 and _r[9] \
                and (_r[13] & 0xF8) >> 3:
            _sz = 3 * _r[9] * ((_r[13] & 0xF8) >> 3)
            if _sz > 0x7F6:
                raise SystemExit(f"room {room} object {_i}: decodes to {_sz} B"
                                 " > OBJ_TMP_MAX 2038")
    # ACTOR-MASK (2026-11-22): the mask characters' decoded length must fit
    # MASKCHR (0x380 B in RAM bank 4); render_room decodes [len - 8] bytes
    _mp = res[0x12] | res[0x13] << 8
    _ml = (res[_mp] | res[_mp + 1] << 8) - 8
    if not 0 < _ml <= 0x380:
        raise SystemExit(f"room {room}: mask characters {_ml} B outside 1..0x380")
    if NORES:
        res = b""                 # the labels stay (roomrec's defw resolve)
    rlen = len(res)
    if rlen > 0x1E00:   # SCROLL-ROOMS 2b: PICMAP lives at RES + 0x1E00 (bank 4)
        raise SystemExit(f"room {room}: resource {rlen} B > 0x1E00 (the staging limit)")
    if NORES:
        roff = offset
        inc += f"ROOM{room}_OFF equ {roff}\nROOM{room}_LEN equ {rlen}\n"
        records.append((room, roff, rlen))
    else:
        # CART-COMPRESS (2026-11-26): the room's chunk, placed after the loop
        # (room_chunk below; first fit decreasing over the room pages).
        pending[room] = res
        records.append((room, None, rlen))
        res = b""                 # not in bank 1
    image += res
    offset += len(res)
# CART-COMPRESS (2026-11-26): place the room chunks - first fit decreasing
# over the room pages, so the free space gathers in the last pages (the
# chunk's window addresses depend on its offset: built at its place).
if pending:
    sizes = {r: len(room_chunk(r, pending[r], 0)[0]) for r in pending}
    for r in sorted(pending, key=lambda r: (-sizes[r], r)):
        fit = [pg for pg in RES_PAGES if len(page_images[pg]) + sizes[r] <= 16384]
        if not fit:
            raise SystemExit(f"room {r}: {sizes[r]} B fits no room page 16-30")
        b = fit[0]
        data, roff, rec = room_chunk(r, pending[r], len(page_images[b]))
        assert len(data) == sizes[r]
        page_images[b] += data
        rec["page"] = b
        roomwin[r] = rec
        res_bank_of[r] = b
    records = [(r, roomwin[r]["res"] if o is None else o, l) for r, o, l in records]
    for r, o, l in records:
        if r in pending:
            inc += f"ROOM{r}_OFF equ {o}\nROOM{r}_LEN equ {l}\n"
# the writes move to the end of main(): the input schedule (Stage F) appends
# to the image before bank1_merged.bin is written

# ---- bank-0 room directory: room -> slot, per-slot record -------------------
# record: ROOM_OFF, ROOM_LEN, dialogue band, pen_for table, room palette
# (u16 ROM addresses of the bank-0 tables), entry-script bundle id (byte).
dirs = [f"ROOMDIR_N equ {len(records)}\nroomdir:\n"]
art = []
ART_BANK_NO = 5                 # cart ROM bank 5 (not the RAM banks 6/7)
art_image = bytearray(STUB_HEAD)   # NO-DMA-INT: the IM1 stub head
art_bank_of = {}                # slot -> the art bank (0 = room 46's bank-0 set)
art_seen = {}                   # STEP5C: artifact bytes -> art-bank offset
for slot, (room, _off, _len) in enumerate(records):
    dirs.append(f"        defb {room}, {slot}\n")
dirs.append("roomrec:\n")
for slot, (room, off, length) in enumerate(records):
    sfx = SUFFIXES.get(room, f"_{room}")
    encd_id = ENTRY_IDS.get(room, 0)
    dirs.append(
        f"        defw ROOM{room}_OFF, ROOM{room}_LEN\n"
        f"        defw band_dlg{sfx}, pen_for{sfx}, pal_room{sfx}\n"
        f"        defb {encd_id}\n")
    if sfx:
        # room 46's tables are the legacy labels zak.asm defines itself;
        # every additional room carries its own suffixed set here.  The
        # LABELS exist in both layouts (the RAM directory record's defw
        # must resolve), but the BYTES only assemble under RENDER_EN=1:
        # the harness never renders, and the per-room artifacts would
        # push bank 0 past its 16K limit (the playF three-room build).
        # 2026-11-20 (ROOM-ART-BANK): the bytes live in the ART BANK (cart
        # bank ART_BANK_NO, build/bank5m.bin), not bank 0; the labels become
        # equates = their window addresses when the art bank is paged in at
        # 0x0000 (the renderer and the split interrupt page it, roomart).
        base = len(art_image)
        for name, fname, size in (("band_dlg", "band_dialogue", 1280),
                                  ("pen_for", "pen_for", 18),   # + the 2 header pens (ROOM-COLOR-PENS)
                                  ("pal_room", "pal_room", 32)):
            f = ROOT / "build" / f"{fname}{FILE_SFX.get(room, sfx)}.bin"
            data = f.read_bytes() if f.exists() else b""
            if not data:
                print(f"art bank: {f.name} missing - zero-filled (no render)")
            if len(data) not in (0, size):
                raise SystemExit(f"{f.name}: {len(data)} bytes, want {size}")
            data = data.ljust(size, b"\0")
            # STEP5C (ART-DEDUP, 2026-11-22): identical bytes are stored
            # once (the playable carts' blank dialogue bands)
            if data in art_seen:
                art.append(f"{name}{sfx} equ 0x{art_seen[data]:04X}\n")
                continue
            art_seen[data] = len(art_image)
            art.append(f"{name}{sfx} equ 0x{len(art_image):04X}\n")
            art_image += data
        art_bank_of[slot] = ART_BANK_NO
# FONT-OUT (2026-12-22, owner): the game's 8x8 font (build/font8.bin, 96
# glyphs, 768 B; read only by draw_text, which pages this bank in around a
# glyph) moves from cart page 0 to the art bank - page 0's room for the
# flashlight's off-screen staging (DARK-B-GLITCH-2)
_f8 = (ROOT / "build" / "font8.bin").read_bytes()
if len(_f8) != 768:
    raise SystemExit(f"font8.bin: {len(_f8)} bytes, want 768")
art.append(f"font8 equ 0x{len(art_image):04X}\nFONT_PAGE equ {ART_BANK_NO}\n")
art_image += _f8
# rooms_dir.inc = the DIRECTORY TABLES ONLY.  These are read at runtime by
# room_lookup/entry_id_of/data_ptrs - they must live in the RELOCATED RAM
# block (included inside main), because the Stage F harness leaves cartridge
# bank 1 selected at 0x0000 for the whole run and any bank-0 ROM read after
# the switch returns bundle bytes instead (the fault the 2026-11-17 [staged]
# divergence exposed).
(ROOT / "build" / "rooms_dir.inc").write_text(
    "; per-room directory, generated by tools/mkbank1.py - included inside\n"
    "; the relocated main block (RAM), never from bank-0 ROM\n"
    + "".join(dirs))
# rooms_art.inc = the renderer's per-room artifacts (bank-0 ROM, read only
# by the renderer, which switches banks itself)
(ROOT / "build" / "rooms_art.inc").write_text(
    "; per-room renderer artifacts, generated by tools/mkbank1.py: window\n"
    "; addresses in the ART BANK (cart bank 5, build/bank5m.bin) - read by\n"
    "; the renderer and the split interrupt with that bank paged in\n"
    + "".join(art))
# PAGE0-ROOM (2026-11-24): the verb band bitmap (4,480 B, the same for every
# room) moves from cart page 0 to the art bank at BAND_VERBS_B5 - the
# room loader copies it with the art bank paged in at 0x0000 (src/zak.asm;
# every rendering build since CART-COMPRESS, 2026-11-26).
BAND_VERBS_B5 = 0x2C00
_bv = ROOT / "build" / "band_verbs.bin"
if _bv.exists():
    if len(art_image) > BAND_VERBS_B5:
        raise SystemExit(f"art bank: {len(art_image)} B reach the verb band at 0x{BAND_VERBS_B5:04X}")
    art_image += bytes(BAND_VERBS_B5 - len(art_image))
    art_image += _bv.read_bytes()
if len(art_image) > 16384:
    raise SystemExit(f"art bank: {len(art_image)} bytes do not fit 16 KB")
(ROOT / "build" / "bank5m.bin").write_bytes(bytes(art_image) or b"\0")
with (ROOT / "build" / "rooms_dir.inc").open("a") as f:
    f.write("; per-slot art bank (cart bank of the band/pen_for/palette; 0 =\n"
            "; room 46's set in bank 0) - the renderer's ART_BANK\n")
    f.write("roomart:\n" + "".join(f"        defb {art_bank_of.get(k, 0)}\n"
                                    for k in range(len(records))))
for b in RES_BANKS:                     # ROOM-RES-BANK: always written, so
    (ROOT / "build" / f"bank{b}m.bin").write_bytes(bytes(res_images[b]) or b"\0")
with (ROOT / "build" / "rooms_dir.inc").open("a") as f:
    f.write("; per-slot room-resource cart PAGE, 16-31, read through the\n"
            "; upper-ROM window (GATE B; 1 = a nores harness layout)\n")
    f.write("roomresb:\n" + "".join(
        f"        defb {res_bank_of.get(room, 1)}\n" for room, _o, _l in records))
used = [pg for pg in RES_PAGES if page_images[pg]]
for pg in used:
    (ROOT / "build" / f"respage_{pg}.bin").write_bytes(bytes(page_images[pg]))
# the comparators' map of the window (tools/roomwin.py)
(ROOT / "build" / "roomwin.json").write_text(json.dumps(
    {str(r): h for r, h in roomwin.items()}, indent=1) + "\n")
# the builds append these to their mkcpr lists ("N:path" = block N)
(ROOT / "build" / "respages.args").write_text(
    " ".join(f"{pg}:build/respage_{pg}.bin" for pg in used) + "\n")
print("room pages: " + ", ".join(f"{pg}: {len(page_images[pg])} B" for pg in used)
      + " (" + ", ".join(f"room {r} -> {res_bank_of[r]}" for r in res_bank_of) + ")")
print(f"art bank: {len(art_image)} bytes "
      f"({sum(1 for v in art_bank_of.values() if v)} rooms)")
# ---- Stage D room-data table: per slot, the bundle FILE offsets of the
# room's OBJDATA and BOXDATA blobs (mkbundle roomdata ids 210+2k / 211+2k).
# The harness layout resolves them to bundle-window addresses at loadRoom.
bundle_dir = bundle
ndir = bundle_dir[1]
offsets_by_id = {}
for j in range(ndir):
    sid, off, ln = struct.unpack("<BHH", bundle_dir[2 + 5 * j:7 + 5 * j])
    offsets_by_id[sid] = off
roomdata = ["ROOMDATA_TAB:\n"]
for slot, (room, _off, _len) in enumerate(records):
    k = rooms.index(room) if room in rooms else None
    if k is not None and (210 + 2 * k) in offsets_by_id:
        roomdata.append(f"        defw {offsets_by_id[211 + 2 * k]},"
                        f" {offsets_by_id[210 + 2 * k]}\n")
    else:
        roomdata.append("        defw 0, 0\n")
with (ROOT / "build" / "rooms_dir.inc").open("a") as f:
    f.write("; Stage D: per-slot [OBJDATA file offset, BOXDATA file offset]\n")
    f.writelines(roomdata)
# ---- per-slot exit-script bundle id (0 = the room has no EXCD), read by
# run_exit for the OLD room at loadRoom (2026-11-20).  A separate table so
# the 11-byte roomrec records keep their layout.
roomexit = ["roomexit:\n"]
for slot, (room, _off, _len) in enumerate(records):
    xid = EXIT_IDS.get(room, 0)
    roomexit.append(f"        defb {xid if xid in offsets_by_id else 0}\n")
with (ROOT / "build" / "rooms_dir.inc").open("a") as f:
    f.write("; per-slot exit-script bundle id (0 = none)\n")
    f.writelines(roomexit)
# ---- the baked input schedule (Stage F): appended to bank 1 after the
# rooms; the boot copies it into SCHED_T (RAM).  8-byte entries
# [pass(2) kind(1) a(2) b(2) spare(1)], terminated by a 0xFFFF pass.  When
# no schedule exists (every build but the playF cart) the table is the bare
# terminator, so apply_schedule exits immediately.
sched_file = ROOT / "build" / "input_sched.bin"
if sched_file.exists():
    sched = sched_file.read_bytes()
else:
    # SCHED-WRAP (2026-12-02): a FULL 8-byte terminator entry, as mksched.py
    # bakes - apply_schedule tests the KIND byte (+2).  The bare b"\xff\xff"
    # let the next bytes (script data) read as entry 0's kind: at TICKS
    # 0xFFFF its pass matched and F5 (a = 5) fired, then SCHED_I walked the
    # script bytes as keys / clicks after the pass counter wrapped.
    sched = b"\xff" * 8
if not SPAGES_ON:
    sched_off = len(image)
    image += sched
    (ROOT / "build" / "scriptpages.json").unlink(missing_ok=True)   # one bank
else:
    # GATE B step 4 (2026-11-21): the full cart's global scripts across cart
    # pages 1/2/3/6/7 (RMR2 at 0x0000; page 5 is the art bank).  Every page:
    # the 0x40 IM1 head (extract_bank5 writes the stub at 0x38; the page's
    # end word at 0x3E - dispatch_one's bound), then at SBASE the SAME
    # directory [boot][count][id page off(2) len(2)] x count (bundle_find
    # works in any mapped page) and the input schedule (SCHED_OFF is the
    # same everywhere), then the page's scripts, first fit in id order.
    # The room-local entries (ENCD/EXCD, roomdata) are left out: since step
    # 3b they live in the room pages.
    SPAGES = [1, 2, 3, 6, 7]
    roomlocal = set(ENTRY_IDS.values()) | set(EXIT_IDS.values()) | set(range(210, 240))
    ents = [struct.unpack("<BHH", bundle[2 + 5 * j:7 + 5 * j]) for j in range(bundle[1])]
    keep = [(sid, off, ln) for sid, off, ln in ents if sid not in roomlocal]
    sched_off = BUNDLE_OFF + 2 + 6 * len(keep)
    fill = {p: sched_off + len(sched) for p in SPAGES}
    placed = {}
    # SAVE-MSG (2026-12-20): a page that carries a pre-rendered effect past
    # its scripts (mkmusbanks FAR_FX: page 6 at 0x1FD8) ends there - the
    # first fit filled page 6 to 16 KB and mkmusbanks stopped the build
    from mkmusbanks import FAR_FX
    plim = {p: 16384 for p in SPAGES}
    plim[1] = 0x3FF0
    for _fp, _fo, _fn in FAR_FX.values():
        if _fp in plim:
            plim[_fp] = min(plim[_fp], _fo)
    for sid, off, ln in keep:
        # ROOM-SWEEP (2026-11-22): page 1 must end by 0x3FF0 (zak.asm's
        # `assert SBASE + BUNDLE_LEN <= 0x3FF0`); the others by 16 KB
        fit = [p for p in SPAGES if fill[p] + ln <= plim[p]]
        if not fit:
            raise SystemExit(f"script {sid} ({ln} B) fits no script page {SPAGES}")
        p = fit[0]
        placed[sid] = (p, fill[p] - BUNDLE_OFF, ln, off)
        fill[p] += ln
    directory = bytes([bundle[0], len(keep)]) + b"".join(
        struct.pack("<BBHH", sid, p, poff, ln) for sid, (p, poff, ln, _b) in placed.items())
    pages = {}
    for p in SPAGES:
        img = bytearray(16384)
        struct.pack_into("<H", img, 0x3E, fill[p])           # the page's end
        img[BUNDLE_OFF:BUNDLE_OFF + len(directory)] = directory
        img[sched_off:sched_off + len(sched)] = sched
        for sid, (pp, poff, ln, boff) in placed.items():
            if pp == p:
                img[BUNDLE_OFF + poff:BUNDLE_OFF + poff + ln] = bundle[boff:boff + ln]
        pages[p] = img[:fill[p]]
    image = pages[1]
    for p, name in ((2, "bank2s"), (3, "bank3s"), (6, "bank6m"), (7, "bank7m")):
        (ROOT / "build" / f"{name}.bin").write_bytes(bytes(pages[p]))
    (ROOT / "build" / "scriptpages.json").write_text(json.dumps(
        {"sbase": BUNDLE_OFF,
         "scripts": {str(s): list(v) for s, v in placed.items()}}, indent=1) + "\n")
    inc = inc.replace(f"BUNDLE_LEN equ {len(bundle)}\n",
                      f"BUNDLE_LEN equ {fill[1] - BUNDLE_OFF}\n")
    print("script pages: " + ", ".join(f"{p}: {fill[p]} B" for p in SPAGES)
          + f" ({len(keep)} scripts, {len(ents) - len(keep)} room-local left out)")
inc += f"SCHED_OFF equ {sched_off}\nSCHED_LEN equ {len(sched)}\n"
if len(image) > 16384:
    raise SystemExit(f"bank1: {len(image)} bytes do not fit the 16 KB bank")
(ROOT / "build" / "bank1_layout.inc").write_text(inc)
(ROOT / "build" / "bank1_merged.bin").write_bytes(bytes(image))
print(f"bank1: bundle {len(bundle)} + rooms "
      + ", ".join(f"{r}({l}B)" for r, _o, l in records)
      + f" + sched({len(sched)}B) = {len(image)} bytes")
