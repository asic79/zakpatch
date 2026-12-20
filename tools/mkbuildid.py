# SPDX-FileCopyrightText: 2026 asic79
# SPDX-License-Identifier: GPL-3.0-or-later

"""PICOGX-SAVE (2026-11-24): a 16-bit build identifier for the save header.

A save restores whole RAM ranges (engine state together with the code bytes
that share those ranges), so it is only valid on the exact cart build that
wrote it: the loader compares this id and refuses a save from another
build (the game keeps running; the menu reports a failed load).

BUILD-ID (2026-12-12): the id is a CRC-16 of what the assembler reads -
every file under src/ (path and bytes), every build/ file that src/ names
in an include / incbin (path and bytes; a missing one is named as missing)
except buildid.inc itself and dtab.inc (the DTAB pass's table, made after
this step from the first pass, so a function of the rest), and the
assembler flags in the environment (SJFLAGS, DTAB, VISA).  No git state and
no time: the same inputs give the same cart, a change to them a new id.
(Was: git HEAD, git status's file list and time.time_ns() - every build
differed, BUILD-MD5.)  Residual: a flag build_playable.sh adds to SJFLAGS
without exporting it (the e2e / sweepsched modes' E2E_HOOKS) is not seen.
Writes build/buildid.inc, and build/buildid.txt (each input's size and
CRC-32 as hashed).

usage: tools/mkbuildid.py
"""
import binascii
import os
import pathlib
import re

ROOT = pathlib.Path(__file__).resolve().parent.parent
SKIP = {"build/buildid.inc", "build/dtab.inc"}
FLAGS = ("SJFLAGS", "DTAB", "VISA")


def build_id(root, env, manifest=None):
    """The id of the sources under root (root/src, root/build) and env;
    manifest (a list) gets one (path, size or None, crc32) per input."""
    root = pathlib.Path(root)
    crc = 0xFFFF
    named = set()

    def feed(b):
        nonlocal crc
        crc = binascii.crc_hqx(b, crc)

    def note(rel, data):
        if manifest is not None:
            manifest.append((rel, None if data is None else len(data),
                             0 if data is None else binascii.crc32(data)))
    for p in sorted(q for q in (root / "src").rglob("*") if q.is_file()):
        data = p.read_bytes()
        feed(p.relative_to(root).as_posix().encode() + b"\0" + len(data).to_bytes(4, "little"))
        feed(data)
        note(p.relative_to(root).as_posix(), data)
        if p.suffix in (".asm", ".inc"):
            named.update(re.findall(rb'(?:include|incbin)\s+"(build/[^"]+)"', data, re.I))
    for n in sorted(named):
        rel = n.decode()
        if rel in SKIP:
            continue
        p = root / rel
        if p.is_file():
            data = p.read_bytes()
            feed(rel.encode() + b"\0" + len(data).to_bytes(4, "little"))
            feed(data)
            note(rel, data)
        else:
            feed(rel.encode() + b"\0missing")
            note(rel, None)
    for k in FLAGS:
        feed(f"{k}={env.get(k, '')}\0".encode())
    return crc or 1


def main():
    man = []
    bid = build_id(ROOT, os.environ, man)
    (ROOT / "build" / "buildid.inc").write_text(
        "; PICOGX-SAVE: this build's id (tools/mkbuildid.py) - a save from\n"
        "; another build is refused\n"
        f"BUILD_ID        equ   0x{bid:04X}\n")
    # what was hashed, as read at this step (a later step may append to a
    # file - extract_bank5.py to bank1_merged.bin): why two ids differ
    (ROOT / "build" / "buildid.txt").write_text(
        f"BUILD_ID 0x{bid:04X}\n"
        + "".join(f"{k}={os.environ.get(k, '')}\n" for k in FLAGS)
        + "".join(f"{r} {'missing' if n is None else n} {c:08x}\n" for r, n, c in man))
    print(f"BUILD_ID 0x{bid:04X}")


if __name__ == "__main__":
    main()
