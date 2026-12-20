#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 asic79
# SPDX-License-Identifier: GPL-3.0-or-later
"""Append the bank-5 source blobs to bank 1 and write the boot pointer table.

Bank 0 (the cartridge's first 16K block) cannot hold the boot code, the
renderer, the render data, the interpreter AND the source of the interaction
model (the Stage F block, the Stage D model, its state and the routing table),
so that source ships in bank 1 instead: the boot copy pages bank 1 in (RMR2
0xA1) alongside bank 5 (config 5) and copies the four blobs into the spare
extra bank.  This tool slices the four blobs out of the freshly-assembled
bank 0 image and appends them to build/bank1_merged.bin, then writes a 4-entry
pointer table at 0x3FF0 so the boot code can find them at runtime.

All four blob labels (fsrc_code, route_src, sd_code_src, sd_data_src) sit
AFTER main_end's `ent` in src/zak.asm, so their symbol values are PHYSICAL
ROM offsets.  The main block is contiguous (part1..part4 with the bank-5
blocks physically after main_end), so bank 0 is truncated to
main_src + main_len - the trailing blobs leave bank 0 and ship in bank 1.

Run AFTER the bank-0 assembly and BEFORE the bank-1 assembly.  build_interp.sh
does exactly that.
"""
from __future__ import annotations

import pathlib
import struct
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent

BANK1 = ROOT / "build" / "bank1_merged.bin"
# 2026-11-20 (FULLCART-BANK1-SPACE): the blobs and their pointer table ship in
# their own cart bank 4 - bank 1 (bundle + rooms) had 797 bytes left in the
# 46+58 build; the boot copy pages bank 4 (RMR2 0xA4).
BANK4 = ROOT / "build" / "bank4m.bin"
BANK0 = ROOT / "build" / "bank0m.bin"
SYM = ROOT / "build" / "bank0m.sym"

PTR = 0x3FF0  # the pointer table lives at the top of bank 1


def load_sym(path: pathlib.Path) -> dict[str, int]:
    sym: dict[str, int] = {}
    for line in path.read_text().splitlines():
        if " EQU " not in line:
            continue
        name, val = line.split(" EQU ")
        sym[name.strip().rstrip(":")] = int(val.strip(), 16)
    return sym


