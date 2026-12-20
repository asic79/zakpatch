# SPDX-FileCopyrightText: 2026 asic79
# SPDX-License-Identifier: GPL-3.0-or-later

"""The per-room script data blobs - ONE definition (GATE B, 2026-11-21).

Used by tools/mkbundle.py (the harness: the blobs ship in the bundle, ids
210+2k / 211+2k) and tools/mkbank1.py (the full cart: the blobs follow the
room's resource in its cart page, read through the upper-ROM window).

BOXDATA = [width][count][count x 8 records][matrix]
OBJDATA = [count][count x 6-byte dir: id_lo id_hi off(2) len(2)][OBCD blobs]
(dir offsets are from the OBJDATA blob's start).
"""
import struct


def roomdata_blobs(res: bytes) -> tuple[bytes, bytes]:
    """(boxdata, objdata) for one room resource."""
    n = res[0x14]
    bo = res[0x15]
    count = res[bo]
    boxdata = bytearray([res[4], count])
    boxdata += res[bo + 1: bo + 1 + 8 * count]
    boxdata += res[bo + 1 + 8 * count: bo + 1 + 8 * count + count * (count + 1)]
    dir_entries = []
    blobs = bytearray()
    for i in range(n):
        off = res[28 + 2 * n + 2 * i] | res[29 + 2 * n + 2 * i] << 8
        oid = res[off + 4] | res[off + 5] << 8
        size = res[off] | res[off + 1] << 8
        dir_entries.append(struct.pack("<BBHH", oid & 0xFF, oid >> 8,
                                       1 + 6 * n + len(blobs), size))
        blobs += res[off: off + size]
    objdata = bytearray([n]) + b"".join(dir_entries) + blobs
    return bytes(boxdata), bytes(objdata)


def objdir_inplace(res: bytes, back: int) -> bytes:
    """OBJ-INPLACE (STEP5A, 2026-11-22): OBJDATA's directory only - each
    entry's offset (u16, from the directory's start, wrapping) points at the
    OBCD inside the room's resource, which sits `back` bytes before the
    directory in the same window.  [count][count x 6: id_lo id_hi off len]."""
    n = res[0x14]
    out = bytearray([n])
    for i in range(n):
        off = res[28 + 2 * n + 2 * i] | res[29 + 2 * n + 2 * i] << 8
        oid = res[off + 4] | res[off + 5] << 8
        size = res[off] | res[off + 1] << 8
        out += struct.pack("<BBHH", oid & 0xFF, oid >> 8,
                           (off - back) & 0xFFFF, size)
    return bytes(out)
