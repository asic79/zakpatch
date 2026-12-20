#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 asic79
# SPDX-License-Identifier: GPL-3.0-or-later
"""MUSIC-TRIGGERS (2026-11-22): every sound's play length, from the DOS data.

The v1/v2 interpreter's sound player (the reference: ScummVM's Player_V2Base,
used for Zak v1 because _game.version <= 2) keeps a sound "running" - what
isSoundRunning reports - until all four of its channels have run out of
commands.  This tool replays ONLY the timing of that player (no audio): the
channel command streams, note lengths, tempo, loops, subroutines and the
channel clears, ticking at the player's 236 Hz, in PCjr / Tandy mode (the
channel table at header + 10).  A sound still running after the cap is
reported as looping (the player's 0xFE loop with a zero counter never ends).

Reads dos/00.lfl (the index: XOR 0xFF, magic 0x0A31) and the sound resources
([u16 size][data], XOR 0xFF) from dos/NN.lfl.  Writes build/snd_len.json:
{id: frames at 50 Hz, or -1 = loops / never ends on its own; absent = no
such sound}.

    tools/sndlen.py [id ...]          (prints a table; default all)
"""
import musrate
import json
import pathlib
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
DOS = ROOT / "dos"
TICK_HZ = 236
CAP_TICKS = TICK_HZ * 600            # 10 minutes: past this = looping
NOTE_LENGTHS = [0, 0, 0, 2, 0, 3, 4, 5, 6, 8, 9, 12, 16, 18, 24, 32, 36, 48, 64]
HEADER = 4                           # GF_OLD_BUNDLE: [size][2 bytes]
PCJR_SKIP = 10                       # the channel table sits at header + 10


def lfl(n):
    return bytes(b ^ 0xFF for b in (DOS / f"{n:02d}.lfl").read_bytes())


def sound_table():
    d = lfl(0)
    assert d[0] | d[1] << 8 == 0x0A31, "00.lfl: not the v1 index"
    p = 2 + 775 + 61 + 61 * 2                     # objects, room digits, rooms
    p += 37 + 37 * 2                              # costumes
    p += 155 + 155 * 2                            # scripts
    rooms = d[p:p + 120]
    offs = [d[p + 120 + 2 * i] | d[p + 121 + 2 * i] << 8 for i in range(120)]
    return rooms, offs


def resource(room, off):
    if room == 0 or room == 0xFF or not (DOS / f"{room:02d}.lfl").exists():
        return None
    f = lfl(room)
    if off + 2 > len(f):
        return None
    size = f[off] | f[off + 1] << 8
    if size < HEADER + PCJR_SKIP + 8 or off + size > len(f):
        return None
    return f[off:off + size]


class Ch:
    __slots__ = ("arr",)

    def __init__(self):
        self.arr = [0] * 26                       # the 50-byte channel_data
                                                  # (+1: a scratch word for an
                                                  # out-of-range parameter)

    @property
    def time_left(self):
        return self.arr[0]


