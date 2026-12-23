#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 asic79
# SPDX-License-Identifier: GPL-3.0-or-later
"""Convert a Tandy 1000 VGM (VGZ) soundtrack track to AY-3-8912 register frames.

The DOS EGA release (the port's canonical data) carries only PC-speaker beeps;
the Tandy 1000 release carries a real 3-voice PSG rendition on an SN76489-family
chip (NCR7496).  That chip and the CPC's AY-3-8912 are register-level cousins
(three tone channels, one noise channel, 4-bit volume each), so the conversion
is a register remap, not a resampler.

Reference: references/tandy-audio-conversion.md.  This script is the
"reference carries the value" half of the audio work: it produces the AY
register frames the Z80 replayer will later consume.

Input: a .vgz (gzip'd VGM) in data/music_tandy/.
Output: a .bin of dense AY register frames (14 bytes per frame, at the game's
150 Hz by default - tools/musrate.py; --rate N for another, 50 = the PoC) plus a
sidecar .json with the track metadata (name, total frames, loop point in
frames, the per-frame register layout).

Usage:
    python3 tools/vgm2ay.py "data/music_tandy/01.vgz" [-o outdir]
    python3 tools/vgm2ay.py --all                        # convert every track
    python3 tools/vgm2ay.py <file> --wav out.wav         # synthesize for a listen
"""

import gzip
import json
import math
import os
import struct
import sys

SN_CLK = 3579545.0          # NCR7496 / SN76489 clock (from the VGM header)
AY_CLK = 1000000.0          # CPC AY-3-8912 clock (1 MHz)
FRAME_HZ = 50.0             # the default output rate (the 50 Hz PoC player)
SAMPLE_HZ = 44100.0         # VGM wait commands are sample-accurate at 44.1 kHz
SPF = int(SAMPLE_HZ / FRAME_HZ)          # samples per AY frame at 50 Hz (882)
AY_REGS = 14

# 2026-11-20 (SOUND-MUSIC-QUALITY, "pin down the converter"): the chip
# models follow MAME 0.289's source, the emulator every capture uses:
# - NCR8496 (src/devices/sound/sn76496.cpp): tone f = clk/(32*N), N = 0 ->
#   0x400; noise shift rate clk/512, /1024, /2048 (rates 0-2) or tone 2's
#   own frequency (rate 3); periodic noise (reg 6 bit 2 = 0) pulses once
#   every 15 shifts -> a pitched voice at shift/15; 2 dB per attenuation
#   step; power-up period 0x400 (MAME's device_reset) - but SILENT
#   (attenuation 15), not MAME's full volume: see SN76489.__init__.
# - AY-3-8910 levels (src/devices/sound/ay8910.cpp, the active ay8910_param:
#   r_up 800000, r_down 8000000, 16 measured resistances, build_single_table
#   with level 0 = off, load 1000 ohms).
_AY_RES = (15950, 15350, 15090, 14760, 14275, 13620, 12890, 11370,
           10600, 8590, 7190, 5985, 4820, 3945, 3017, 2345)


def _ay_levels(rl=1000.0, r_up=800000.0, r_down=8000000.0):
    t = []
    for j, r in enumerate(_AY_RES):
        rt = 1.0 / r_down + 1.0 / rl + 1.0 / r
        rw = 1.0 / r
        if j:
            rw += 1.0 / r_up
            rt += 1.0 / r_up
        t.append(rw / rt)
    lo, hi = min(t), max(t)
    return [(v - lo) / (hi - lo) for v in t]   # 0 = off .. 1 = level 15


AY_LEVELS = _ay_levels()


def sn_to_ay_level(atten):
    """SN attenuation (2 dB steps, 15 = off) -> the AY level whose amplitude
    is nearest in dB."""
    if atten >= 15:
        return 0
    want = -2.0 * atten
    best = min(range(1, 16),
               key=lambda k: abs(20.0 * math.log10(AY_LEVELS[k]) - want))
    return best


def _u32(buf, off):
    return struct.unpack_from("<I", buf, off)[0]


