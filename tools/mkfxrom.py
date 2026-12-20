#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 asic79
# SPDX-License-Identifier: GPL-3.0-or-later
"""SFX-DOS (2026-11-24): build the effect player's ROM blob.

Writes build/fx_data.inc (the player's tables from tools/pv2_tables.py, the
packed PCjr programs from tools/mkfx.py pack, their index) and
build/fx_syms.inc (FX_ORG and the DMA ring's symbols), assembles
src/fxplay.asm (sjasmplus) and, with --cart, writes the blob into
build/bank7m.bin at FX_OFF (cart page FX_PAGE, read through the upper-ROM
window at 0xC000 + FX_OFF).

    tools/mkfxrom.py [--cart]        (needs build/bank0m.sym for the ring)
    tools/mkfxrom.py --test SYMS     (the [fxz80] test: SYMS = name=value,...)

Every effect the cart plays is listed in effects(): a valid PCjr program
(tools/mkfx.py valid) that is not mapped to a music track.
"""
import math
import pathlib
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "tools"))
import mkfx  # noqa: E402
import musrate  # noqa: E402
import pv2_tables as T  # noqa: E402
import sndlen  # noqa: E402

BUILD = ROOT / "build"
FX_PAGE = 7
FX_OFF = 0x0800
FX_ORG = 0xC000 + FX_OFF
SYMS = ("DMA_SLOT", "DMA_WP", "DMA_SIDX", "DMA_HALFN", "DMA_PREV")


def effects():
    """sound nr -> its packed program, for every effect."""
    rooms, offs = sndlen.sound_table()
    out = {}
    for nr in range(120):
        d = sndlen.resource(rooms[nr], offs[nr])
        if d is None or nr in sndlen.TRACK_OF or not mkfx.valid(d):
            continue
        out[nr] = mkfx.pack(d)
    return out


# FX-PRERENDER (2026-12-11, PLAYER-COST E1): effects the cart plays as a
# music track (tools/mkmusbanks.py appends them after the Tandy tracks):
# sound -> K, the whole output periods in the stream.  83 (the kitchen
# cutscene's machine): its output repeats every 4,096 ticks from tick 11;
# 18 periods = 312.5 s, and the loop back is off by -0.017 of a slot
# (HYPOTHESES FX-PRERENDER).
PRERENDER = {83: 18, 87: 11, 114: 1}
# FX-PRERENDER2 (2026-12-18): the airports' ambience - 87 (rooms 8's
# airports: 127 s, then a held tone - 11 one-tick "periods" = 7 slots of
# the tone, loop error -0.008 slot) and 114 (room 9's: one 6,144-tick
# period, 26 s, loop error 0.085 slot - inaudible); tools/mkmusbanks.py
# places these two beyond pages 6 / 30's images (FAR_FX).
# AIRPORT-HANG H6 (2026-12-20): that "127 s, then a held tone" was wrong -
# mkfx.CAP_TICKS (120 s) cut the sampling and out_loop took its last two
# equal ticks for a 1-tick period: the cart held one chord forever ~120 s
# after the track began (owner: the lobby music hangs, hardware too).  87
# never repeats (40 min checked); it has two identical 62-slot silent gaps
# (slots 5,918 and 17,389), so it is rendered to the middle of the second
# and loops back to the middle of the first: a 76.5 s loop, its seam in
# silence.  sound -> (loop slot, slots); the build asserts the seam.
PRERENDER_LOOP = {87: (5949, 17420)}
SEAM = 31                                # slots checked on each side


def sample_slots(prog, n, hz=None):
    """[fxz80]'s reference sampler: the packed program ticked 236 times a
    second over `hz` slots a second (one tick at slot 0), AY registers 0-10
    after each of `n` slots."""
    hz = hz or musrate.MUS_HZ
    p = mkfx.Player(bytes(prog) + bytes(16), 0)
    acc, out = 0, []
    for k in range(n):
        ticks = 1 if k == 0 else 0
        if k:
            acc += 236
            while acc >= hz:
                acc -= hz
                ticks += 1
        for _ in range(ticks):
            if p.running:
                p.tick()
        out.append(bytes(mkfx.ay_regs(p.state())[:11]))
    return out


