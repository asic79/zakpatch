#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 asic79
# SPDX-License-Identifier: GPL-3.0-or-later
"""Generate build/obj_init.bin: the 775 packed object owner/state bytes.

OBJ-775 (2026-11-21, option B): the Z80 keeps one byte per object in OBJTAB,
00.LFL's own format - owner = low nibble, state = high nibble
(ScummEngine_v2::readIndexFile: 00.LFL is XOR 0xFF, magic 0x0A31, then one
byte per object).  The initial values stay in ROM (memory rule 1) and the
boot copies them.  Checked against build/boot_state.bin (the engine's state
at script 1's start): every owner/state record (ids < 256) must equal the
00.LFL nibble, and an id without a record must be 0 in both.
"""
import pathlib
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
OBJ_N = 775                     # _numGlobalObjects, src/zak.asm OBJ_N


def build() -> bytes:
    idx = bytes(b ^ 0xFF for b in (ROOT / "dos" / "00.lfl").read_bytes())
    if idx[0] | idx[1] << 8 != 0x0A31:
        raise SystemExit("00.LFL: bad v1 index magic")
    tab = idx[2:2 + OBJ_N]
    owner = {i: t & 0x0F for i, t in enumerate(tab)}
    state = {i: t >> 4 for i, t in enumerate(tab)}
    bs = (ROOT / "build" / "boot_state.bin").read_bytes()
    rec_o, rec_s, i = {}, {}, 0
    while bs[i] != 0xFF:
        tag, ident, lo = bs[i], bs[i + 1], bs[i + 2]
        if tag == 3:
            rec_o[ident] = lo
        elif tag == 4:
            rec_s[ident] = lo
        i += 4
    for ident in range(256):
        if rec_o.get(ident, 0) != owner[ident] or rec_s.get(ident, 0) != state[ident]:
            raise SystemExit(f"obj {ident}: boot_state owner/state "
                             f"{rec_o.get(ident, 0)}/{rec_s.get(ident, 0)} != 00.LFL "
                             f"{owner[ident]}/{state[ident]}")
    return tab


def main() -> int:
    tab = build()
    (ROOT / "build" / "obj_init.bin").write_bytes(tab)
    print(f"obj_init.bin: {len(tab)} B, {sum(1 for t in tab if t)} non-zero")
    return 0


if __name__ == "__main__":
    sys.exit(main())
