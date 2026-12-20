#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 asic79
# SPDX-License-Identifier: GPL-3.0-or-later
"""Pack the game's music into cart ROM pages from MUS_PAGE0 up (SOUND-MUSIC-
QUALITY F, 2026-11-20): every data/music_tandy/*.vgz converted at the game's
rate - tools/musrate.py MUS_HZ, 150 Hz since MUSIC-150HZ; --hz 300 for the
prototype carts - (tools/vgm2ay.py) and encoded (tools/aymus.py) into one LINEAR blob read
through the Plus's upper-ROM window (0xC000; ROM select 0x80 + page, page =
MUS_PAGE0 + (offset >> 14)) - beyond the 8 banks RMR2 reaches.
Blob: +0 u8 track count, +1 count x u24 track offset (linear, from the
blob's start), then the tracks (aymus layout).  Writes build/musbank_NN.bin
(16 KB each, NN = the cart page) and build/musbanks.json.
    tools/mkmusbanks.py [first_page]       (default 8)
"""
import glob
import json
import pathlib
import struct
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "tools"))
import aymus  # noqa: E402
import vgm2ay
import musrate  # noqa: E402


# MUS-GUARD (2026-12-15): src/zak.asm's MUS_JUMP moves the reader's window
# by a position change in 16-bit arithmetic; a move of 0xC001 bytes or more
# can wrap back into 0xC000-0xFFFF and keep the wrong page (SEEK-KEEP then
# parks it).  Moves stay inside a stream, so a stream of at most 0xC000
# bytes is always exact.
STREAM_MAX = 0xC000


def check_streams(track, name):
    """Stops the build if one of the track's four streams (offsets in its
    24-byte header) is over STREAM_MAX bytes."""
    offs = [struct.unpack_from("<I", track, 6 * i)[0] for i in range(4)] + [len(track)]
    for i in range(4):
        n = offs[i + 1] - offs[i]
        if n > STREAM_MAX:
            raise SystemExit(f"{name}: stream {i} is {n} bytes, over {STREAM_MAX} "
                             "(MUS_JUMP's same-page step, src/zak.asm)")


# FX-PRERENDER2 (2026-12-18): pre-rendered effects placed beyond another
# page's image: sound -> (cart page, offset, the page's build file).  World
# build lengths: page 6 (scripts) 8,147 B; page 30 (rooms) 9,602 B.
FAR_FX = {87: (6, 0x1FD8, "bank6m.bin"),     # 8,129 B -> 0x3F99
          114: (30, 0x2600, "respage_30.bin")}  # 1,614 B -> 0x2C4E


def main(argv):
    hz = musrate.MUS_HZ                      # MUSIC-150HZ: the game's rate;
    if "--hz" in argv:                       # the 300 Hz prototype carts pass
        i = argv.index("--hz")               # --hz 300 (build_aymusF.sh)
        hz = int(argv[i + 1])
        argv = argv[:i] + argv[i + 2:]
    page0 = int(argv[0]) if argv else 8
    paths = sorted(glob.glob(str(ROOT / "data/music_tandy/*.vgz")))
    tracks, meta = [], []
    for p in paths:
        m, fr = vgm2ay.convert(p, float(hz))
        tracks.append(aymus.encode_track(fr, m["loop_frame"]))
        meta.append({"source": m["source"], "frames": m["frames"], "loop_frame": m["loop_frame"]})
    if hz == musrate.MUS_HZ:
        # FX-PRERENDER (2026-12-11): effects the cart plays as music tracks,
        # after the Tandy tracks (src/zak.asm FXP_TRK = 12 for sound 83)
        import mkfxrom
        if len(tracks) != 12:
            raise SystemExit(f"{len(tracks)} Tandy tracks: FXP_TRK (12) in src/zak.asm is stale")
        for nr, k in sorted(mkfxrom.PRERENDER.items()):
            fr, lp = mkfxrom.prerender(nr, k, hz)
            tracks.append(aymus.encode_track(fr, lp))
            meta.append({"source": f"effect {nr} (FX-PRERENDER, {k} periods)", "frames": len(fr),
                         "loop_frame": lp, "fx": nr})
    # FX-PRERENDER2 (2026-12-18): the pre-rendered airport effects live
    # beyond the END of another cart page's image (FAR_FX: page, offset,
    # file - each file written by tools/mkbank1.py before this tool); a page
    # whose own data reaches the offset stops the build.  Zeros are NOT
    # free space (page 5's verb band is an all-zero bitmap at 0x2C00).  The
    # table offset: ((page - MUS_PAGE0) mod 256) << 14 | o - src/zak.asm
    # mus_rd's page is (0x80 + MUS_PAGE0 + (L >> 14)) mod 256.  A re-run
    # finds its own bytes there (the image's length = offset + the track).
    far = {}
    if hz == musrate.MUS_HZ:
        for i, m in enumerate(meta):
            if m.get("fx") not in FAR_FX:
                continue
            page, o, name = FAR_FX[m["fx"]]
            f = ROOT / "build" / name
            if not f.exists():
                continue                 # a build without that page: never played there
            img = bytearray(f.read_bytes())
            t = tracks[i]
            if o + len(t) > 0x4000:
                raise SystemExit(f"{name}: effect {m['fx']} ends at {o + len(t):#x}, over the page")
            if len(img) == o + len(t) and bytes(img[o:]) == t:
                pass                     # a re-run: already there
            elif len(img) > o:
                raise SystemExit(f"{name}: the page's own data ({len(img)} B) reaches effect "
                                 f"{m['fx']}'s offset {o:#x}")
            else:
                img += bytes(o - len(img)) + t
                f.write_bytes(bytes(img))
            far[i] = (((page - page0) & 0xFF) << 14) | o
            m["page"], m["page_offset"] = page, o
    for t, m in zip(tracks, meta):
        check_streams(t, m["source"])
    hdr = bytearray([len(tracks)])
    off = 1 + 3 * len(tracks)
    for i, t in enumerate(tracks):
        meta[i]["bytes"] = len(t)
        if i in far:
            hdr += struct.pack("<I", far[i])[:3]
            meta[i]["offset"] = far[i]
            continue
        hdr += struct.pack("<I", off)[:3]
        meta[i]["offset"] = off
        off += len(t)
    blob = bytes(hdr) + b"".join(t for i, t in enumerate(tracks) if i not in far)
    npages = (len(blob) + 0x3FFF) // 0x4000
    if page0 + npages > 32:
        raise SystemExit(f"{len(blob)} bytes need pages {page0}..{page0 + npages - 1}: over 31")
    blob += bytes(npages * 0x4000 - len(blob))
    for k in range(npages):
        (ROOT / "build" / f"musbank_{page0 + k:02d}.bin").write_bytes(blob[k * 0x4000:(k + 1) * 0x4000])
    # BUILD-CLEAN (2026-11-26): an explicit empty page for the verification
    # carts' page 15 (they carried a stale 300 Hz musbank_15.bin no build
    # wrote any more; zeros fail the costume slot's directory check the same
    # way - no costumes there)
    (ROOT / "build" / "blank_page.bin").write_bytes(bytes(0x4000))
    (ROOT / "build" / "musbanks.json").write_text(json.dumps(
        {"first_page": page0, "pages": npages, "bytes": off, "tracks": meta}, indent=1))
    print(f"music: {len(tracks)} tracks, {off} bytes in cart pages {page0}..{page0 + npages - 1}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
