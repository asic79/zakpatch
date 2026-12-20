; SPDX-FileCopyrightText: 2026 asic79
; SPDX-License-Identifier: GPL-3.0-or-later
; unzxp.inc - CART-COMPRESS (2026-11-26): the decoder for tools/zxpack.py's
; format (ZX0-style: literal / repeat-last-offset / new-offset blocks,
; interlaced Elias gamma numbers; the format is defined in zxpack.py's
; header).  Written from the format description - no ZX0 code.
; ROM-safe (no self-modifying code, no RAM variables).
;
; unzxp: HL = the packed stream, DE = the destination.
;   -> HL past the stream, DE past the output.  Destroys AF BC; keeps IX.
; The bit buffer is A with a sentinel bit (0x80 = empty).  The last offset
; is kept negated in IX (IX + DE = the match's source).
unzxp:
        push  ix
        ld    a,0x80
uz_lit:
        call  uz_gamma            ; BC = the literal's length
        ldir
        call  uz_bit
        jr    c,uz_new            ; 1: a new offset, 0: the last offset
        call  uz_gamma            ; BC = the length
uz_copy:
        push  hl
        push  ix
        pop   hl
        add   hl,de               ; HL = DE - offset
        ldir
        pop   hl
        call  uz_bit
        jr    nc,uz_lit           ; 0: a literal, 1: a new offset
uz_new:
        call  uz_gamma            ; BC = msb + 1 (256 = the end)
        dec   b
        jr    z,uz_end
        dec   c                   ; C = msb
        ld    b,a                 ; (the bit buffer)
        ld    a,c
        cpl
        ld    ixh,a               ; IX = -(msb * 256 + lsb + 1)
        ld    a,(hl)
        inc   hl
        cpl
        ld    ixl,a
        ld    a,b
        call  uz_gamma            ; BC = length - 1
        inc   bc
        jr    uz_copy
uz_end:
        pop   ix
        ret
uz_bit:                           ; -> carry = the next bit
        add   a,a
        ret   nz
        ld    a,(hl)
        inc   hl
        rla
        ret
uz_gamma:                         ; -> BC = v (interlaced Elias gamma)
        ld    bc,1
uz_g1:
        call  uz_bit
        ret   c
        call  uz_bit
        rl    c
        rl    b
        jr    uz_g1
