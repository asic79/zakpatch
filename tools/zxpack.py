#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 asic79
# SPDX-License-Identifier: GPL-3.0-or-later
"""zxpack (CART-COMPRESS, 2026-11-26): the cart's LZ format - ZX0-style
(literal / repeat-last-offset / new-offset blocks, interlaced Elias gamma
numbers), our own exact layout so the Python encoder, this decoder and the
Z80 decoder (src/unzxp.inc) are defined in one place.  Written from the
ZX0 README's format description; no ZX0 code is used.

Stream: a bit reader (bits MSB first from bytes taken as needed) and the
literal / offset bytes from the same byte stream, in order.
  gamma(v >= 1):  v = 1; while bit() == 0: v = v << 1 | bit()
  first block:    literal
  literal:        gamma(n), n bytes                      (then a type bit:
                                                          0 rep, 1 new offset)
  rep match:      gamma(n), copy n from the last offset  (then a type bit:
  new offset:     gamma(msb + 1), byte lsb,                0 literal, 1 new)
                  offset = msb * 256 + lsb + 1; gamma(n - 1), copy n (n >= 2)
  end:            a new-offset block with msb + 1 = 256

    tools/zxpack.py FILE...        per file: raw -> packed, round-trip checked
"""
import sys

MAX_OFF = 0x7FFF
CHAIN = 64


def _gamma_bits(v):
    return 2 * (v.bit_length() - 1) + 1


def _cost(m):
    l, off, rep = m
    if rep:
        return 1 + _gamma_bits(l)
    return 1 + _gamma_bits(((off - 1) >> 8) + 1) + 8 + _gamma_bits(l - 1)


def parse(data):
    """-> tokens: ('L', bytes) / ('R', n) / ('M', offset, n); lazy greedy
    over hash chains, a repeat only straight after a literal."""
    n = len(data)
    heads, prev = {}, [-1] * n
    toks = []

    def insert(i):
        if i + 2 < n:
            k = data[i:i + 3]
            prev[i] = heads.get(k, -1)
            heads[k] = i

    def best(i, last):
        cands = []
        if last and i >= last:
            l = 0
            while i + l < n and data[i + l] == data[i + l - last]:
                l += 1
            if l:
                cands.append((l, last, True))
        if i + 2 < n:
            j, c = heads.get(data[i:i + 3], -1), 0
            while j >= 0 and c < CHAIN and i - j <= MAX_OFF:
                l = 0
                while i + l < n and data[j + l] == data[i + l]:
                    l += 1
                if l >= 2:
                    cands.append((l, i - j, False))
                j, c = prev[j], c + 1
        if not cands:
            return None
        return max(cands, key=lambda m: 8 * m[0] - _cost(m))

    i, lit, last = 0, bytearray(), 0
    while i < n:
        m = best(i, last if lit else 0) if i else None
        if m and i + 1 < n:
            nx = best(i + 1, last)
            if nx and nx[0] > m[0] + 1:
                m = None
        if m and 8 * m[0] - _cost(m) > 0:
            if lit:
                toks.append(("L", bytes(lit)))
                lit = bytearray()
            l, off, rep = m
            toks.append(("R", l) if rep else ("M", off, l))
            last = off
            for k in range(i, i + l):
                insert(k)
            i += l
        else:
            insert(i)
            lit.append(data[i])
            i += 1
    if lit:
        toks.append(("L", bytes(lit)))
    return toks


class _BitWriter:
    def __init__(self):
        self.out = bytearray()
        self.bitpos = None          # index of the current bit byte
        self.mask = 0

    def bit(self, b):
        if not self.mask:
            self.bitpos = len(self.out)
            self.out.append(0)
            self.mask = 0x80
        if b:
            self.out[self.bitpos] |= self.mask
        self.mask >>= 1

    def byte(self, v):
        self.out.append(v)

    def gamma(self, v):
        assert v >= 1
        for k in range(v.bit_length() - 2, -1, -1):
            self.bit(0)
            self.bit((v >> k) & 1)
        self.bit(1)


def encode(data):
    if not data:
        raise ValueError("zxpack: empty input")
    toks = parse(data)
    w = _BitWriter()
    prev = None
    for t in toks:
        if prev is not None:
            if prev == "L":
                w.bit(1 if t[0] == "M" else 0)
            else:
                w.bit(1 if t[0] == "M" else 0)
        if t[0] == "L":
            assert prev != "L"
            w.gamma(len(t[1]))
            for b in t[1]:
                w.byte(b)
        elif t[0] == "R":
            assert prev == "L"
            w.gamma(t[1])
        else:
            off = t[1] - 1
            w.gamma((off >> 8) + 1)
            w.byte(off & 0xFF)
            w.gamma(t[2] - 1)
        prev = t[0]
    w.bit(1)                       # the end: a new offset with msb + 1 = 256
    w.gamma(256)
    return bytes(w.out)


def decode(src):
    pos, mask, cur = 0, 0, 0
    out = bytearray()

    def bit():
        nonlocal pos, mask, cur
        if not mask:
            cur = src[pos]
            pos += 1
            mask = 0x80
        b = 1 if cur & mask else 0
        mask >>= 1
        return b

    def byte():
        nonlocal pos
        v = src[pos]
        pos += 1
        return v

    def gamma():
        v = 1
        while not bit():
            v = v << 1 | bit()
        return v

    last = 0
    kind = "L"
    while True:
        if kind == "L":
            for _ in range(gamma()):
                out.append(byte())
            kind = "M" if bit() else "R"
            continue
        if kind == "R":
            n = gamma()
        else:
            msb = gamma() - 1
            if msb == 255:
                return bytes(out)
            last = msb * 256 + byte() + 1
            n = gamma() + 1
        for _ in range(n):
            out.append(out[-last])
        kind = "M" if bit() else "L"


def main():
    tr = te = 0
    for f in sys.argv[1:]:
        d = open(f, "rb").read()
        e = encode(d)
        if decode(e) != d:
            raise SystemExit("zxpack: round trip FAILED on %s" % f)
        tr, te = tr + len(d), te + len(e)
        print("%-40s %6d -> %6d  %5.1f%%" % (f, len(d), len(e), 100.0 * len(e) / len(d)))
    if len(sys.argv) > 2:
        print("%-40s %6d -> %6d  %5.1f%%" % ("total", tr, te, 100.0 * te / tr))


if __name__ == "__main__":
    main()
