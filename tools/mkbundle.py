#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 asic79
# SPDX-License-Identifier: GPL-3.0-or-later
import os as _zos; _ZR = _zos.path.dirname(_zos.path.dirname(_zos.path.abspath(__file__)))  # CHECK-LANES: the repo root, not a fixed path
"""Pack the available scripts into the bundle the interpreter reads from bank 1.

    +0  byte   script to start at boot
    +1  byte   how many scripts
    +2  5 each id, offset (u16, from 0xC000), length (u16)
    ..  the bytecode, concatenated

argv[1] (optional): the room whose ENCD ships as the entry script - 46 (the
default, bundle id 200, the boot verification's room) or 58 (bundle id 201,
the room-58 load verification).  argv[2] (optional): the closure file
(default build/boot_closure.json).  argv[3] (optional): the literal word
"roomdata" - pack the walk-box and object-code data of each listed room as
extra bundle entries (the Stage D harness reads them at script time:
BOXDATA = [width][count][count x 8 records][matrix], OBJDATA = [count]
[count x 6-byte dir][OBCD blobs], ids 210+2k / 211+2k for the k-th room).
argv[4] (optional): comma-separated extra rooms to cover (default none).
"""
import json
import pathlib
import struct

# the room this build's entry script belongs to, and its bundle id
import sys as _sys
_sys.path.insert(0, _ZR + "/tools")
from bundle_ids import ENTRY_IDS, EXIT_IDS   # the one id table (2026-11-20)
# the rooms' exit scripts (EXCD, the engine's kScriptNumEXCD = 10001): bare
# bytecode like the ENCD, shipped only when the room has one (2026-11-20)
argv = __import__("sys").argv
ROOM = int(argv[1]) if len(argv) > 1 else 46
CLOSURE = (argv[2] if len(argv) > 2
           else _ZR + "/build/boot_closure.json")
ROOMDATA = len(argv) > 3 and argv[3] == "roomdata"
EXTRA = [int(r) for r in argv[4].split(",")] if len(argv) > 4 else []

OPS = json.loads(pathlib.Path(_ZR + "/data/v2_opcodes.json").read_text())
# operand sizes the Z80's default (length-table) path consumes; the specials
# (setVarRange, verbOps, print, the manually fetching handlers) are handled by
# the interpreter's own code and get a 0 here, which marks them unsized there.
SPECIAL = {0x26, 0xFA, 0x14, 0x48, 0x28, 0x6F, 0x5F, 0xFF, 0x00, 0xA0, 0x13}

def opcode_length(op: int, entry: dict) -> int:
    if op in SPECIAL or entry.get("dynamic"):
        return 0
    n = 1
    for kind in entry["operands"] or []:
        n += 2 if "word" in kind else 1
    if entry.get("jumps"):
        n += 2
    return n

src = pathlib.Path(_ZR + "/data/scripts_dos")
scripts = {int(f.stem[6:]): f.read_bytes() for f in sorted(src.glob("script*.bin"))}
# SAVE-NOSLOT (owner, 2026-12-19): the save screen (script 7) saves / loads
# as soon as "Save this game" / "Load a saved game" is pressed - no Game A-J
# slot list (the PicoGX and the disk keep ONE save; every slot was the same).
# At 85, right after the Continue test, the slot list's set-up is replaced by
# "v118 = 0; jump to 294" - the slot click's tail (the click sound, then the
# save 0x80 + v118 / load 0x40 + v118 branches at 300 / 345).  Each patch is
# checked against the original bytes, so a changed data file stops the build.
SCRIPT_PATCHES = {
    7: [(85, "9a09ea9a1bea9a",                  # v9 = 0; v27 = 0; (v8 = ...)
             "1a760000" "18ca00")],            # v118 = 0; jumpRelative +202 -> 294
}
# Only the playable carts (build_playable.sh: world / e2e / game - it alone
# exports ZAK_BLANK_TEXT=1): the trace carts ([fullF], [playF]) replay the
# ORIGINAL game's recorded save screen and keep the original bytes.
if _zos.environ.get("ZAK_BLANK_TEXT") != "1":
    SCRIPT_PATCHES = {}
for _sid, _pl in SCRIPT_PATCHES.items():
    _b = bytearray(scripts[_sid])
    for _at, _old, _new in _pl:
        _old, _new = bytes.fromhex(_old), bytes.fromhex(_new)
        if len(_old) != len(_new) or bytes(_b[_at:_at + len(_old)]) != _old:
            raise SystemExit("mkbundle: script %d patch at %d: the bytes differ" % (_sid, _at))
        _b[_at:_at + len(_new)] = _new
    scripts[_sid] = bytes(_b)
assert 85 + 7 + 0xCA == 294                     # the jump's target, past it

# SAVE-MSG (owner, 2026-12-20): a failed save / load says why at the top (the
# dialogue band), never at the bottom.  The save device code returns these in
# the result var (v117); script 8 - the save screen's status line, printed
# from v117 - gets one line each, inserted before its tail (0x90: v120 = 0;
# the 36 x delay(10) wait; back to 0x04 / 0x07).  The tail's two backward
# jumps grow by the inserted length.  Codes: src/dsksave.inc (SL_*).
SAVE_MSGS = [(20, "No disk in the drive."),
             (21, "Disk error."),
             (22, "Use a DATA format disk."),
             (23, "The disk is full."),
             (24, "This save is from another version."),
             (25, "Saves need a PicoGX or a disk drive.")]
