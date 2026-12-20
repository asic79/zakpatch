#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 asic79
# SPDX-License-Identifier: GPL-3.0-or-later
"""The CPC music format (SOUND-MUSIC-QUALITY A, 2026-11-20): AY register
frames (tools/vgm2ay.py, 300 Hz) as four per-voice token streams decoded
STRAIGHT FROM ROM - no decompression buffer (the memory rules: ROM first).

Track layout (little-endian):
    +0   4 x [u32 stream start (relative to the track's first byte),
              u16 loop offset (relative to the stream; 0xFFFF = no loop)]
    +24  the four streams: channel A, B, C, then the noise stream
A track may span several 16 KB cart banks: the player turns a LINEAR offset
into bank (offset >> 14) and window address (offset & 0x3FFF), the way
mread already pages banks 2/3.  A stream stays under 64 KB (its references
are 16-bit, relative to the stream's start).
Voice stream items: 0 = period low, 1 = period high, 2 = volume, 3 = the
channel's mixer bits (bit 0 = tone on, bit 1 = noise on).  Noise stream
item: 0 = the noise period (AY reg 6).
Tokens (one stream):
    0x00-0x3F  hold: the values stay for n+1 frames (1..64)
    0x40-0x4F  one frame with a change: low 4 bits = the mask of the items
               that follow (in item order), one byte each
    0x80 K lo hi  replay K tokens of this stream starting at offset hi:lo,
               then continue after this token (references may nest; the
               encoder keeps the depth <= MAX_DEPTH)
    0xFF       end: continue at the loop offset, or stop (silence)
The decoder keeps per stream: a pointer, a hold counter and a return stack
of MAX_DEPTH x (pointer, tokens left) - the only RAM it needs.
"""
import struct

MAX_DEPTH = 8          # measured 2026-11-20 (all 12 tracks at 300 Hz): depth
SEARCH = 96            # 1/2/4/8/16 -> 271/209/154/128/123 KB with 48
                       # candidates; 96 candidates at depth 8 -> 125.5 KB.
                       # The decoder's return stacks: 4 x 8 x 3 = 96 bytes.
VOICES = [((0, 1, 8), 0), ((2, 3, 9), 1), ((4, 5, 10), 2), ((6,), None)]


def _voice_values(frame, regs, ch):
    v = [frame[r] for r in regs]
    if ch is not None:
        mix = frame[7]
        v.append((0 if (mix >> ch) & 1 else 1) | (0 if (mix >> (ch + 3)) & 1 else 2))
    return tuple(v)


def _tokens(frames, regs, ch, loop_frame):
    """Input tokens: ('h', n) or ('c', mask, values); a token boundary at
    loop_frame.  Returns (tokens, the loop token index or None)."""
    out, prev, hold, loop_tok = [], None, 0, None
    for k, f in enumerate(frames):
        if k == loop_frame:
            if hold:
                out.append(("h", hold))
                hold = 0
            loop_tok = len(out)
            prev = None                    # the loop entry restates every item
        v = _voice_values(f, regs, ch)
        if v == prev:
            hold += 1
            if hold == 64:
                out.append(("h", 64))
                hold = 0
            continue
        if hold:
            out.append(("h", hold))
            hold = 0
        mask = 0
        vals = []
        for i, x in enumerate(v):
            if prev is None or prev[i] != x:
                mask |= 1 << i
                vals.append(x)
        out.append(("c", mask, tuple(vals)))
        prev = v
    if hold:
        out.append(("h", hold))
    return out, loop_tok


def _tok_bytes(t):
    if t[0] == "h":
        return bytes([t[1] - 1])
    return bytes([0x40 | t[1]]) + bytes(t[2])