def load_vgm(path):
    raw = gzip.open(path, "rb").read() if path.endswith(".vgz") \
        else open(path, "rb").read()
    assert raw[:4] == b"Vgm ", f"{path}: not a VGM file"
    hdr = {
        "eof": _u32(raw, 4),
        "version": _u32(raw, 8),
        "sn_clk": _u32(raw, 0x0C),
        "gd3": _u32(raw, 0x14),
        "total": _u32(raw, 0x18),
        "loop": _u32(raw, 0x1C),
        "loop_samp": _u32(raw, 0x20),
        "rate": _u32(raw, 0x24),
        "data_off": _u32(raw, 0x34),
    }
    # The declared data offset is unreliable in these NewRisingSun VGMs
    # (field reads 0x4C while the data actually begins at 0x80).  Resolve it
    # robustly: the first candidate from which the stream parses cleanly.
    for cand in (hdr["data_off"], 0x80, 0x40, 0x0C):
        if 0 < cand < len(raw) and raw[cand] != 0 and _parses(raw, cand):
            hdr["data_start"] = cand
            break
    else:
        raise ValueError(f"{path}: could not locate VGM data")
    return raw, hdr


def _valid_cmd(c):
    """True if c is a valid VGM command byte (not a data byte, not padding)."""
    return (c == 0x4F or c == 0x50 or 0x51 <= c <= 0x5F
            or c in (0x61, 0x62, 0x63, 0x66, 0x67)
            or 0x70 <= c <= 0x7F or 0x80 <= c <= 0x8F
            or 0x90 <= c <= 0x95 or 0xA0 <= c <= 0xBF
            or 0xC0 <= c <= 0xFF)


def _parses(raw, start):
    """True if the command stream from `start` walks cleanly to the end marker
    (0x66) or the end of the slice, with no invalid command bytes."""
    d = raw[start:]
    i = 0
    while i < len(d):
        c = d[i]
        if c == 0x66:
            return True
        if not _valid_cmd(c):
            return False
        n = _cmd_len(d, i)
        if n < 0:
            return False
        i += n
    return True


def _cmd_len(d, i):
    """Length in bytes of the command at d[i]; -1 if malformed."""
    c = d[i]
    if c == 0x50:                      # SN76489 write
        return 2
    if c in (0x62, 0x63, 0x66):        # wait 735 / wait 882 / end
        return 1
    if c == 0x61:                      # wait n (u16 LE)
        return 3 if i + 2 < len(d) else -1
    if c == 0x67:                      # data block: u32 size + u32 type + data
        if i + 8 > len(d):
            return -1
        sz = struct.unpack_from("<I", d, i + 1)[0]
        return 9 + sz
    if 0x70 <= c <= 0x7F:              # wait 1..16 samples
        return 1
    if 0x51 <= c <= 0x5F:              # YM2413 write (2 bytes) - not expected
        return 3
    if 0x80 <= c <= 0x8F:              # YM2612 port 0 (2 bytes) - not expected
        return 3
    if 0x90 <= c <= 0x95:              # DAC control - not expected
        return 5
    if 0xA0 <= c <= 0xBF:              # YM2612 port 1 (2 bytes) - not expected
        return 3
    if 0xC0 <= c <= 0xDF:              # wait (c&0x1F)+2 samples
        return 1
    if 0xE0 <= c <= 0xFF:              # wait (c&0x1F)+1 samples
        return 1
    return 1                            # unknown/reserved: skip one byte


def _wait_samples(c):
    if c == 0x62:
        return 735
    if c == 0x63:
        return 882
    if 0x70 <= c <= 0x7F:
        return (c & 0x0F) + 1
    if 0xC0 <= c <= 0xDF:
        return (c & 0x1F) + 2
    if 0xE0 <= c <= 0xFF:
        return (c & 0x1F) + 1
    return 0