if _zos.environ.get("ZAK_BLANK_TEXT") == "1":
    _s8 = scripts[8]                    # file offsets = descumm's + 4 (the header)
    if len(_s8) != 0xAF or _s8[0:2] != b"\xaf\x00" or _s8[0xA0:0xA3] != bytes.fromhex("1865ff") \
            or _s8[0xAB:0xAE] != bytes.fromhex("185dff"):
        raise SystemExit("mkbundle: script 8 differs from the DOS data (SAVE-MSG)")
    _ins = bytearray()
    for _code, _txt in SAVE_MSGS:
        _txt = " " * ((40 - len(_txt)) // 2) + _txt
        _pr = b"\x14\xff" + _txt.encode("ascii") + b"\x00"        # print(255, text)
        _ins += bytes([0x48, 0x75, _code, 0]) + struct.pack("<h", len(_pr)) + _pr  # unless v117 == code
    _t = bytearray(_s8[0x94:])
    for _at in (0xA0 - 0x94, 0xAB - 0x94):           # goto 0x04 / goto 0x07
        _rel = struct.unpack_from("<h", _t, _at + 1)[0] - len(_ins)
        struct.pack_into("<h", _t, _at + 1, _rel)
    _s8 = bytearray(_s8[:0x94]) + _ins + _t
    struct.pack_into("<H", _s8, 0, len(_s8))         # the header's length
    scripts[8] = bytes(_s8)

extra = pathlib.Path(_ZR + "/build/extra")
if extra.is_dir():                      # test scripts, kept out of the game data
    scripts.update({int(f.stem[6:]): f.read_bytes() for f in sorted(extra.glob("script*.bin"))})

# The bundle carries the boot closure only: build/boot.txt names the boot
# script, and the cart memory (a 16K bank window) cannot hold all 151 game
# scripts at once. The closure is the boot script plus what the verified
# Python reference shows it starting (tools/mkbootref.py records it).
boot = 1
boot_file = pathlib.Path(_ZR + "/build/boot.txt")
if boot_file.exists():
    boot = int(boot_file.read_text().strip())
closure_file = pathlib.Path(CLOSURE)
if len(argv) > 2 and not closure_file.exists():
    # BUILD-UNTRACK (2026-11-26): a NAMED closure file missing used to fall
    # back silently to every script - a different bundle ([fullE] diverged)
    raise SystemExit(f"mkbundle: closure file {CLOSURE} not found (data/prebuilt?)")
if closure_file.exists():
    keep = set(json.loads(closure_file.read_text()))
    keep.add(boot)                     # the boot script itself must always ship
    scripts = {sid: data for sid, data in scripts.items() if sid in keep}

rooms = [ROOM] + [r for r in EXTRA if r != ROOM]
# The entry script - the engine's kScriptNumENCD = 10002 - is the ENCD
# bytecode at the tail of the room resource (room.cpp, version <= 2: the word
# at roomptr + 0x1A).  Bundle ids are bytes, so it ships as id 200 (room 46)
# or 201 (room 58); the build_interp.sh comparison remaps the id -> 10002
# with that room's ENCD word as the pc base.  With roomdata, every listed
# room's ENCD ships.
for k, r in enumerate(rooms):
    res = pathlib.Path(_ZR + f"/data/rooms/room{r:03d}.res").read_bytes()
    encd = res[0x1A] | (res[0x1B] << 8)
    if encd:
        scripts[ENTRY_IDS[r]] = res[encd:]
    excd = res[0x18] | (res[0x19] << 8)       # the word at roomptr + 0x18
    if excd:
        scripts[EXIT_IDS[r]] = res[excd:encd] if encd > excd else res[excd:]

from roomblobs import roomdata_blobs   # GATE B: one definition (mkbank1 uses it too)

if ROOMDATA:
    for k, r in enumerate(rooms):
        res = pathlib.Path(_ZR + f"/data/rooms/room{r:03d}.res").read_bytes()
        bx, ob = roomdata_blobs(res)
        scripts[210 + 2 * k] = bx
        scripts[211 + 2 * k] = ob

ids = sorted(scripts)
offset = 2 + 5 * len(ids)
entries = []
for sid in ids:
    entries.append((sid, offset, len(scripts[sid])))
    offset += len(scripts[sid])

out = bytearray([boot, len(ids)])
for sid, off, length in entries:
    out += struct.pack("<BHH", sid, off, length)
for sid in ids:
    out += scripts[sid]

pathlib.Path(_ZR + "/build/script_bundle.bin").write_bytes(bytes(out))

lengths = bytearray(256)
for op in range(256):
    lengths[op] = opcode_length(op, OPS.get(str(op), {"operands": None, "jumps": False}))
    if OPS.get(str(op), {}).get("operands") is None:
        lengths[op] = 0
pathlib.Path(_ZR + "/build/v2_lengths.bin").write_bytes(bytes(lengths))

print(f"bundle: {len(out)} bytes, scripts {ids}, boot script {out[0]}"
      + (f", rooms {rooms} with roomdata" if ROOMDATA else ""))