def _encode_stream(toks, loop_tok, max_depth):
    """Greedy LZ over the OUTPUT tokens: a reference replays a run of
    already-emitted top-level tokens whose expansion equals the next input
    tokens.  Never crosses loop_tok; nesting depth <= max_depth."""
    out = []          # (bytes, input start, input end, depth)
    offs = []         # byte offset of each output token
    pos = 0
    by_first = {}     # input token value -> output indices starting with it
    i, n = 0, len(toks)
    while i < n:
        best = None
        for p in reversed(by_first.get(toks[i], [])[-SEARCH:]):
            j, q, depth, cnt = i, p, 0, 0
            while q < len(out) and cnt < 255:
                if loop_tok is not None and i < loop_tok == j:
                    break                       # the loop entry must stay a
                                                # top-level token boundary
                s, e = out[q][1], out[q][2]
                L = e - s
                if j + L > n or toks[s:e] != toks[j:j + L]:
                    break
                if loop_tok is not None and j < loop_tok < j + L:
                    break
                depth = max(depth, out[q][3])
                if depth + 1 > max_depth:
                    break
                j += L
                q += 1
                cnt += 1
            if cnt:
                gain = sum(len(_tok_bytes(t)) for t in toks[i:j]) - 4
                if gain > 0 and (best is None or gain > best[0]):
                    best = (gain, p, cnt, j, depth + 1)
        if best:
            _g, p, cnt, j, d = best
            b = bytes([0x80, cnt]) + struct.pack("<H", offs[p])
            out.append((b, i, j, d))
            offs.append(pos)
            pos += len(b)
            by_first.setdefault(toks[i], []).append(len(out) - 1)
            i = j
        else:
            b = _tok_bytes(toks[i])
            out.append((b, i, i + 1, 0))
            offs.append(pos)
            pos += len(b)
            by_first.setdefault(toks[i], []).append(len(out) - 1)
            i += 1
    data = b"".join(o[0] for o in out) + b"\xff"
    loop_off = 0xFFFF
    if loop_tok is not None:
        loop_off = next(offs[k] for k, o in enumerate(out) if o[1] == loop_tok)
    return data, loop_off


def encode_track(frames, loop_frame=None, max_depth=MAX_DEPTH):
    streams, loops = [], []
    for regs, ch in VOICES:
        toks, loop_tok = _tokens(frames, regs, ch, loop_frame)
        data, lo = _encode_stream(toks, loop_tok, max_depth)
        streams.append(data)
        loops.append(lo)
    hdr = bytearray()
    off = 24
    for data, lo in zip(streams, loops):
        if len(data) > 0xFFFF:
            raise ValueError(f"a stream of {len(data)} bytes: over 64 KB")
        hdr += struct.pack("<IH", off, lo)
        off += len(data)
    return bytes(hdr) + b"".join(streams)


class _Stream:
    """The Z80 decoder's algorithm for one stream (pointer, hold counter,
    a bounded return stack)."""

    def __init__(self, blob, start, loop, nvals, max_depth):
        self.b, self.p, self.loop = blob, start, loop
        self.base = start
        self.hold = 0
        self.stack = []
        self.vals = [0] * nvals
        self.max_depth = max_depth
        self.stopped = False
        self.left = None          # tokens left in the current reference run
        self.max_seen = 0

    def _next_token(self):
        while True:
            if self.left is not None and self.left == 0:
                self.p, self.left = self.stack.pop()
                continue
            t = self.b[self.p]
            if t == 0x80:
                k = self.b[self.p + 1]
                off = self.b[self.p + 2] | (self.b[self.p + 3] << 8)
                if self.left is not None:
                    self.left -= 1               # the reference counts as one
                self.stack.append((self.p + 4, self.left))
                if len(self.stack) > self.max_depth:
                    raise ValueError("reference nesting over MAX_DEPTH")
                self.max_seen = max(self.max_seen, len(self.stack))
                self.p, self.left = self.base + off, k
                continue
            if t == 0xFF:
                if self.loop == 0xFFFF:
                    self.stopped = True
                    return None
                self.p = self.base + self.loop
                continue
            if self.left is not None:
                self.left -= 1
            return t

    def tick(self):
        """Advance one frame; returns the current item values."""
        if self.stopped:
            return None
        if self.hold:
            self.hold -= 1
            return self.vals
        t = self._next_token()
        if t is None:
            return None
        if t < 0x40:
            self.hold = t                         # this frame + t more
        else:
            q = self.p + 1
            for i in range(len(self.vals)):
                if (t >> i) & 1:
                    self.vals[i] = self.b[q]
                    q += 1
            self.p = q
            return self.vals
        self.p += 1
        return self.vals


def decode_track(blob, nframes, max_depth=MAX_DEPTH):
    """Frames as 14-register lists (registers 11-13 zero), the way the
    player writes them; a stopped track is silence."""
    st = []
    for k, (regs, ch) in enumerate(VOICES):
        start, lo = struct.unpack_from("<IH", blob, 6 * k)
        st.append(_Stream(blob, start, lo, len(regs) + (ch is not None), max_depth))
    frames = []
    for _ in range(nframes):
        ay = [0] * 14
        mix = 0x3F
        for (regs, ch), s in zip(VOICES, st):
            v = s.tick()
            if v is None:
                continue
            for r, x in zip(regs, v):
                ay[r] = x
            if ch is not None:
                if v[-1] & 1:
                    mix &= ~(1 << ch)
                if v[-1] & 2:
                    mix &= ~(8 << ch)
        ay[7] = mix
        frames.append(ay)
    return frames, max(s.max_seen for s in st)