def prerender(nr, k_periods, hz=None):
    """-> (frames, loop_frame): effect nr as an aymus track - 14-byte AY
    frames (registers 11-13 zero) at `hz`, `k_periods` whole output periods
    from the first slot inside the periodic tail, looping back to it."""
    hz = hz or musrate.MUS_HZ
    prog = effects()[nr]
    if nr in PRERENDER_LOOP:
        lp, n = PRERENDER_LOOP[nr]
        s = sample_slots(prog, n + SEAM, hz)
        a_, b_ = s[lp - SEAM:lp + SEAM], s[n - SEAM:n + SEAM]
        if a_ != b_ or any(f[8] or f[9] or f[10] for f in a_):
            raise SystemExit(f"prerender: effect {nr}'s loop seam {lp} / {n} is not silent and equal")
        return [f + bytes(3) for f in s[:n]], lp
    p = mkfx.Player(bytes(prog) + bytes(16), 0)
    states = []
    while p.running and len(states) < mkfx.CAP_TICKS:
        p.tick()
        states.append(p.state())
    if not p.running:
        raise SystemExit(f"prerender: effect {nr} ends - only looping effects")
    a, nt = mkfx.out_loop(states)
    if a is None:
        raise SystemExit(f"prerender: effect {nr} has no periodic tail")
    per = nt - a
    # after slot s the player has ticked 1 + floor(s x 236 / hz) times; the
    # tail is the state after tick a + 1 on (states[a])
    s0 = next(s for s in range(nt * hz // 236 + 2) if 1 + s * 236 // hz >= a + 1)
    n = round(k_periods * per * hz / 236)
    frames = [f + bytes(3) for f in sample_slots(prog, s0 + n, hz)]
    return frames, s0


def _rows(kind, vals, n=16):
    return "".join(f"        {kind}   " + ",".join(str(v) for v in vals[i:i + n]) + "\n"
                   for i in range(0, len(vals), n))


def data_inc(progs):
    s = "; generated by tools/mkfxrom.py - the effect player's tables and programs\n"
    s += "fx_hoff:\n" + _rows("defw", list(T.HULL_OFFSETS))
    s += "fx_hulls:\n" + _rows("defw", [v & 0xFFFF for v in T.HULLS])
    s += "fx_fmlen:\n" + _rows("defw", list(T.FREQMOD_LENGTHS))
    s += "fx_fmoff:\n" + _rows("defw", list(T.FREQMOD_OFFSETS))
    s += "fx_fmtab:\n" + _rows("defb", [v & 0xFF for v in T.FREQMOD_TABLE])
    s += "fx_pcjr:\n" + _rows("defw", list(T.PCJR_FREQ_TABLE))
    nl = list(T.NOTE_LENGTHS) + [0] * (32 - len(T.NOTE_LENGTHS))
    s += "fx_nlen:\n" + _rows("defb", nl)
    s += "fx_level:\n" + _rows("defb", list(mkfx.LEVEL))
    s += "fx_noise:\n" + _rows("defb", list(mkfx.NOISE_AY))
    s += "fx_ntone:\n" + _rows("defw", list(mkfx.NOISE_TONE))
    idx, blob = [0] * 120, bytearray()
    for nr in sorted(progs):
        idx[nr] = len(blob)
        blob += progs[nr]
    s += "fx_index:\n" + _rows("defw", idx)
    s += "fx_progs:\n" + _rows("defb", list(blob), 32)
    return s


def build(syms, out_bin):
    progs = effects()
    (BUILD / "fx_data.inc").write_text(data_inc(progs))
    hdr = f"FX_ORG          equ   {FX_ORG:#06x}\n"
    for k in SYMS:
        hdr += f"{k:16s}equ   {syms[k]:#06x}\n"
    hdr += "DSLOT_BYTES     equ   26\nD_NOP_HI        equ   0x40\n"
    g = math.gcd(236, musrate.MUS_HZ)              # MUSIC-150HZ: ticks a slot
    hdr += f"FX_TADD         equ   {236 // g}\nFX_TTHR         equ   {musrate.MUS_HZ // g}\n"
    (BUILD / "fx_syms.inc").write_text(hdr)
    sym_out = out_bin.with_suffix(".sym")
    r = subprocess.run([str(ROOT / "tools/sjasmplus"), f"--raw={out_bin}", f"--sym={sym_out}",
                        f"-I{BUILD}", str(ROOT / "src/fxplay.asm")], capture_output=True, text=True)
    if r.returncode != 0:
        raise SystemExit(f"fxplay assembly failed:\n{r.stdout}{r.stderr}")
    sym = {}
    for line in sym_out.read_text().splitlines():
        if " EQU " in line:
            n, v = line.split(" EQU ")
            sym[n.strip().rstrip(":")] = int(v.strip(), 16)
    return out_bin.read_bytes(), sym, progs


def bank0_syms():
    sym = {}
    for line in (BUILD / "bank0m.sym").read_text().splitlines():
        if " EQU " in line:
            n, v = line.split(" EQU ")
            sym[n.strip().rstrip(":")] = int(v.strip(), 16)
    return sym


def main(argv):
    if argv[:1] == ["--test"]:
        syms = dict((k, int(v, 0)) for k, v in (p.split("=") for p in argv[1].split(",")))
        build(syms, BUILD / "fx_test.bin")
        return 0
    s0 = bank0_syms()
    blob, sym, progs = build(s0, BUILD / "fxplay.bin")
    for k in ("FX_PAGE", "FXR_START", "FXR_FILL"):          # zak.asm's copies
        want = {"FX_PAGE": FX_PAGE, "FXR_START": sym["fxr_start"], "FXR_FILL": sym["fxr_fill"]}[k]
        if k in s0 and s0[k] != want:
            raise SystemExit(f"src/zak.asm {k} = {s0[k]:#x}, the player has {want:#x}")
    print(f"fx: {len(progs)} effects, programs {sum(len(p) for p in progs.values())} B, "
          f"blob {len(blob)} B at page {FX_PAGE} + {FX_OFF:#06x}")
    if argv[:1] == ["--cart"]:
        page = bytearray((BUILD / f"bank{FX_PAGE}m.bin").read_bytes())
        used = len(page)
        while used and page[used - 1] in (0, 0xFF):
            used -= 1
        if used > FX_OFF:
            raise SystemExit(f"page {FX_PAGE}: {used:#x} bytes reach the effects at {FX_OFF:#x}")
        if FX_OFF + len(blob) > 0x4000:
            raise SystemExit(f"page {FX_PAGE}: the effects end at {FX_OFF + len(blob):#x} > 0x4000")
        page += bytes(max(0, FX_OFF - len(page)))
        page[FX_OFF:FX_OFF + len(blob)] = blob
        (BUILD / f"bank{FX_PAGE}m.bin").write_bytes(bytes(page))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
