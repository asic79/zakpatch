# SPDX-FileCopyrightText: 2026 asic79
# SPDX-License-Identifier: GPL-3.0-or-later

"""COSTUME-PAGE (2026-11-24): the DOS costume resources, raw, into the cart
for the costume slot (docs/ACTOR-SLOT.md section 9).  Bytes only - nothing
here decodes a costume.

Source: dos/00.lfl's index (XOR 0xFF): after the magic, 775 object flag
bytes, 61 room disk bytes and 61 room offsets come 37 costume room numbers
and 37 u16 offsets; a resource is [u16 size (counting itself)][body] at
that offset in dos/NN.lfl (NN = the room).  A slot whose room is 0 or whose
size word runs past its file is "none".

Layout (ROM only):
  page 15 (COST_PAGE), window 0xC000 (COST_DIR): COST_N x 3 bytes
      [cart page, window address lo, hi] of costume id, 0,0,0 = none;
      then costumes first-fit, each whole in one page (any page selected
      at 0xDFxx shows it at 0xC000 + its offset).
  page 14, after the music (build/musbanks.json): the overflow.
Writes build/costpage15.bin, build/musbank_14c.bin, build/costpages.args
("14:... 15:..." for mkcpr) and build/cost_syms.inc (the equates).

usage: tools/mkcostpage.py              build the pages
       tools/mkcostpage.py --verify CPR check a built cartridge
"""
import json
import pathlib
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
PAGE = 16384
COST_PAGE = 15
SPILL_PAGE = 14
N = 37


def lfl(n):
    return bytes(b ^ 0xFF for b in (ROOT / f"dos/{n:02d}.lfl").read_bytes())


def costumes():
    idx = lfl(0)
    if idx[0] | idx[1] << 8 != 0x0A31:
        raise SystemExit("dos/00.lfl: not the V1 index")
    p = 2 + 775 + 61 + 2 * 61
    out = {}
    for i in range(N):
        room = idx[p + i]
        off = idx[p + N + 2 * i] | idx[p + N + 2 * i + 1] << 8
        if not room:
            continue
        f = lfl(room)
        if off + 2 > len(f):
            continue
        size = f[off] | f[off + 1] << 8
        if size < 6 or off + size > len(f):
            continue
        out[i] = f[off:off + size]
    # the earlier extraction (build/dos_extract) is a cross-check, if present
    ex = ROOT / "build/dos_extract/costumes"
    if ex.is_dir():
        for i, b in out.items():
            fp = ex / f"costume{i:02d}.bin"
            if fp.exists() and fp.read_bytes() != b:
                raise SystemExit(f"costume {i}: differs from {fp}")
    return out


def music_end():
    m = json.loads((ROOT / "build/musbanks.json").read_text())
    last = m["first_page"] + m["pages"] - 1
    if last != SPILL_PAGE:
        raise SystemExit(f"the music ends in page {last}, not {SPILL_PAGE}")
    used = m["bytes"] - (m["pages"] - 1) * PAGE
    return (used + 15) & ~15          # a clean start for the costumes


def layout(cost):
    p15 = bytearray(3 * N)
    m14 = bytearray((ROOT / f"build/musbank_{SPILL_PAGE:02d}.bin").read_bytes())
    fill = {COST_PAGE: len(p15), SPILL_PAGE: music_end()}
    img = {COST_PAGE: p15, SPILL_PAGE: m14}
    dirent = {}
    for i, b in sorted(cost.items()):
        for pg in (COST_PAGE, SPILL_PAGE):
            if fill[pg] + len(b) <= PAGE:
                break
        else:
            raise SystemExit(f"costume {i} ({len(b)} B) fits neither page")
        at = fill[pg]
        if pg == COST_PAGE:
            p15 += b
        else:
            m14[at:at + len(b)] = b
        fill[pg] += len(b)
        dirent[i] = (pg, 0xC000 + at)
        p15[3 * i:3 * i + 3] = bytes([pg, (0xC000 + at) & 0xFF, (0xC000 + at) >> 8])
    return img, dirent, fill


def main():
    cost = costumes()
    img, dirent, fill = layout(cost)
    (ROOT / "build/costpage15.bin").write_bytes(bytes(img[COST_PAGE]))
    (ROOT / "build/musbank_14c.bin").write_bytes(bytes(img[SPILL_PAGE]))
    (ROOT / "build/costpages.args").write_text(
        "14:build/musbank_14c.bin 15:build/costpage15.bin\n")
    (ROOT / "build/cost_syms.inc").write_text(
        "; COSTUME-PAGE (tools/mkcostpage.py): the raw DOS costumes in the cart\n"
        f"COST_PAGE       equ   {COST_PAGE}           ; the directory's cart page\n"
        "COST_DIR        equ   0xC000        ; its window address (page selected)\n"
        f"COST_N          equ   {N}            ; entries: [page][addr lo][addr hi]\n")
    print(f"costumes: {len(cost)} ({sum(map(len, cost.values()))} B); "
          f"page {COST_PAGE} {fill[COST_PAGE]} B, page {SPILL_PAGE} "
          f"{fill[SPILL_PAGE]} B (music {music_end()} B), "
          f"free {2 * PAGE - fill[COST_PAGE] - fill[SPILL_PAGE]} B")


def verify(cpr):
    """Read the pages back out of the .cpr (RIFF cbNN chunks) and check the
    directory, every costume and the music bytes of page 14."""
    data = pathlib.Path(cpr).read_bytes()
    pages = {}
    p = 12
    while p + 8 <= len(data):
        cid = data[p:p + 4].decode("latin-1")
        ln = int.from_bytes(data[p + 4:p + 8], "little")
        if cid.startswith("cb"):
            pages[int(cid[2:])] = data[p + 8:p + 8 + ln].ljust(PAGE, b"\0")
        p += 8 + ln + (ln & 1)
    cost = costumes()
    d = pages[COST_PAGE]
    for i in range(N):
        pg, lo, hi = d[3 * i:3 * i + 3]
        if i not in cost:
            if (pg, lo, hi) != (0, 0, 0):
                raise SystemExit(f"[costpage] FAIL: costume {i} should be none")
            continue
        at = (lo | hi << 8) - 0xC000
        if pg not in (COST_PAGE, SPILL_PAGE) or pages[pg][at:at + len(cost[i])] != cost[i]:
            raise SystemExit(f"[costpage] FAIL: costume {i} at page {pg} "
                             f"0x{lo | hi << 8:04X} differs")
    m = json.loads((ROOT / "build/musbanks.json").read_text())
    used = m["bytes"] - (m["pages"] - 1) * PAGE
    ref = (ROOT / f"build/musbank_{SPILL_PAGE:02d}.bin").read_bytes()[:used]
    if pages[SPILL_PAGE][:used] != ref:
        raise SystemExit("[costpage] FAIL: page 14's music bytes changed")
    print(f"[costpage] PASS: {len(cost)} costumes match dos/*.lfl, music intact")


if __name__ == "__main__":
    if sys.argv[1:2] == ["--verify"]:
        verify(sys.argv[2])
    else:
        main()
