# SPDX-FileCopyrightText: 2026 asic79
# SPDX-License-Identifier: GPL-3.0-or-later

"""TANDY-EXTRACT (2026-12-20): a minimal 8086 interpreter (real mode, 1 MB,
no interrupts of its own) for running a short routine of a DOS program -
tools/tandydrv.py runs the DOS release's Tandy sound driver with it.  It
implements the integer instruction set such code uses (moves, arithmetic
and logic with the 8086's flags, shifts and rotates, mul / imul / div /
idiv, near and far calls and jumps, string moves, port I/O through
callbacks); anything else raises Unsupported naming the opcode and address,
so an unexpected path never runs silently.

    cpu = CPU(mem)            mem: a bytearray of 1 MB
    cpu.inp / cpu.outp        callbacks (port) -> byte, (port, byte)
    cpu.run(until=lambda c: ...)
"""

class Unsupported(Exception):
    pass


R16 = ("ax", "cx", "dx", "bx", "sp", "bp", "si", "di")
SEGS = ("es", "cs", "ss", "ds")
CF, PF, AF, ZF, SF, TF, IF, DF, OF = 0x1, 0x4, 0x10, 0x40, 0x80, 0x100, 0x200, 0x400, 0x800
PARITY = [0 if bin(i).count("1") & 1 else PF for i in range(256)]