class SN76489:
    """NCR8496 (Tandy) register file, MAME's semantics, and the AY mapping.

    Registers 0-2 = tone periods (10-bit), 3 = noise, 4-7 = attenuation.
    A tone period is written in two bytes: a latch (bit7 set, reg in bits 6-4,
    low 4 data bits) followed by a data byte (bit7 clear, high 6 data bits).
    """

    def __init__(self, home=(0, 1, 2)):
        self.home = home               # PERC-B: SN tone i -> AY channel home[i]
        self.period = [0, 0, 0]        # 10-bit tone registers (0 -> 0x400)
        # power-up SILENT (owner decision 2026-11-20): a real Tandy's BIOS
        # silences the chip at boot and the captures hold only the game's
        # writes - MAME's full-volume reset (marked "needs testing" in its
        # source) made Hare Krishna's never-written tones 1/2 drone at 109 Hz
        self.atten = [15, 15, 15, 15]
        self.noise = 0                 # reg 6: bit 2 white, bits 0-1 rate
        self._pending = None
        self.conflicts = 0             # frames where a voice had no channel

    def write(self, b):
        if b & 0x80:
            reg = (b >> 4) & 0x07
            data = b & 0x0F
            if reg in (0, 2, 4):
                ch = reg >> 1
                self.period[ch] = (self.period[ch] & 0x3F0) | data
                self._pending = ch
            elif reg == 6:
                self.noise = data
                self._pending = None
            else:                       # 1, 3, 5, 7 = attenuation
                self.atten[reg >> 1] = data
                self._pending = None
        else:                           # second byte of a tone period
            if self._pending is not None:
                ch = self._pending
                self.period[ch] = (self.period[ch] & 0x0F) | ((b & 0x3F) << 4)
                self._pending = None

    def tone_hz(self, ch):
        return SN_CLK / (32.0 * (self.period[ch] or 0x400))

    def noise_shift_hz(self):
        r = self.noise & 0x03
        return self.tone_hz(2) if r == 3 else SN_CLK / (512.0 * (1 << r))

    def voices(self):
        """The audible voices: [(kind, hz, atten, sn_channel)] - kind 'tone'
        (a tone, or periodic noise = a pitched voice at shift/15) or 'noise'
        (white noise at the shift rate)."""
        v = []
        for ch in range(3):
            f = self.tone_hz(ch)
            if self.atten[ch] < 15 and f <= 20000.0:
                v.append(("tone", f, self.atten[ch], ch))
        if self.atten[3] < 15:
            if self.noise & 0x04:
                v.append(("noise", self.noise_shift_hz(), self.atten[3], 3))
            else:
                v.append(("tone", self.noise_shift_hz() / 15.0, self.atten[3], 3))
        return v

    def to_ay(self):
        """One AY register set.  SN tone channel i -> AY channel home[i].
        PERC-B (owner 2026-12-21): the white noise - the percussion - always
        sounds on channel B (the centre); the tone on B moves to a free
        channel (C, then A) while it does.  With no free channel the
        QUIETEST tone is dropped if the noise is at least as loud (the B
        tone takes its channel), else the noise is dropped.  Periodic noise
        (a pitched voice; no Zak track has it) takes a channel whose tone is
        silent (C, B, A), else replaces the quietest tone the same way.
        Never AY tone + noise on one channel (the AY combines them).  The
        count of frames with a dropped voice is self.conflicts."""
        ay = [0] * AY_REGS
        mixer = 0x3F                     # all tones and noises off (bits 6/7 = 0: port A input)
        chan = [None, None, None]        # AY channel -> voice
        extra = None
        for vo in self.voices():
            if vo[3] < 3:
                chan[self.home[vo[3]]] = vo
            else:
                extra = vo
        if extra is not None and extra[0] == "noise":
            if chan[1] is None:
                chan[1] = extra
            else:
                free = [c for c in (2, 0) if chan[c] is None]
                if free:
                    chan[free[0]] = chan[1]
                    chan[1] = extra
                else:
                    self.conflicts += 1
                    q = max((2, 1, 0), key=lambda c: chan[c][2])   # quietest = most attenuated
                    if extra[2] <= chan[q][2]:
                        chan[q] = chan[1]
                        chan[1] = extra
        elif extra is not None:
            free = [c for c in (2, 1, 0) if chan[c] is None]
            if free:
                chan[free[0]] = extra
            else:
                self.conflicts += 1
                q = max((2, 1, 0), key=lambda c: chan[c][2])   # quietest = most attenuated
                if extra[2] <= chan[q][2]:
                    chan[q] = extra
        for c, vo in enumerate(chan):
            if vo is None:
                continue
            kind, hz, att, _src = vo
            if kind == "tone":
                p = max(1, min(4095, round(AY_CLK / (16.0 * hz))))
                ay[2 * c] = p & 0xFF
                ay[2 * c + 1] = p >> 8
                mixer &= ~(1 << c)
            else:
                ay[6] = max(1, min(31, round(AY_CLK / (16.0 * hz))))
                mixer &= ~(8 << c)
            ay[8 + c] = sn_to_ay_level(att)
        ay[7] = mixer
        return ay


