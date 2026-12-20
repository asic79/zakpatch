# SPDX-FileCopyrightText: 2026 asic79
# SPDX-License-Identifier: GPL-3.0-or-later

"""TANDY-EXTRACT (2026-12-20): the Tandy 1000 music and sound, from the DOS
release's own driver.  The owner's dos/zak.exe carries the game's sound
driver; this tool loads the EXE image (relocated), and runs that driver's
timer interrupt (0xBB9A, 1193182 / 5041 = 236.69 Hz) once per tick in an
8086 interpreter (tools/x86.py), with a stand-in for the game's data
segment that holds only what the driver reads: the Tandy flag and the
sound's far pointer.  The sound is queued the way the game queues one
(driver ds:0x10 = 4 x id); every write to port 0xC0 (the Tandy's SN76496)
is kept, per tick.  No ScummVM model, no recording: the chip writes are
the original program's.

    tools/tandydrv.py tracks OUTDIR                the twelve music tracks
                                                   (tools/tandy_tracks.json)
                                                   as OUTDIR/NN.vgz
    tools/tandydrv.py vgm ID OUT.vgz [--ticks N]   one sound as a VGM file
    tools/tandydrv.py trace ID [TICKS]             per-tick chip writes

A tick is 186 samples of the VGM's 44.1 kHz clock (the Tandy timer at
236.7 Hz); the sound is queued before tick 0, and the driver starts it at
the end of that interrupt, so its first writes are at tick 1.
"""
import gzip
import pathlib
import struct
import sys

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import x86  # noqa: E402

ROOT = pathlib.Path(__file__).resolve().parent.parent
EXE = ROOT / "dos" / "zak.exe"
BASE = 0x1000           # load segment of the image
GAME = 0x8000           # the stand-in game data segment
STUB = 0x9000           # the previous int 8 handler: an IRET
RES = 0xA000            # the sound resource
ISR = 0xBB9A            # the driver's timer interrupt (image offset, CS = BASE)
SAVED_DS = 0xBB34       # cs: the game's DS the ISR loads into ES
OLD_INT8 = 0xBB30       # cs: the far pointer it chains to
DRV_DS = 0x0FD5         # the driver's data segment (image paragraph)
TANDY_FLAG = 0x26F6     # es: non-zero = Tandy / PCjr sound (else speaker)
SND_PTR = 0xDC86        # es: far pointers to the sound resources, 4 x id
QUEUE = 0x10            # ds: the sound the next interrupt starts (4 x id)
CURRENT = 0x04          # ds: the playing sound (4 x id), 0 = none
TICK_SAMPLES = 186      # 44100 / 236.69 Hz, as the Tandy captures hold it
SN_CLK = 3579545
# The sentinel return address of the emulated interrupt.
RET_CS, RET_IP = STUB, 0x0010


def load(exe=EXE):
    b = pathlib.Path(exe).read_bytes()
    if b[:2] != b"MZ":
        raise SystemExit(f"tandydrv: {exe}: not an MZ executable")
    last, pages, nrel, hdr = struct.unpack_from("<4H", b, 2)
    relo = struct.unpack_from("<H", b, 0x18)[0]
    size = (pages - 1) * 512 + (last or 512) - hdr * 16
    img = bytearray(b[hdr * 16:hdr * 16 + size])
    for i in range(nrel):
        off, seg = struct.unpack_from("<2H", b, relo + 4 * i)
        a = seg * 16 + off
        v = (img[a] | img[a + 1] << 8) + BASE
        img[a], img[a + 1] = v & 0xFF, (v >> 8) & 0xFF
    return img