def main(argv: list[str]) -> int:
    if not BANK0.exists() or not SYM.exists():
        print(f"missing {BANK0.name} or {SYM.name} - run the bank-0 assembly first")
        return 1
    sym = load_sym(SYM)
    bank0 = bytearray(BANK0.read_bytes())
    bank1 = bytearray(BANK1.read_bytes())

    need = ["main_src", "main_len", "fsrc_code", "flen", "sd_code_src",
            "stage_d_len", "sd_data_src", "stage_d_data_len", "route_src",
            "route_len", "sv_ui_len"]
    missing = [n for n in need if n not in sym]
    if missing:
        print(f"missing symbols: {missing}")
        return 1

    # All four labels are physical ROM offsets (after main_end's `ent`).
    # sd_data's blob is stage_d_data_len PLUS the 256-byte `lengths` table:
    # sd_data.inc places `lengths:` after `stage_d_data_end:`, so the table
    # lives at stage_d_data_end and must ship to bank 5 too (h_default reads
    # it during dispatch).  Slicing only stage_d_data_len leaves lengths as
    # uninitialised 0xFF and every dynamic-length opcode advances 255 bytes.
    blobs = [
        ("fsrc", sym["fsrc_code"], sym["flen"]),
        # GAMEMUS-BOOT (2026-11-20): sd_code_len covers the whole Stage D
        # block - aymusdma.inc follows sd_code.inc (whose stage_d_end ends
        # its OWN code); stage_d_len left the DMA stage out of bank 5
        ("sd_code", sym["sd_code_src"], sym.get("sd_code_len", sym["stage_d_len"])),
        # TICKET-INV (2026-11-23): + the bridges after the password UI -
        # the blob runs to sd_data_last (= the old sum without them)
        ("sd_data", sym["sd_data_src"],
         sym["sd_data_last"] - sym["SD_DATA"] if "sd_data_last" in sym
         else sym["stage_d_data_len"] + 256 + sym["sv_ui_len"]),
        ("route", sym["route_src"], sym["route_len"]),
    ]

    # STEP5D (DIR-BLOB, 2026-11-22): the RAM room directory - its own entry
    # at 0x3FEC (the four above stay at 0x3FF0); only the full cart has it
    dir_blob = (sym["dir_src"], sym["dir_len"]) if "dir_src" in sym else None
    # DIALOGUE (2026-11-22): the dialogue code, its entry at 0x3FE8
    dlg_blob = (sym["dlg_src"], sym["dlg_len"]) if "dlg_src" in sym else None
    # MUSIC-TRIGGERS (2026-11-22): the sound blob (PLAYABLE), entry at 0x3FE4
    snd_blob = (sym["snd_src"], sym["snd_len_"]) if "snd_src" in sym else None

    # bank 1 (bundle + rooms) is no longer touched; an older build's bank 1
    # may still carry appended blobs, but mkbank1 rewrites it every build
    bank4 = bytearray()
    entries = []
    for name, rom_off, length in blobs:
        if rom_off + length > len(bank0):
            print(f"blob {name} out of bank-0 range: {rom_off:#x}+{length:#x}")
            return 1
        entries.append((len(bank4), length))
        bank4 += bank0[rom_off:rom_off + length]

    dir_entry = None
    # BANK4-FULL 2 (2026-11-23): in the PLAYABLE build (it has the sound
    # blob) the room directory rides in the actor page after the sound blob
    if dir_blob and snd_blob:
        pass
    elif dir_blob:
        rom_off, length = dir_blob
        if rom_off + length > len(bank0):
            print(f"blob dir out of bank-0 range: {rom_off:#x}+{length:#x}")
            return 1
        dir_entry = (len(bank4), length)
        bank4 += bank0[rom_off:rom_off + length]
    dlg_entry = None
    if dlg_blob:
        rom_off, length = dlg_blob
        if rom_off + length > len(bank0):
            print(f"blob dlg out of bank-0 range: {rom_off:#x}+{length:#x}")
            return 1
        dlg_entry = (len(bank4), length)
        bank4 += bank0[rom_off:rom_off + length]
    # BANK4-FULL (2026-11-23): the sound blob ships in the actor page (after
    # the slot blob; the boot's actor-page copy moves it to SNDCODE), no
    # longer in bank 4 - its 0x3FE4 entry stays empty
    snd_entry = None
    print(f"  bank 4: {len(bank4)} of {PTR - 12} bytes (boot blobs)")
    if len(bank4) > PTR - 12:
        print(f"bank 4 overflows the pointer table: {len(bank4)} > {PTR - 12}")
        return 1

    # pad to the pointer table and write [off(u16), len(u16)] x 4 (+ the
    # sound blob's entry at PTR - 12, the dialogue's at PTR - 8 and the
    # directory's at PTR - 4)
    bank4 += bytes(PTR - 12 - len(bank4))
    bank4 += struct.pack("<HH", *snd_entry) if snd_entry else bytes(4)
    bank4 += struct.pack("<HH", *dlg_entry) if dlg_entry else bytes(4)
    bank4 += struct.pack("<HH", *dir_entry) if dir_entry else bytes(4)
    for off, length in entries:
        bank4 += struct.pack("<HH", off, length)

    # bank 0: truncate to the contiguous main's end, so the four blobs (which
    # followed main_end) leave bank 0.  mkcpr pads to 16 KB.
    bank0_end = sym["main_src"] + sym["main_len"]
    if bank0_end > len(bank0):
        print(f"bank-0 truncation point {bank0_end:#x} past image {len(bank0):#x}")
        return 1
    bank0_full = bytes(bank0)          # ACTOR-SYS: the actor blobs follow main too
    bank0 = bank0[:bank0_end]

    # FULLCART-SCRIPT-STORAGE step 1 (2026-11-20): the IM1 vector stub in
    # bank 1 - `jp split_handler` at 0x0038 - so an interrupt taken while
    # bank 1 is paged in at 0x0000 still reaches the (RAM) handler.  The
    # first 0x40 bytes of bank 1 are reserved for it by mkbank1.py.
    sh = sym.get("split_handler")
    if sh is None:
        print("missing symbol: split_handler")
        return 1
    if any(bank1[0x38:0x3B]) and bytes(bank1[0x38:0x3B]) != bytes([0xC3, sh & 0xFF, sh >> 8]):
        print("bank 1 offset 0x38 is not free for the vector stub")
        return 1
    bank1[0x38:0x3B] = bytes([0xC3, sh & 0xFF, sh >> 8])
    BANK1.write_bytes(bank1)
    # NO-DMA-INT (2026-11-21): the same stub in the art bank (5) and the
    # resource banks (6, 7) - renders run with interrupts on while these are
    # paged in at 0x0000; mkbank1.py reserves their first 0x40 bytes
    # GATE B step 4: and the script pages 2/3 (bank2s/bank3s; 6/7 are bank6m/7m)
    for f in [ROOT / "build" / f"bank{b}m.bin" for b in (5, 6, 7)] + \
             [ROOT / "build" / f"bank{b}s.bin" for b in (2, 3)]:
        b = f.stem
        img = bytearray(f.read_bytes()) if f.exists() else bytearray()
        img += bytes(max(0, 0x40 - len(img)))
        if any(img[0x38:0x3B]) and bytes(img[0x38:0x3B]) != bytes([0xC3, sh & 0xFF, sh >> 8]):
            print(f"bank {b} offset 0x38 is not free for the vector stub")
            return 1
        img[0x38:0x3B] = bytes([0xC3, sh & 0xFF, sh >> 8])
        f.write_bytes(bytes(img))
    # PERF-TILE H2 (2026-12-09): the actor tiles' copy (zak.asm sp_copy) at
    # SP_COPY in every SCRIPT page's head (1, 2, 3, 6, 7) - the page at
    # 0x0000 while the actor pass copies is the current script page
    if "sp_copy_src" in sym:
        so, sl, sa = sym["sp_copy_src"], sym["sp_copy_len"], sym["SP_COPY"]
        code = bank0_full[so:so + sl]
        for f in [BANK1] + [ROOT / "build" / f"bank{b}s.bin" for b in (2, 3)] + \
                 [ROOT / "build" / f"bank{b}m.bin" for b in (6, 7)]:
            if not f.exists():          # (a build without that page)
                continue
            img = bytearray(f.read_bytes())
            img += bytes(max(0, 0x40 - len(img)))
            if any(img[sa:sa + sl]) and bytes(img[sa:sa + sl]) != code:
                print(f"{f.name} offset {sa:#x} is not free for sp_copy")
                return 1
            img[sa:sa + sl] = code
            f.write_bytes(bytes(img))
    # SLOT-CACHE (2026-12-17): c6_copy (zak.asm) at SP_HEAD, the same pages
    if "c6_copy_src" in sym:
        so, sl, sa = sym["c6_copy_src"], sym["c6_copy_len"], sym["SP_HEAD"]
        code = bank0_full[so:so + sl]
        for f in [BANK1] + [ROOT / "build" / f"bank{b}s.bin" for b in (2, 3)] + \
                 [ROOT / "build" / f"bank{b}m.bin" for b in (6, 7)]:
            if not f.exists():          # (a build without that page)
                continue
            img = bytearray(f.read_bytes())
            img += bytes(max(0, 0x40 - len(img)))
            if any(img[sa:sa + sl]) and bytes(img[sa:sa + sl]) != code:
                print(f"{f.name} offset {sa:#x} is not free for c6_copy")
                return 1
            img[sa:sa + sl] = code
            f.write_bytes(bytes(img))
    # ACTOR-SYS (2026-11-22): the actor page - "AC", u16 lengths of the
    # helpers / the core / the slot, then the three blobs (the boot copies
    # them to ACT_B2, ACT_CORE, SLOT_BASE) - shipped as cart page 31 by
    # every build that reads build/respages.args (only the full cart has
    # the blobs; the others ship no page and the boot finds no signature)
    actpage = ROOT / "build" / "actpage.bin"
    if "act_b2_src" in sym:
        parts = [(sym["act_b2_src"], sym["act_b2_len"]),
                 (sym["act_core_src"], sym["act_core_len"]),
                 (sym["act_slot_src"], sym["act_slot_len"])]
        page = bytearray(b"AC") + b"".join(struct.pack("<H", n) for _o, n in parts)
        for off, n in parts:
            if off + n > len(bank0_full):
                print(f"actor blob out of the bank-0 image: {off:#x}+{n:#x}")
                return 1
            page += bank0_full[off:off + n]
        if snd_blob:
            rom_off, length = snd_blob
            if rom_off + length > len(bank0_full):
                print(f"blob snd out of the bank-0 image: {rom_off:#x}+{length:#x}")
                return 1
            page += bank0_full[rom_off:rom_off + length]
            if dir_blob:                      # BANK4-FULL 2: then the directory
                d_off, d_len = dir_blob
                page += bank0_full[d_off:d_off + d_len]
        # BANK-1 space (2026-11-23): the ROM-resident ACT_TILE stubs at
        # page offset ST_OFF (actor_b1.inc's stub_run copies them per use)
        if "act_stubs_src" in sym:
            st_off = sym["ST_OFF"]
            if len(page) > st_off:
                print(f"actor page: {len(page)} bytes reach the stubs at {st_off:#x}")
                return 1
            so, sl = sym["act_stubs_src"], sym["act_stubs_len"]
            page += bytes(st_off - len(page)) + bank0_full[so:so + sl]
        # MUSIC-TRIGGERS: the sound table at page offset 0x3000 (window
        # 0xF000) when the build has the sound blob
        st = ROOT / "build" / "snd_table.bin"
        if "snd_src" in sym:
            if len(page) > 0x3000:
                print(f"actor page: {len(page)} bytes reach the sound table at 0x3000")
                return 1
            if not st.exists():
                print("build/snd_table.bin missing (tools/sndlen.py --table)")
                return 1
            page += bytes(0x3000 - len(page)) + st.read_bytes()
            # TICKET-INV (2026-11-23): the inventory objects' home-room
            # table at page offset 0x3400 (window 0xF400 = INV_HOME)
            ih = ROOT / "build" / "inv_home.bin"
            if not ih.exists():
                print("build/inv_home.bin missing (tools/mkinvhome.py)")
                return 1
            if len(page) > 0x3400:
                print(f"actor page: the sound table reaches 0x3400 ({len(page):#x})")
                return 1
            page += bytes(0x3400 - len(page)) + ih.read_bytes()
        if len(page) > 0x4000:
            print(f"actor page: {len(page)} bytes > 16 KB")
            return 1
        actpage.write_bytes(bytes(page))
        ra = ROOT / "build" / "respages.args"
        args = ra.read_text().split() if ra.exists() else []
        args = [a for a in args if not a.startswith("31:")] + ["31:build/actpage.bin"]
        ra.write_text(" ".join(args) + "\n")
        print(f"  actor page: {len(page)} bytes (helpers {parts[0][1]}, core {parts[1][1]}, slot {parts[2][1]})")
    else:
        actpage.unlink(missing_ok=True)
    BANK4.write_bytes(bank4)
    BANK0.write_bytes(bank0)
    for name, (off, length) in zip([b[0] for b in blobs], entries):
        print(f"  {name}: bank4 offset {off:#x} length {length:#x}")
    used = (dir_entry or entries[-1])[0] + (dir_entry or entries[-1])[1]
    if dir_entry:
        print(f"  dir: bank4 offset {dir_entry[0]:#x} length {dir_entry[1]:#x}")
    print(f"bank 4: blobs {used} bytes ({PTR - used} free before the pointer table);"
          f" bank 1: {len(bank1)} bytes; bank 0 truncated to {len(bank0)} bytes")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