def perc_home(sn_states):
    """PERC-B: the SN tones' AY channels for one track.  The tone sounding
    least often with the white noise goes on B, the noise's channel (ties:
    SN tone 1, then 2, then 0); the other two keep their order on A, C.  A
    track without white noise keeps the identity."""
    withn = [0, 0, 0]
    for v in sn_states:
        if any(k == "noise" for k, _hz, _a, _c in v):
            for k, _hz, _a, c in v:
                if c < 3:
                    withn[c] += 1
    if not any(any(k == "noise" for k, *_ in v) for v in sn_states):
        return (0, 1, 2)
    b = min((1, 2, 0), key=lambda i: withn[i])
    rest = [i for i in range(3) if i != b]
    home = [0, 0, 0]
    home[b], home[rest[0]], home[rest[1]] = 1, 0, 2
    return tuple(home)


def convert(path, rate_hz=FRAME_HZ):
    """AY register frames sampled at rate_hz (the SN state at each frame
    time).  Returns (meta, frames).  Two passes: the SN voices of every
    frame (perc_home's layout), then the AY frames with it."""
    states = []
    _walk(path, rate_hz, SN76489(), lambda sn: states.append(sn.voices()))
    home = perc_home(states)
    frames = []                          # list of 14-byte AY register sets
    sn, hdr, spf = _walk(path, rate_hz, SN76489(home), lambda sn: frames.append(sn.to_ay()))
    meta = {
        "source": os.path.basename(path),
        "sn_clk": hdr["sn_clk"],
        "total_samples": hdr["total"],
        "loop_field": hdr["loop"],
        "loop_samples": hdr["loop_samp"],
        "frame_rate": rate_hz,
        "frames": len(frames),
        "duration_s": round(len(frames) / rate_hz, 2),
        "voice_conflict_frames": sn.conflicts,
        # the VGM loop point as a frame index (None = no loop: restart at 0).
        # The PoC player still wraps to frame 0 - the loop-aware player is
        # part of the format / player work (SOUND-MUSIC-QUALITY A/B).
        "loop_frame": (int((hdr["total"] - hdr["loop_samp"]) / spf)
                       if hdr["loop_samp"] else None),
    }
    return meta, frames


def _walk(path, rate_hz, sn, emit):
    """Play the VGM's writes into sn, calling emit(sn) at every frame time.
    Returns (sn, hdr, spf)."""
    spf = SAMPLE_HZ / rate_hz
    raw, hdr = load_vgm(path)
    start = hdr["data_start"]
    d = raw[start:hdr["eof"] if hdr["eof"] else len(raw)]
    samples = 0
    next_t = spf                         # the next frame's sample time
    i = 0
    while i < len(d):
        c = d[i]
        if c == 0x50:
            sn.write(d[i + 1])
            i += 2
            continue
        if c == 0x61:
            w = struct.unpack_from("<H", d, i + 1)[0]
            i += 3
        elif c in (0x62, 0x63) or 0x70 <= c <= 0x7F or 0xC0 <= c <= 0xFF:
            w = _wait_samples(c)
            i += 1
        elif c == 0x66:                  # end of sound data
            break
        elif c == 0x67:                  # data block: skip
            sz = struct.unpack_from("<I", d, i + 1)[0]
            i += 9 + sz
            continue
        else:                            # unexpected chip block: skip by length
            i += _cmd_len(d, i)
            continue
        # advance the sample clock: one frame at every spf-sample edge, the
        # state then = every write before it
        samples += w
        while next_t <= samples:
            emit(sn)
            next_t += spf
    # flush a trailing partial frame so the frame count reflects the duration
    if samples > next_t - spf:
        emit(sn)
    return sn, hdr, spf


