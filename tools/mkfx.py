#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 asic79
# SPDX-License-Identifier: GPL-3.0-or-later
"""SFX-DOS (2026-11-23): the DOS release's own sound effects as AY frames.

Each DOS sound resource carries a PCjr / Tandy program (the channel table at
header + 10) that the v1/v2 interpreter's sound player runs at 236 Hz.  This
tool is a register-level port of that player (ScummVM Player_V2Base:
execute_cmd, next_freqs, the hull and frequency-modulation curves, PCjr
mode; reference tables in tools/pv2_tables.py) - per tick it yields each
channel's divider (freq >> 6) and attenuation ((65535 - volume) >> 12),
and the noise channel's mode - the SN76489 state the PCjr chip would hold.
That state is sampled at 300 Hz and mapped to AY registers with the music
converter's SN -> AY mapping (tools/vgm2ay.py SN76489.to_ay), so an effect
becomes an aymus track like the music.

    tools/mkfx.py --trace NR [TICKS]   per-tick channel state (to check
                                       against the reference's own log)
    tools/mkfx.py --list               every sound: ticks, frames, bytes
"""
import pathlib
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "tools"))
import pv2_tables as T  # noqa: E402
import sndlen  # noqa: E402
import vgm2ay  # noqa: E402

TICK_HZ = 236
FRAME_HZ = 300
HEADER = 4
PCJR_SKIP = 10
# channel_data word indices
TIME_LEFT, NEXT_CMD, BASE_FREQ, FREQ_DELTA, FREQ, VOLUME, VOLUME_DELTA, \
    TEMPO, INTER_NOTE_PAUSE, TRANSPOSE, NOTE_LENGTH, HULL_CURVE, HULL_OFFSET, \
    HULL_COUNTER, FREQMOD_TABLE, FREQMOD_OFFSET, FREQMOD_INCR, \
    FREQMOD_MULTIPLIER, FREQMOD_MODULO = range(19)
NWORDS = 25


def s16(v):
    v &= 0xFFFF
    return v - 0x10000 if v & 0x8000 else v