class CPU:
    def __init__(self, mem):
        self.m = mem
        self.r = [0] * 8            # ax cx dx bx sp bp si di
        self.s = [0] * 4            # es cs ss ds
        self.ip = 0
        self.f = 0x0002
        self.inp = lambda port: 0
        self.outp = lambda port, val: None
        self.steps = 0

    # -- registers -------------------------------------------------------
    def r8(self, i):
        v = self.r[i & 3]
        return (v >> 8) & 0xFF if i & 4 else v & 0xFF

    def w8(self, i, v):
        j = i & 3
        if i & 4:
            self.r[j] = (self.r[j] & 0x00FF) | ((v & 0xFF) << 8)
        else:
            self.r[j] = (self.r[j] & 0xFF00) | (v & 0xFF)

    # -- memory ----------------------------------------------------------
    def lin(self, seg, off):
        return ((seg << 4) + (off & 0xFFFF)) & 0xFFFFF

    def rb(self, seg, off):
        return self.m[self.lin(seg, off)]

    def rw(self, seg, off):
        return self.m[self.lin(seg, off)] | (self.m[self.lin(seg, off + 1)] << 8)

    def wb(self, seg, off, v):
        self.m[self.lin(seg, off)] = v & 0xFF

    def ww(self, seg, off, v):
        self.m[self.lin(seg, off)] = v & 0xFF
        self.m[self.lin(seg, off + 1)] = (v >> 8) & 0xFF

    def fetch(self):
        b = self.m[self.lin(self.s[1], self.ip)]
        self.ip = (self.ip + 1) & 0xFFFF
        return b

    def fetchw(self):
        lo = self.fetch()
        return lo | (self.fetch() << 8)

    def push(self, v):
        self.r[4] = (self.r[4] - 2) & 0xFFFF
        self.ww(self.s[2], self.r[4], v)

    def pop(self):
        v = self.rw(self.s[2], self.r[4])
        self.r[4] = (self.r[4] + 2) & 0xFFFF
        return v

    # -- ModR/M ----------------------------------------------------------
    def modrm(self):
        b = self.fetch()
        mod, reg, rm = b >> 6, (b >> 3) & 7, b & 7
        if mod == 3:
            return reg, ("r", rm)
        r = self.r
        base = (r[3] + r[6], r[3] + r[7], r[5] + r[6], r[5] + r[7],
                r[6], r[7], r[5], r[3])[rm]
        dseg = 2 if rm in (2, 3, 6) else 3          # bp-based -> ss
        if mod == 0 and rm == 6:
            base, dseg = self.fetchw(), 3
        elif mod == 1:
            d = self.fetch()
            base += d - 256 if d & 0x80 else d
        elif mod == 2:
            base += self.fetchw()
        seg = self.s[self.pre if self.pre is not None else dseg]
        return reg, ("m", seg, base & 0xFFFF)

    def get(self, ea, w):
        if ea[0] == "r":
            return self.r[ea[1]] if w else self.r8(ea[1])
        return self.rw(ea[1], ea[2]) if w else self.rb(ea[1], ea[2])

    def put(self, ea, w, v):
        if ea[0] == "r":
            if w:
                self.r[ea[1]] = v & 0xFFFF
            else:
                self.w8(ea[1], v)
        elif w:
            self.ww(ea[1], ea[2], v)
        else:
            self.wb(ea[1], ea[2], v)

    # -- flags -----------------------------------------------------------
    def szp(self, v, w):
        m = 0xFFFF if w else 0xFF
        v &= m
        f = self.f & ~(ZF | SF | PF)
        if v == 0:
            f |= ZF
        if v & (0x8000 if w else 0x80):
            f |= SF
        self.f = f | PARITY[v & 0xFF]

    def alu(self, op, a, b, w):
        """op: 0 add 1 or 2 adc 3 sbb 4 and 5 sub 6 xor 7 cmp -> result."""
        m, sb = (0xFFFF, 0x8000) if w else (0xFF, 0x80)
        c = self.f & CF
        if op in (0, 2):
            cin = c if op == 2 else 0
            res = a + b + cin
            f = self.f & ~(CF | OF | AF)
            if res > m:
                f |= CF
            if (~(a ^ b) & (a ^ res)) & sb:
                f |= OF
            if (a ^ b ^ res) & 0x10:
                f |= AF
        elif op in (3, 5, 7):
            cin = c if op == 3 else 0
            res = a - b - cin
            f = self.f & ~(CF | OF | AF)
            if res < 0:
                f |= CF
            if ((a ^ b) & (a ^ res)) & sb:
                f |= OF
            if (a ^ b ^ res) & 0x10:
                f |= AF
        else:
            res = (a | b) if op == 1 else (a & b) if op == 4 else (a ^ b)
            f = self.f & ~(CF | OF | AF)
        self.f = f
        res &= m
        self.szp(res, w)
        return res

    def cond(self, n):
        f = self.f
        c, z, s, o, p = f & CF, f & ZF, bool(f & SF), bool(f & OF), f & PF
        t = (o, c, z, c or z, s, p, s != o, z or s != o)[n >> 1]
        return bool(t) != bool(n & 1)

    def shift(self, op, v, n, w):
        bits = 16 if w else 8
        m = (1 << bits) - 1
        if n == 0:
            return v
        for _ in range(n):
            c = self.f & CF
            if op == 0:      # rol
                o = (v >> (bits - 1)) & 1
                v = ((v << 1) | o) & m
                self.f = (self.f & ~CF) | o
            elif op == 1:    # ror
                o = v & 1
                v = (v >> 1) | (o << (bits - 1))
                self.f = (self.f & ~CF) | o
            elif op == 2:    # rcl
                o = (v >> (bits - 1)) & 1
                v = ((v << 1) | c) & m
                self.f = (self.f & ~CF) | o
            elif op == 3:    # rcr
                o = v & 1
                v = (v >> 1) | (c << (bits - 1))
                self.f = (self.f & ~CF) | o
            elif op in (4, 6):   # shl / sal
                o = (v >> (bits - 1)) & 1
                v = (v << 1) & m
                self.f = (self.f & ~CF) | o
            elif op == 5:    # shr
                o = v & 1
                v >>= 1
                self.f = (self.f & ~CF) | o
            elif op == 7:    # sar
                o = v & 1
                v = (v >> 1) | (v & (1 << (bits - 1)))
                self.f = (self.f & ~CF) | o
        if op >= 4:
            self.szp(v, w)
        sb = 1 << (bits - 1)
        if n == 1:
            if op in (0, 2, 4, 6):
                of = bool(v & sb) != bool(self.f & CF)
            elif op in (1, 3):
                of = bool(v & sb) != bool(v & (sb >> 1))
            elif op == 5:
                of = False
            else:
                of = False
            self.f = (self.f | OF) if of else (self.f & ~OF)
        return v

    # -- execution -------------------------------------------------------
    def run(self, until, limit=10_000_000):
        n = 0
        while not until(self):
            self.step()
            n += 1
            if n > limit:
                raise Unsupported(f"no end after {limit} instructions at {self.s[1]:04X}:{self.ip:04X}")
        return n

    def step(self):
        self.pre = None
        rep = None
        start = (self.s[1], self.ip)
        while True:
            op = self.fetch()
            if op in (0x26, 0x2E, 0x36, 0x3E):
                self.pre = (op >> 3) & 3
            elif op in (0xF2, 0xF3):
                rep = op
            else:
                break
        self.steps += 1
        r = self.r
        if op < 0x40 and (op & 7) < 6:
            alu = op >> 3
            k = op & 7
            if k < 4:
                w = k & 1
                reg, ea = self.modrm()
                a, b = (self.get(ea, w), r[reg] if w else self.r8(reg))
                if k & 2:
                    a, b = b, a
                res = self.alu(alu, a, b, w)
                if alu != 7:
                    if k & 2:
                        if w:
                            r[reg] = res
                        else:
                            self.w8(reg, res)
                    else:
                        self.put(ea, w, res)
            elif k == 4:
                res = self.alu(alu, self.r8(0), self.fetch(), 0)
                if alu != 7:
                    self.w8(0, res)
            else:
                res = self.alu(alu, r[0], self.fetchw(), 1)
                if alu != 7:
                    r[0] = res
            return
        if op in (0x06, 0x0E, 0x16, 0x1E):
            self.push(self.s[op >> 3]); return
        if op in (0x07, 0x17, 0x1F):
            self.s[op >> 3] = self.pop(); return
        if 0x40 <= op <= 0x4F:
            i = op & 7
            c = self.f & CF
            r[i] = self.alu(0 if op < 0x48 else 5, r[i], 1, 1)
            self.f = (self.f & ~CF) | c
            return
        if 0x50 <= op <= 0x57:
            v = r[op & 7]
            if op == 0x54:
                v = r[4]
            self.push(v); return
        if 0x58 <= op <= 0x5F:
            r[op & 7] = self.pop(); return
        if 0x70 <= op <= 0x7F:
            d = self.fetch()
            if self.cond(op & 0xF):
                self.ip = (self.ip + (d - 256 if d & 0x80 else d)) & 0xFFFF
            return
        if 0x80 <= op <= 0x83:
            w = op & 1
            reg, ea = self.modrm()
            if op == 0x81:
                b = self.fetchw()
            else:
                b = self.fetch()
                if op == 0x83 and b & 0x80:
                    b |= 0xFF00
            res = self.alu(reg, self.get(ea, w), b, w)
            if reg != 7:
                self.put(ea, w, res)
            return
        if op in (0x84, 0x85):
            w = op & 1
            reg, ea = self.modrm()
            self.alu(4, self.get(ea, w), r[reg] if w else self.r8(reg), w); return
        if op in (0x86, 0x87):
            w = op & 1
            reg, ea = self.modrm()
            a = self.get(ea, w)
            self.put(ea, w, r[reg] if w else self.r8(reg))
            if w:
                r[reg] = a
            else:
                self.w8(reg, a)
            return
        if 0x88 <= op <= 0x8B:
            w = op & 1
            reg, ea = self.modrm()
            if op & 2:
                v = self.get(ea, w)
                if w:
                    r[reg] = v
                else:
                    self.w8(reg, v)
            else:
                self.put(ea, w, r[reg] if w else self.r8(reg))
            return
        if op == 0x8C:
            reg, ea = self.modrm(); self.put(ea, 1, self.s[reg & 3]); return
        if op == 0x8E:
            reg, ea = self.modrm(); self.s[reg & 3] = self.get(ea, 1); return
        if op == 0x8D:
            reg, ea = self.modrm(); r[reg] = ea[2]; return
        if op == 0x8F:
            reg, ea = self.modrm(); self.put(ea, 1, self.pop()); return
        if op == 0x90:
            return
        if 0x91 <= op <= 0x97:
            i = op & 7
            r[0], r[i] = r[i], r[0]; return
        if op == 0x98:
            a = r[0] & 0xFF
            r[0] = a | (0xFF00 if a & 0x80 else 0); return
        if op == 0x99:
            r[2] = 0xFFFF if r[0] & 0x8000 else 0; return
        if op == 0x9C:
            self.push(self.f); return
        if op == 0x9D:
            self.f = self.pop() | 2; return
        if 0xA0 <= op <= 0xA3:
            off = self.fetchw()
            seg = self.s[self.pre if self.pre is not None else 3]
            if op == 0xA0:
                self.w8(0, self.rb(seg, off))
            elif op == 0xA1:
                r[0] = self.rw(seg, off)
            elif op == 0xA2:
                self.wb(seg, off, r[0])
            else:
                self.ww(seg, off, r[0])
            return
        if op in (0xA4, 0xA5, 0xAA, 0xAB, 0xAC, 0xAD):
            w = op & 1
            step = (2 if w else 1) * (-1 if self.f & DF else 1)
            seg = self.s[self.pre if self.pre is not None else 3]
            while True:
                if rep is not None:
                    if r[1] == 0:
                        break
                    r[1] = (r[1] - 1) & 0xFFFF
                if op in (0xA4, 0xA5):
                    v = self.rw(seg, r[6]) if w else self.rb(seg, r[6])
                    (self.ww if w else self.wb)(self.s[0], r[7], v)
                    r[6] = (r[6] + step) & 0xFFFF
                    r[7] = (r[7] + step) & 0xFFFF
                elif op in (0xAA, 0xAB):
                    (self.ww if w else self.wb)(self.s[0], r[7], r[0] if w else r[0] & 0xFF)
                    r[7] = (r[7] + step) & 0xFFFF
                else:
                    if w:
                        r[0] = self.rw(seg, r[6])
                    else:
                        self.w8(0, self.rb(seg, r[6]))
                    r[6] = (r[6] + step) & 0xFFFF
                if rep is None:
                    break
            return
        if op in (0xA8, 0xA9):
            if op == 0xA8:
                self.alu(4, self.r8(0), self.fetch(), 0)
            else:
                self.alu(4, r[0], self.fetchw(), 1)
            return
        if 0xB0 <= op <= 0xB7:
            self.w8(op & 7, self.fetch()); return
        if 0xB8 <= op <= 0xBF:
            r[op & 7] = self.fetchw(); return
        if op == 0xC2:
            n = self.fetchw(); self.ip = self.pop(); r[4] = (r[4] + n) & 0xFFFF; return
        if op == 0xC3:
            self.ip = self.pop(); return
        if op in (0xC6, 0xC7):
            w = op & 1
            reg, ea = self.modrm()
            self.put(ea, w, self.fetchw() if w else self.fetch()); return
        if op in (0xCA, 0xCB):
            n = self.fetchw() if op == 0xCA else 0
            self.ip = self.pop(); self.s[1] = self.pop(); r[4] = (r[4] + n) & 0xFFFF; return
        if op == 0xCF:
            self.ip = self.pop(); self.s[1] = self.pop(); self.f = self.pop() | 2; return
        if 0xD0 <= op <= 0xD3:
            w = op & 1
            reg, ea = self.modrm()
            n = 1 if op < 0xD2 else r[1] & 0xFF
            self.put(ea, w, self.shift(reg, self.get(ea, w), n, w)); return
        if op == 0xE2:
            d = self.fetch()
            r[1] = (r[1] - 1) & 0xFFFF
            if r[1]:
                self.ip = (self.ip + (d - 256 if d & 0x80 else d)) & 0xFFFF
            return
        if op in (0xE4, 0xE5):
            self.w8(0, self.inp(self.fetch())); return
        if op in (0xE6, 0xE7):
            self.outp(self.fetch(), r[0] & 0xFF); return
        if op == 0xEC:
            self.w8(0, self.inp(r[2])); return
        if op == 0xEE:
            self.outp(r[2], r[0] & 0xFF); return
        if op == 0xE8:
            d = self.fetchw(); self.push(self.ip); self.ip = (self.ip + d) & 0xFFFF; return
        if op == 0xE9:
            d = self.fetchw(); self.ip = (self.ip + d) & 0xFFFF; return
        if op == 0xEA:
            ip = self.fetchw(); cs = self.fetchw(); self.ip, self.s[1] = ip, cs; return
        if op == 0xEB:
            d = self.fetch(); self.ip = (self.ip + (d - 256 if d & 0x80 else d)) & 0xFFFF; return
        if op in (0xF6, 0xF7):
            w = op & 1
            reg, ea = self.modrm()
            v = self.get(ea, w)
            if reg == 0:
                self.alu(4, v, self.fetchw() if w else self.fetch(), w)
            elif reg == 2:
                self.put(ea, w, ~v)
            elif reg == 3:
                res = self.alu(5, 0, v, w); self.put(ea, w, res)
                self.f = (self.f | CF) if v else (self.f & ~CF)
            elif reg in (4, 5):
                if w:
                    a, b = r[0], v
                    if reg == 5:
                        a = a - 0x10000 if a & 0x8000 else a
                        b = b - 0x10000 if b & 0x8000 else b
                    p = (a * b) & 0xFFFFFFFF
                    r[0], r[2] = p & 0xFFFF, p >> 16
                    hi = r[2] != 0 if reg == 4 else (p >> 15) not in (0, 0x1FFFF)
                else:
                    a, b = r[0] & 0xFF, v
                    if reg == 5:
                        a = a - 0x100 if a & 0x80 else a
                        b = b - 0x100 if b & 0x80 else b
                    p = (a * b) & 0xFFFF
                    r[0] = p
                    hi = (p >> 8) != 0 if reg == 4 else (p >> 7) not in (0, 0x1FF)
                self.f = (self.f | CF | OF) if hi else (self.f & ~(CF | OF))
            else:
                if v == 0:
                    raise Unsupported(f"divide by zero at {start[0]:04X}:{start[1]:04X}")
                if w:
                    num = (r[2] << 16) | r[0]
                    if reg == 7:
                        num = num - (1 << 32) if num & 0x80000000 else num
                        d = v - 0x10000 if v & 0x8000 else v
                        q = int(num / d); rem = num - q * d
                        if not -0x8000 <= q <= 0x7FFF:
                            raise Unsupported("idiv overflow")
                    else:
                        q, rem = divmod(num, v)
                        if q > 0xFFFF:
                            raise Unsupported("div overflow")
                    r[0], r[2] = q & 0xFFFF, rem & 0xFFFF
                else:
                    num = r[0]
                    if reg == 7:
                        num = num - 0x10000 if num & 0x8000 else num
                        d = v - 0x100 if v & 0x80 else v
                        q = int(num / d); rem = num - q * d
                        if not -0x80 <= q <= 0x7F:
                            raise Unsupported("idiv overflow")
                    else:
                        q, rem = divmod(num, v)
                        if q > 0xFF:
                            raise Unsupported("div overflow")
                    r[0] = ((rem & 0xFF) << 8) | (q & 0xFF)
            return
        if op in (0xF8, 0xF9):
            self.f = (self.f | CF) if op & 1 else (self.f & ~CF); return
        if op in (0xFA, 0xFB):
            self.f = (self.f | IF) if op & 1 else (self.f & ~IF); return
        if op in (0xFC, 0xFD):
            self.f = (self.f | DF) if op & 1 else (self.f & ~DF); return
        if op in (0xFE, 0xFF):
            w = op & 1
            reg, ea = self.modrm()
            if reg in (0, 1):
                c = self.f & CF
                self.put(ea, w, self.alu(0 if reg == 0 else 5, self.get(ea, w), 1, w))
                self.f = (self.f & ~CF) | c
                return
            if w and reg == 2:
                t = self.get(ea, 1); self.push(self.ip); self.ip = t; return
            if w and reg == 3 and ea[0] == "m":
                ip, cs = self.rw(ea[1], ea[2]), self.rw(ea[1], ea[2] + 2)
                self.push(self.s[1]); self.push(self.ip); self.ip, self.s[1] = ip, cs; return
            if w and reg == 4:
                self.ip = self.get(ea, 1); return
            if w and reg == 5 and ea[0] == "m":
                self.ip, self.s[1] = self.rw(ea[1], ea[2]), self.rw(ea[1], ea[2] + 2); return
            if w and reg == 6:
                self.push(self.get(ea, 1)); return
        raise Unsupported(f"opcode {op:02X} at {start[0]:04X}:{start[1]:04X}")