class Driver:
    def __init__(self, sound, img=None):
        img = img if img is not None else load()
        m = bytearray(1 << 20)
        m[BASE * 16:BASE * 16 + len(img)] = img
        self.m = m
        self.cpu = c = x86.CPU(m)
        self.ds = BASE + DRV_DS
        # the driver's own pointers: the game's DS and the chained handler
        c.ww(BASE, SAVED_DS, GAME)
        c.ww(BASE, OLD_INT8, 0x0000)
        c.ww(BASE, OLD_INT8 + 2, STUB)
        m[STUB * 16] = 0xCF                   # iret
        c.ww(GAME, TANDY_FLAG, 1)
        self.unknown_reads = set()
        self.writes = []
        c.outp = self._out
        c.inp = lambda port: 0
        # the stack: its own segment below the stub
        c.s[2], c.r[4] = 0x7000, 0xFFF0
        self.res = bytes(sound)

    def _out(self, port, val):
        if port == 0xC0:
            self.writes.append(val)

    def queue(self, sid):
        c = self.cpu
        n = len(self.res)
        self.m[RES * 16:RES * 16 + n] = self.res
        c.ww(GAME, SND_PTR + 4 * sid, 0x0000)
        c.ww(GAME, SND_PTR + 4 * sid + 2, RES)
        c.ww(self.ds, QUEUE, 4 * sid)

    def playing(self):
        return self.cpu.rw(self.ds, CURRENT) != 0 or self.cpu.rw(self.ds, QUEUE) != 0

    def tick(self):
        """One timer interrupt -> the bytes written to port 0xC0."""
        c = self.cpu
        self.writes = []
        c.push(c.f)
        c.push(RET_CS)
        c.push(RET_IP)
        c.s[1], c.ip = BASE, ISR
        c.run(lambda cpu: cpu.s[1] == RET_CS and cpu.ip == RET_IP, limit=2_000_000)
        return self.writes


def sound_resource(sid):
    """The sound's resource bytes as the game holds them (tools/sndlen.py)."""
    import sndlen
    rooms, offs = sndlen.sound_table()
    r = sndlen.resource(rooms[sid], offs[sid])
    if r is None:
        raise SystemExit(f"tandydrv: sound {sid} not in the index")
    return r


def render(sid, max_ticks, exe=EXE):
    """-> [writes per tick] from tick 0 (the queueing interrupt) until the
    driver has no sound (plus that tick), or max_ticks."""
    d = Driver(sound_resource(sid), load(exe))
    d.queue(sid)
    out = []
    while len(out) < max_ticks:
        out.append(d.tick())
        if len(out) > 1 and not d.playing():
            break
    return out


def vgm_bytes(ticks, loop_tick=None, end_tick=None):
    """A VGM 1.51 stream (SN76489 at the Tandy's 3.579545 MHz): each tick's
    writes, then a 186-sample wait.  loop_tick: the VGM loop point (that
    tick's first command); end_tick: ticks kept (default all)."""
    end_tick = len(ticks) if end_tick is None else end_tick
    body = bytearray()
    loop_off = None
    for k in range(end_tick):
        if k == loop_tick:
            loop_off = len(body)
        for v in ticks[k]:
            body += bytes((0x50, v))
        body += b"\x61" + struct.pack("<H", TICK_SAMPLES)
    body += b"\x66"
    loop = (end_tick - loop_tick) * TICK_SAMPLES if loop_off is not None else 0
    return vgm_header(end_tick * TICK_SAMPLES, loop, loop_off, len(body)) + bytes(body) + GD3


TRACKS = ROOT / "tools" / "tandy_tracks.json"