class Player:
    def __init__(self, data, table=HEADER + PCJR_SKIP, trace=None):
        self.d = data
        self.trace = trace           # pack(): called with (position, opcode)
        self.ch = [[0] * NWORDS for _ in range(5)]
        self.retaddr = 0
        self.running = True
        base = table
        for i in range(4):
            nc = data[base + 2 * i] | data[base + 2 * i + 1] << 8
            self.ch[i][NEXT_CMD] = nc
            if nc:
                self.ch[i][TIME_LEFT] = 1

    def u16(self, a):
        return self.d[a] | self.d[a + 1] << 8

    def clear(self, c):
        for k in (NEXT_CMD, BASE_FREQ, FREQ_DELTA, FREQ, VOLUME, VOLUME_DELTA,
                  INTER_NOTE_PAUSE, TRANSPOSE, HULL_CURVE, HULL_OFFSET,
                  HULL_COUNTER, FREQMOD_TABLE, FREQMOD_OFFSET, FREQMOD_INCR,
                  FREQMOD_MULTIPLIER, FREQMOD_MODULO):
            c[k] = 0

    def execute_cmd(self, ci):
        cur = self.ch[ci]
        c = cur
        if c[NEXT_CMD] == 0:
            return self.check_stopped()
        sp = c[NEXT_CMD]
        guard = 0
        while True:
            guard += 1
            if guard > 100000 or sp >= len(self.d):
                c[TIME_LEFT] = 0
                break
            op = self.d[sp]
            if self.trace:
                self.trace(sp, op)
            sp += 1
            if op >= 0xF8:
                if op == 0xF8:
                    c[HULL_CURVE] = T.HULL_OFFSETS[self.d[sp] // 2]
                    sp += 1
                elif op == 0xF9:
                    k = self.d[sp] // 4
                    c[FREQMOD_TABLE] = T.FREQMOD_OFFSETS[k]
                    c[FREQMOD_MODULO] = T.FREQMOD_LENGTHS[k]
                    sp += 1
                elif op in (0xFA, 0xFD):
                    if op == 0xFD:
                        v = self.u16(sp) // 50
                        sp += 2
                        c = self.ch[v if v < 5 else 4]
                    self.clear(c)
                elif op == 0xFB:
                    sp = self.retaddr
                elif op == 0xFC:
                    off = self.u16(sp)
                    sp += 2
                    self.retaddr = sp
                    sp = off
                elif op == 0xFE:
                    idx = self.d[sp] // 2
                    off = s16(self.u16(sp + 1))
                    sp += 3
                    if idx >= NWORDS:
                        idx = NWORDS - 1
                    if not c[idx]:
                        sp += off
                    else:
                        c[idx] = (c[idx] - 1) & 0xFFFF
                        if c[idx]:
                            sp += off
                elif op == 0xFF:
                    idx = self.d[sp] // 2
                    val = self.u16(sp + 1)
                    sp += 3
                    if idx < NWORDS:
                        c[idx] = val
                    if idx == 0:
                        break
                continue
            while True:
                dest = self.ch[(op >> 5) & 3]
                if not op & 0x80:
                    tempo = c[TEMPO] or 1
                    k = op & 0x1F
                    c[TIME_LEFT] = (tempo * (T.NOTE_LENGTHS[k] if k < len(T.NOTE_LENGTHS) else 0)) & 0xFFFF
                    note = self.d[sp]
                    sp += 1
                    last = note & 0x80
                    note &= 0x7F
                    if note == 0x7F:
                        break
                else:
                    c[TIME_LEFT] = ((op & 7) << 8) | self.d[sp]
                    sp += 1
                    if op & 0x10:
                        break
                    last = 0
                    note = self.d[sp] & 0x7F
                    sp += 1
                dest[TIME_LEFT] = c[TIME_LEFT]
                dest[NOTE_LENGTH] = (c[TIME_LEFT] - dest[INTER_NOTE_PAUSE]) & 0xFFFF
                note = s16(note + dest[TRANSPOSE])
                while note < 0:
                    note += 12
                octave, note = note // 12, note % 12
                dest[HULL_OFFSET] = 0
                dest[HULL_COUNTER] = 1
                if dest is self.ch[3]:
                    dest[HULL_CURVE] = 196 + note * 12
                    f = (384 - 64 * octave) & 0xFFFF
                else:
                    f = T.PCJR_FREQ_TABLE[note] >> octave
                dest[FREQ] = dest[BASE_FREQ] = f
                if last:
                    break
                op = self.d[sp]
                if self.trace:
                    self.trace(sp, op)
                sp += 1
            break
        if cur[TIME_LEFT]:
            cur[NEXT_CMD] = sp
            return
        cur[NEXT_CMD] = 0
        self.check_stopped()

    def check_stopped(self):
        if not any(self.ch[i][TIME_LEFT] for i in range(4)):
            self.running = False

    def next_freqs(self, ci):
        c = self.ch[ci]
        c[VOLUME] = (c[VOLUME] + c[VOLUME_DELTA]) & 0xFFFF
        c[BASE_FREQ] = (c[BASE_FREQ] + c[FREQ_DELTA]) & 0xFFFF
        if c[FREQMOD_MODULO] > 0:
            c[FREQMOD_OFFSET] = (c[FREQMOD_OFFSET] + c[FREQMOD_INCR]) % c[FREQMOD_MODULO]
        else:
            c[FREQMOD_OFFSET] = 0
        fm = T.FREQMOD_TABLE[c[FREQMOD_TABLE] + (c[FREQMOD_OFFSET] >> 4)]
        fm = fm - 256 if fm > 127 else fm
        c[FREQ] = (int(fm * c[FREQMOD_MULTIPLIER] / 256) + c[BASE_FREQ]) & 0xFFFF
        if c[NOTE_LENGTH]:
            c[NOTE_LENGTH] = (c[NOTE_LENGTH] - 1) & 0xFFFF
            if not c[NOTE_LENGTH]:
                c[HULL_OFFSET] = 16
                c[HULL_COUNTER] = 1
        c[TIME_LEFT] = (c[TIME_LEFT] - 1) & 0xFFFF
        if not c[TIME_LEFT]:
            self.execute_cmd(ci)
        if c[HULL_COUNTER]:
            c[HULL_COUNTER] = (c[HULL_COUNTER] - 1) & 0xFFFF
            if not c[HULL_COUNTER]:
                while True:
                    p = c[HULL_CURVE] + c[HULL_OFFSET] // 2
                    if T.HULLS[p + 1] == -1:
                        c[VOLUME] = T.HULLS[p] & 0xFFFF
                        if T.HULLS[p] == 0:
                            c[VOLUME_DELTA] = 0
                        c[HULL_OFFSET] = (c[HULL_OFFSET] + 4) & 0xFFFF
                    else:
                        c[VOLUME_DELTA] = T.HULLS[p] & 0xFFFF
                        c[HULL_COUNTER] = T.HULLS[p + 1] & 0xFFFF
                        c[HULL_OFFSET] = (c[HULL_OFFSET] + 4) & 0xFFFF
                        break

    def tick(self):
        for i in range(4):
            if self.ch[i][TIME_LEFT]:
                self.next_freqs(i)

    def state(self):
        """(dividers[0..3], attenuations[0..3]): the PCjr output the
        reference's generatePCjrSamples would produce this tick."""
        out = []
        for i in range(4):
            c = self.ch[i]
            on = c[VOLUME] and c[TIME_LEFT]
            out.append((c[FREQ] >> 6, ((65535 - c[VOLUME]) >> 12) if on else 15))
        return out


CAP_TICKS = TICK_HZ * 120             # past this without a repeat: cut
LEVEL = (15, 14, 13, 12, 11, 11, 10, 9, 9, 8, 7, 7, 6, 5, 5, 0)   # vgm2ay.sn_to_ay_level
NOISE_AY = (9, 18, 31)                # white noise, rates 0-2 (36 clamped to 31)
NOISE_TONE = (134, 268, 536)          # periodic noise as a tone: shift / 15
TONE_AY = (1, 0, 2)                    # SFX-CENTRE: tone voice -> AY channel
NOISE_ORDER = (1, 2, 0)                # the noise voice: first free B, C, A


def ay_period(p):
    """SN tone period (0 = 0x400) -> AY period: p x 2,000,000 / 3,579,545
    as the Z80 computes it, (p x 143 + 128) >> 8 (within one count of
    vgm2ay's exact rounding)."""
    return ((p or 0x400) * 143 + 128) >> 8


def ay_regs(st):
    """The 14 AY registers for one player state (Player.state()) - vgm2ay's
    SN76489.to_ay rules in the integer form the Z80 player uses, with the
    effects' own channel order (SFX-CENTRE, owner 2026-11-25: the CPC pans
    A left, B centre, C right): tone voice i -> AY channel TONE_AY[i] (0 ->
    B, 1 -> A, 2 -> C); the noise voice takes the first free of B, C, A,
    else replaces the quietest tone (ties in the same order) when at least
    as loud.  The music (tools/vgm2ay.py) keeps tone i -> channel i."""
    ay = [0] * 14
    mixer = 0x3F
    chan = [None, None, None]
    for i in range(3):
        p, att = st[i]
        p &= 0x3FF
        if att < 15 and (p == 0 or p >= 6):            # <= 20 kHz
            chan[TONE_AY[i]] = ("tone", ay_period(p), att)
    p3, att3 = st[3]
    if att3 < 15:
        n = p3 & 7
        r = n & 3
        p2 = st[2][0] & 0x3FF
        if n & 4:
            per = NOISE_AY[r] if r < 3 else max(1, min(31, ay_period(p2)))
            extra = ("noise", per, att3)
        else:
            per = NOISE_TONE[r] if r < 3 else min(4095, (((p2 or 0x400) * 2145 + 128) >> 8))
            extra = ("tone", per, att3)
        free = [c for c in NOISE_ORDER if chan[c] is None]
        if free:
            chan[free[0]] = extra
        else:
            q = max(NOISE_ORDER, key=lambda c: chan[c][2])
            if att3 <= chan[q][2]:
                chan[q] = extra
    for c, vo in enumerate(chan):
        if vo is None:
            continue
        kind, per, att = vo
        if kind == "tone":
            ay[2 * c] = per & 0xFF
            ay[2 * c + 1] = per >> 8
            mixer &= ~(1 << c)
        else:
            ay[6] = per
            mixer &= ~(8 << c)
        ay[8 + c] = LEVEL[att]
    ay[7] = mixer
    return ay


def out_loop(states):
    """A sound still running at the cap whose state never repeated exactly
    (a hull or modulation phase drifts): the longest periodic tail of its
    OUTPUT (KMP on the reversed sequence).  -> (loop tick, ticks kept: one
    period after it)."""
    r = states[::-1]
    n = len(r)
    pi = [0] * n
    best = None
    for i in range(1, n):
        k = pi[i - 1]
        while k and r[i] != r[k]:
            k = pi[k - 1]
        if r[i] == r[k]:
            k += 1
        pi[i] = k
        per = (i + 1) - k
        if k and (i + 1) >= 2 * per:
            best = (i + 1, per)          # a tail of i+1 ticks, period per
    if best is None:
        return None, n
    ln, per = best
    a = n - ln                           # the periodic tail starts here
    return a, a + per


def render(data):
    """-> (frames, loop_frame): 14-byte AY register sets at 300 Hz.  The
    player's whole state (every channel word, the return address) is
    remembered per tick; the first repeat is a loop (frames from the
    repeated tick on replay forever), else the sound ends when no channel
    has time left (the reference's check_stopped)."""
    p = Player(bytes(data) + bytes(16))
    seen, states = {}, []
    loop_tick = None
    while p.running and len(states) < CAP_TICKS:
        p.tick()
        key = (tuple(tuple(c) for c in p.ch), p.retaddr)
        if key in seen:
            loop_tick = seen[key]
            break
        seen[key] = len(states)
        states.append(p.state())
    if loop_tick is None and p.running:
        loop_tick, nt = out_loop(states)
        del states[nt:]
    nt = len(states)
    nf = max(1, (nt * FRAME_HZ + TICK_HZ - 1) // TICK_HZ)
    frames = []
    for k in range(nf):
        st = states[min(nt - 1, k * TICK_HZ // FRAME_HZ)] if nt else None
        frames.append(bytes(ay_regs(st)) if st else bytes(ay_regs([(0, 15)] * 4)))
    loop_frame = None
    if loop_tick is not None:
        loop_frame = min(nf - 1, (loop_tick * FRAME_HZ + TICK_HZ - 1) // TICK_HZ)
    else:
        frames.append(bytes(ay_regs([(0, 15)] * 4)))      # silence at the end
    return frames, loop_frame


def _oplen(op, d, x):
    """Bytes of the command at x (the opcode included)."""
    if op >= 0xF8:
        return {0xF8: 2, 0xF9: 2, 0xFA: 1, 0xFB: 1, 0xFC: 3, 0xFD: 3,
                0xFE: 4, 0xFF: 4}[op]
    if not op & 0x80:
        return 2
    return 2 if op & 0x10 else 3


def _run_all(data, table, trace, cap=TICK_HZ * 600):
    p = Player(bytes(data) + bytes(16), table, trace)
    seen = set()
    for t in range(cap):
        if not p.running:
            break
        p.tick()
        key = (tuple(tuple(c) for c in p.ch), p.retaddr)
        if key in seen:
            break
        seen.add(key)
    return p


def valid(data):
    """A PCjr program whose channel starts all lie inside the resource, past
    the table (sounds 4 and 119 are not: text / stray words there - the
    reference would read past the data, undefined; they ship silent)."""
    d = bytes(data)
    tab = HEADER + PCJR_SKIP
    for i in range(4):
        o = d[tab + 2 * i] | d[tab + 2 * i + 1] << 8
        if o and not (tab + 8 <= o < len(d)):
            return False
    return True


def pack(data):
    """The PCjr program, compacted: [4 x u16 channel starts] then only the
    commands the player executes (traced to the end, or to the first repeat
    of its whole state), in their order, the gaps (the speaker program,
    unused data) removed.  Relocated: the channel starts and 0xFC call
    targets (absolute) and 0xFE loop jumps (relative).  Offsets in the
    result are from its first byte."""
    d = bytes(data)
    ev = {}
    _run_all(d, HEADER + PCJR_SKIP, lambda x, op: ev.setdefault(x, op))
    keep = set()
    for x, op in ev.items():
        keep.update(range(x, x + _oplen(op, d, x)))
        if op == 0xFF and d[x + 1] // 2 in (NEXT_CMD,):
            raise ValueError(f"set-parameter writes next_cmd at {x}")
        if op == 0xFE and d[x + 1] // 2 == NEXT_CMD:
            raise ValueError(f"a loop counter on next_cmd at {x}")
    tab = HEADER + PCJR_SKIP
    keep -= set(range(tab, tab + 8))
    new, out = {}, bytearray(8)
    for x in sorted(keep):
        new[x] = len(out)
        out.append(d[x])
    for i in range(4):
        o = d[tab + 2 * i] | d[tab + 2 * i + 1] << 8
        # a start never executed (a channel cleared by another before its
        # first tick) stays NONZERO: the channel still counts its one tick
        n = (new[o] if o in new else 8) if o else 0
        out[2 * i:2 * i + 2] = bytes((n & 0xFF, n >> 8))
    for x, op in ev.items():
        if op == 0xFC:
            t = d[x + 1] | d[x + 2] << 8
            n = new.get(t, 0)
            out[new[x] + 1:new[x] + 3] = bytes((n & 0xFF, n >> 8))
        elif op == 0xFE:
            rel = s16(d[x + 2] | d[x + 3] << 8)
            t = x + 4 + rel
            nrel = (new[t] - (new[x] + 4)) if t in new else 0
            out[new[x] + 2:new[x] + 4] = bytes((nrel & 0xFF, (nrel >> 8) & 0xFF))
    return bytes(out)


def same_run(data, packed, ticks=TICK_HZ * 120):
    """The packed program against the original, tick by tick: every
    channel's freq, volume and time left.  -> the first differing tick or
    None."""
    a = Player(bytes(data) + bytes(16))
    b = Player(bytes(packed) + bytes(16), 0)
    for t in range(ticks):
        if not a.running and not b.running:
            return None
        a.tick()
        b.tick()
        for i in range(4):
            for k in (FREQ, VOLUME, TIME_LEFT):
                if a.ch[i][k] != b.ch[i][k]:
                    return t
    return None


def sound_data(nr):
    rooms, offs = sndlen.sound_table()
    return sndlen.resource(rooms[nr], offs[nr])


def main(argv):
    if argv and argv[0] == "--trace":
        nr = int(argv[1])
        n = int(argv[2]) if len(argv) > 2 else 60
        p = Player(sound_data(nr))
        for t in range(n):
            p.tick()
            print(t, p.state())
            if not p.running:
                break
        return 0
    if argv and argv[0] == "--list":
        import aymus
        rooms, offs = sndlen.sound_table()
        tot = 0
        for nr in range(120):
            d = sndlen.resource(rooms[nr], offs[nr])
            if d is None:
                continue
            fr, lp = render(d)
            b = len(aymus.encode_track(fr, lp))
            tot += b
            print(f"sound {nr:3d}: {len(fr):6d} frames ({len(fr) / FRAME_HZ:6.2f} s)"
                  f"{' loop@%d' % lp if lp is not None else '':12s} {b:6d} B")
        print(f"total {tot} B")
        return 0
    print(__doc__)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