def run(data, cap=CAP_TICKS, cues=None):
    """Ticks until the sound stops, or None if it is still running at cap.
    cues: a list to receive (tick, value) for each channel-0 music_timer
    write (the 0xFF set-parameter 46 - VAR_MUSIC_TIMER's source)."""
    now = [0]
    u16 = lambda a: data[a] | data[a + 1] << 8
    chans = [Ch() for _ in range(5)]
    base = HEADER + PCJR_SKIP
    for i in range(4):
        nc = u16(base + 2 * i)
        chans[i].arr[1] = nc
        if nc:
            chans[i].arr[0] = 1
    retaddr = [0]

    def execute(ci):
        cur = chans[ci]                       # current_channel (restored at end)
        ch = cur                              # 'channel' - 0xFD retargets it
        if ch.arr[1] == 0:
            return
        sp = ch.arr[1]
        guard = 0
        while True:
            guard += 1
            if guard > 100000 or sp >= len(data):
                ch.arr[0] = 0
                ch.arr[1] = 0
                return
            op = data[sp]; sp += 1
            if op >= 0xF8:
                if op in (0xF8, 0xF9):
                    sp += 1
                elif op in (0xFA, 0xFD):
                    if op == 0xFD:                # the reference reassigns its
                        v = u16(sp) // 50; sp += 2   # 'channel' here, and the
                        ch = chans[v if v < 4 else 4]  # rest of the run uses it
                    ch.arr[1] = 0                 # next_cmd and the sound state
                    for k in range(2, 19):
                        ch.arr[k] = 0
                elif op == 0xFB:
                    sp = retaddr[0]
                elif op == 0xFC:
                    off = u16(sp); sp += 2
                    retaddr[0] = sp
                    sp = off
                elif op == 0xFE:
                    idx = min(data[sp] // 2, 25); off = u16(sp + 1); sp += 3
                    if off & 0x8000:
                        off -= 0x10000
                    a = ch.arr
                    if not a[idx]:
                        sp += off
                    else:
                        a[idx] = (a[idx] - 1) & 0xFFFF
                        if a[idx]:
                            sp += off
                elif op == 0xFF:
                    idx = min(data[sp] // 2, 25); val = u16(sp + 1); sp += 3
                    ch.arr[idx] = val
                    if idx == 23 and ch is chans[0] and cues is not None:
                        cues.append((now[0], val))
                    if idx == 0:
                        break                     # 'goto end' with time_left set
                continue
            while True:                           # notes / pauses
                if not op & 0x80:
                    tempo = ch.arr[7] or 1
                    nl = NOTE_LENGTHS[op & 0x1F] if (op & 0x1F) < len(NOTE_LENGTHS) else 0
                    ch.arr[0] = (tempo * nl) & 0xFFFF
                    note = data[sp]; sp += 1
                    last = note & 0x80
                    if (note & 0x7F) == 0x7F:
                        break                     # a pause
                else:
                    ch.arr[0] = ((op & 7) << 8) | data[sp]; sp += 1
                    if op & 0x10:
                        break                     # a pause
                    last = 0
                    sp += 1
                dest = chans[(op >> 5) & 3]
                dest.arr[0] = ch.arr[0]
                if last:
                    break
                op = data[sp]; sp += 1
            break
        if cur.arr[0]:                        # end: channel = current_channel
            cur.arr[1] = sp
        else:
            cur.arr[1] = 0

    t = 0
    while t < cap:
        t += 1
        now[0] = t
        for i in range(4):
            c = chans[i]
            if not c.arr[0]:
                continue
            c.arr[0] -= 1
            if c.arr[0] == 0:
                execute(i)
        if not any(chans[i].arr[0] for i in range(4)):
            return t
    return None


# MUSIC-TRIGGERS: sound id -> Tandy track (build/musbanks.json order),
# matched by length (tools/sndlen.py vs the recordings; HYPOTHESES.md):
# 95 Main Theme, 33 Kazoo, 112 Mars, 32 Mars Door Code, 103 Bad Ending,
# 102 Good Ending, 104 Epilogue.  The other looping tracks are not matched.
TRACK_OF = {95: 0, 33: 1, 112: 4, 32: 8, 103: 9, 102: 10, 104: 11,
            # SFX-DOS (2026-11-24): matched by pitch set (tools/mkfx.py's
            # render vs the track): 96 Hare Krishna Devotee, 49 Inda Glop
            # Oda Krell - both loop, so the length match missed them
            96: 2, 49: 5}


VAR_SCALE = (1193182 / 5041) / 240      # VAR_MUSIC_TIMER = music_timer * f / 240
ENTRY = 7
CUE_BASE = 0xF000                        # the table's window address (page 31)


def table():
    """build/snd_table.bin: 120 x [len lo, len hi, prio, restartable, track+1,
    cue lo, cue hi] (len in 50 Hz frames, 0xFFFF = loops; 0 = no such sound;
    cue = the window address of [count][count x (frame lo, frame hi, var 17
    value)] or 0), then the cue lists.  A mapped sound runs for its
    recording's length, and its cues come from the layout (speaker / PCjr)
    whose length matches the recording, stretched onto it (DREAM-WAIT)."""
    rooms, offs = sound_table()
    tracks = json.loads((ROOT / "build" / "musbanks.json").read_text())["tracks"]
    global PCJR_SKIP
    ents, cuebytes = [], bytearray()
    for sid in range(120):
        res = resource(rooms[sid], offs[sid])
        if res is None:
            ents.append(None)
            continue
        prio, rst = res[HEADER], res[HEADER + 1]
        trk = TRACK_OF.get(sid)
        cues = []
        if trk is not None:
            t = tracks[trk]
            rec = t["frames"] / float(musrate.MUS_HZ)
            ln = 0xFFFF if t["loop_frame"] is not None else max(1, t["frames"] // musrate.SLOTS)
            best = None
            for skip in (2, 10):
                PCJR_SKIP = skip
                c = []
                tk = run(res, cues=c)
                if tk is None:
                    continue
                err = abs(tk / TICK_HZ - rec)
                if best is None or err < best[0]:
                    best = (err, tk, c)
            PCJR_SKIP = 10
            if best:
                _e, tk, c = best
                cues = [(round(a * rec / tk * 50), v) for a, v in c]
        else:
            c = []
            ticks = run(res, cues=c)
            ln = 0xFFFF if ticks is None else max(1, min(0xFFFE, (ticks * 50 + TICK_HZ - 1) // TICK_HZ))
            cues = [((a * 50 + TICK_HZ - 1) // TICK_HZ, v) for a, v in c]
        cues = [(f, int(v * VAR_SCALE)) for f, v in cues][:80]
        if trk is None:                  # SFX-DOS: an effect the cart plays
            import mkfx                  # (its PCjr program: tools/mkfxrom.py)
            if mkfx.valid(res):
                trk = 0x7F               # -> table byte 0x80
        ents.append((ln, prio, rst, trk, cues))
    out = bytearray(ENTRY * 120)
    tail = bytearray()
    for sid, e in enumerate(ents):
        if e is None:
            continue
        ln, prio, rst, trk, cues = e
        cue = 0
        if cues:
            cue = CUE_BASE + ENTRY * 120 + len(tail)
            tail += bytes([len(cues)]) + b"".join(bytes([f & 0xFF, f >> 8, min(v, 255)]) for f, v in cues)
        out[ENTRY * sid:ENTRY * sid + ENTRY] = bytes([ln & 0xFF, ln >> 8, prio, 1 if rst else 0,
                                                      0 if trk is None else trk + 1, cue & 0xFF, cue >> 8])
    blob = bytes(out + tail)
    (ROOT / "build" / "snd_table.bin").write_bytes(blob)
    return blob


def main(argv):
    if argv[1:] == ["--table"]:
        t = table()
        print(f"snd_table: {len(t)} bytes, {sum(1 for i in range(120) if t[ENTRY*i+4])} mapped, "
              f"{sum(1 for i in range(120) if t[ENTRY*i+5] or t[ENTRY*i+6])} with cues")
        return 0
    rooms, offs = sound_table()
    ids = [int(a) for a in argv[1:]] or range(120)
    out = {}
    for sid in ids:
        res = resource(rooms[sid], offs[sid])
        if res is None:
            continue
        ticks = run(res)
        frames = -1 if ticks is None else (ticks * 50 + TICK_HZ - 1) // TICK_HZ
        out[sid] = frames
        print(f"sound {sid:3d}: room {rooms[sid]:2d} {len(res):5d} B  "
              + ("loops / never ends" if frames < 0 else f"{frames:6d} frames ({frames / 50:.1f} s)"))
    if not argv[1:]:
        (ROOT / "build" / "snd_len.json").write_text(json.dumps(out, indent=1) + "\n")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