def compact_frames(frames):
    """Delta-encode the frames: per frame, a count byte then that many
    (register, value) byte pairs, deltas vs the previous frame (frame 0 =
    all registers zero).  The replayer zeroes the AY once, then writes only
    the changed registers each 50 Hz tick."""
    out = bytearray()
    prev = [0] * AY_REGS
    for fr in frames:
        changed = [i for i in range(AY_REGS) if fr[i] != prev[i]]
        out.append(len(changed))
        for i in changed:
            out.append(i)
            out.append(fr[i])
        prev = list(fr)
    return bytes(out)


def write_ay(frames, out_bin):
    with open(out_bin, "wb") as f:
        for ay in frames:
            f.write(bytes(ay))


def synth_wav(frames, out_wav, vol_scale=0.3):
    """Synthesize the AY register frames to a WAV for a listen-check.
    vol_scale=0.3 keeps the 3-channel sum under full scale (no clipping)."""
    import wave
    w = wave.open(out_wav, "w")
    w.setnchannels(1)
    w.setsampwidth(2)
    w.setframerate(int(SAMPLE_HZ))
    out = bytearray()
    phase = [0.0, 0.0, 0.0]        # continuous phase per tone channel
    for ay in frames:
        for s in range(SPF):
            v = 0.0
            for ch in range(3):
                p = ay[2 * ch] | (ay[2 * ch + 1] << 8)
                vol = ay[8 + ch] & 0x0F
                if p and vol:
                    f = AY_CLK / (16.0 * p)
                    phase[ch] = (phase[ch] + f / SAMPLE_HZ) % 1.0
                    v += (1.0 if phase[ch] < 0.5 else -1.0) * (vol / 15.0)
            v = max(-1.0, min(1.0, v * vol_scale))
            out += struct.pack("<h", int(v * 32767))
    w.writeframes(bytes(out))
    w.close()


def main(argv):
    wav = argv[argv.index("--wav") + 1] if "--wav" in argv else None
    # MUSIC-150HZ (owner 2026-11-26): the command line defaults to the game's
    # rate (tools/musrate.py MUS_HZ = 150); --rate N for another (50 = the PoC)
    import musrate
    rate = float(argv[argv.index("--rate") + 1]) if "--rate" in argv else float(musrate.MUS_HZ)
    skip = {argv[argv.index(k) + 1] for k in ("--wav", "--rate") if k in argv}
    positional = [a for a in argv if not a.startswith("-") and a not in skip]
    if "--all" in argv:
        import glob
        paths = sorted(glob.glob("data/music_tandy/*.vgz"))
    elif positional:
        paths = [positional[0]]
    else:
        print(__doc__)
        return 1
    outdir = "build/ay"
    os.makedirs(outdir, exist_ok=True)
    summary = []
    for p in paths:
        meta, frames = convert(p, rate)
        stem = os.path.splitext(os.path.basename(p))[0]
        safe = "".join(c if c.isalnum() else "_" for c in stem)
        binp = os.path.join(outdir, safe + ".ay.bin")
        write_ay(frames, binp)
        with open(binp + ".json", "w") as f:
            json.dump(meta, f, indent=2)
        compact = compact_frames(frames)
        cbin = os.path.join(outdir, safe + ".ayc.bin")
        with open(cbin, "wb") as f:
            f.write(compact)
        meta["compact_bytes"] = len(compact)
        if wav and len(paths) == 1:
            synth_wav(frames, wav)
            meta["wav"] = wav
        summary.append(meta)
        print(f"{meta['source']:48s} frames={meta['frames']:5d} "
              f"{meta['duration_s']:6.2f}s  loop_field={meta['loop_field']:#x} "
              f"loop_samp={meta['loop_samples']} conflicts={meta['voice_conflict_frames']}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
