#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 asic79
# SPDX-License-Identifier: GPL-3.0-or-later
"""TICKET-INV (2026-11-23): the inventory objects' home-room table.

build/inv_home.bin: OBJ_N bytes, entry [object id] = the home room's SLOT + 1
(the cart's room slot, build/rooms_dir.inc's pairs), 0 = no shipped room has
the object.  extract_bank5.py ships it in the actor page (cart page 31) at
offset 0x3400; the actor core's iv_find reads it through the upper window
to find a carried object's OBCD in its home room's cart page (ROM first:
no RAM copy of every inventory OBCD).

Object ids are unique across the rooms except 384 (twice in room 19, no
verbs - never carried); a duplicate in DIFFERENT rooms is refused.  Every
OBCD must fit IBUF (471 B) and every name ON_BUF (21 + NUL): the verb script of a carried object runs from
the copy there.
"""
import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
OBJ_N = 775
IBUF_LEN = 471


def main() -> int:
    inc = (ROOT / "build" / "rooms_dir.inc").read_text()
    body = inc[inc.index("roomdir:"):]
    slots = {}
    for room, slot in re.findall(r"defb\s+(\d+),\s*(\d+)", body):
        slots.setdefault(int(room), int(slot))
    table = bytearray(OBJ_N)
    home = {}
    for room, slot in sorted(slots.items()):
        f = ROOT / "data" / "rooms" / f"room{room:03d}.res"
        if not f.exists():
            continue
        d = f.read_bytes()
        n = d[0x14]
        for i in range(n):
            off = d[28 + 2 * n + 2 * i] | d[29 + 2 * n + 2 * i] << 8
            ln = d[off] | d[off + 1] << 8
            oid = d[off + 4] | d[off + 5] << 8
            if oid >= OBJ_N:
                print(f"object {oid} (room {room}) >= OBJ_N {OBJ_N}")
                return 1
            if ln > IBUF_LEN:
                print(f"object {oid} (room {room}): OBCD {ln} B > IBUF {IBUF_LEN}")
                return 1
            p = off + 15
            while d[p]:
                p += 2
            q = p + 1
            while d[q]:
                q += 1
            if q - p - 1 > 21:
                print(f"object {oid} (room {room}): name {q - p - 1} B > 21")
                return 1
            if oid in home and home[oid] != room:
                print(f"object {oid} in rooms {home[oid]} and {room}")
                return 1
            home[oid] = room
            table[oid] = slot + 1
    (ROOT / "build" / "inv_home.bin").write_bytes(bytes(table))
    print(f"inv_home.bin: {len(home)} objects in {len(slots)} rooms")
    return 0


if __name__ == "__main__":
    sys.exit(main())