def track_vgm(entry, img=None, exe=EXE):
    """One music track (a tools/tandy_tracks.json entry) as VGM bytes: the
    driver's ticks from entry["start_tick"], tick i's writes at sample
    i x 186, cut at entry["samples"] (a last partial wait), and the loop
    point at samples - loop_samples (a wait split there if it falls inside
    a tick)."""
    total, loop = entry["samples"], entry["loop_samples"]
    start = entry["start_tick"]
    n = start + -(-total // TICK_SAMPLES) + 1
    d = Driver(sound_resource(entry["sound"]), img if img is not None else load(exe))
    d.queue(entry["sound"])
    ticks = []
    for _ in range(n):
        ticks.append(d.tick() if d.playing() or not ticks else [])
    ticks = ticks[start:]
    loop_at = total - loop if loop else None
    times = sorted({i * TICK_SAMPLES for i in range(len(ticks)) if i * TICK_SAMPLES < total}
                   | ({loop_at} if loop_at is not None else set()))
    body = bytearray()
    loop_off = None
    for j, t in enumerate(times):
        if t == loop_at:
            loop_off = len(body)
        if t % TICK_SAMPLES == 0:
            for v in ticks[t // TICK_SAMPLES]:
                body += bytes((0x50, v))
        nxt = times[j + 1] if j + 1 < len(times) else total
        w = nxt - t
        while w > 0:
            k = min(w, 0xFFFF)
            body += b"\x61" + struct.pack("<H", k)
            w -= k
    if not loop:
        # a track that does not loop ends with the chip silenced at its
        # last sample (as every capture does - 01 ends before the driver's
        # own end, where the game moves on)
        for v in SILENCE:
            body += bytes((0x50, v))
    body += b"\x66"
    return vgm_header(total, loop if loop_off is not None else 0, loop_off, len(body)) + bytes(body) + GD3


SILENCE = (0x9F, 0xBF, 0xDF, 0xFF)      # the four attenuations at 15

# An empty GD3 tag (11 empty strings) after the data, as in the captures:
# tools/vgm2ay.py's reader ends the data at the EOF field's value (without
# its +4), which there falls inside the tag.
GD3 = b"Gd3 " + struct.pack("<II", 0x100, 22) + bytes(22)


def vgm_header(total, loop_samples, loop_off, body_len):
    """The VGM 1.51 header (0x80 bytes, the data at 0x80 - the layout of the
    Tandy captures, which tools/vgm2ay.py's reader expects)."""
    hdr = bytearray(0x80)
    hdr[0:4] = b"Vgm "
    struct.pack_into("<I", hdr, 0x04, 0x80 + body_len + len(GD3) - 4)
    struct.pack_into("<I", hdr, 0x14, 0x80 + body_len - 0x14)
    struct.pack_into("<I", hdr, 0x08, 0x151)
    struct.pack_into("<I", hdr, 0x0C, SN_CLK)
    struct.pack_into("<I", hdr, 0x18, total)
    if loop_off is not None:
        struct.pack_into("<I", hdr, 0x1C, 0x80 + loop_off - 0x1C)
        struct.pack_into("<I", hdr, 0x20, loop_samples)
    struct.pack_into("<I", hdr, 0x34, 0x80 - 0x34)
    return bytes(hdr)


def tracks(exe=EXE):
    """-> {"NN.vgz": gzip bytes} for every track (deterministic: mtime 0)."""
    import json
    img = load(exe)
    out = {}
    for e in json.loads(TRACKS.read_text())["tracks"]:
        out[f"{e['track']:02d}.vgz"] = gzip.compress(track_vgm(e, img), 9, mtime=0)
    return out


def main(argv):
    if len(argv) == 2 and argv[0] == "tracks":
        od = pathlib.Path(argv[1])
        od.mkdir(parents=True, exist_ok=True)
        for name, b in tracks().items():
            (od / name).write_bytes(b)
            print(f"tandydrv: {od / name}")
        return 0
    if len(argv) >= 2 and argv[0] == "trace":
        sid = int(argv[1])
        n = int(argv[2]) if len(argv) > 2 else 40
        for k, w in enumerate(render(sid, n)):
            print(k, " ".join(f"{v:02X}" for v in w))
        return 0
    if len(argv) >= 3 and argv[0] == "vgm":
        sid, out = int(argv[1]), argv[2]
        n = int(argv[argv.index("--ticks") + 1]) if "--ticks" in argv else 236 * 600
        t = render(sid, n)
        pathlib.Path(out).write_bytes(gzip.compress(vgm_bytes(t), mtime=0))
        print(f"tandydrv: sound {sid}: {len(t)} ticks -> {out}")
        return 0
    print(__doc__)
    return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
