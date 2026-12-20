; SPDX-FileCopyrightText: 2026 asic79
; SPDX-License-Identifier: GPL-3.0-or-later
; math32.inc - signed 16x16 -> 32 multiply and signed 32 / 16 truncating
; divide for the cross-box walk (WALK-MULTIBOX, 2026-11-20).  closestPtOnLine
; (boxes.cpp, v1model.closest_pt_on_line) multiplies and divides products that
; reach ~2.7e8 over the game's rooms, with C's truncation toward zero
; (v1model.tdiv).  Self-contained (no other labels), so tools/test_math32.py
; assembles it alone and checks it in the z80 emulator ([math32] in check.sh).
; Neither routine touches IX or IY.

; m32_mul: HL * DE (signed 16 each) -> DE:HL = the signed 32-bit product
; (DE = the high word).  Destroys A, BC.
m32_mul:
        ld    a,h
        xor   d
        ld    (m32_sg),a          ; bit 7 = the product's sign
        bit   7,h
        call  nz,m32_neghl        ; HL = |first| (-32768 -> 0x8000 unsigned)
        ex    de,hl
        bit   7,h
        call  nz,m32_neghl        ; HL = |second|
        ld    b,h
        ld    c,l                 ; BC = |second|, DE = |first|
        ld    hl,0
        ld    a,16
mm_loop:                          ; DE:HL = DE * BC, shift-and-add
        add   hl,hl
        rl    e
        rl    d
        jr    nc,mm_skip
        add   hl,bc
        jr    nc,mm_skip
        inc   de
mm_skip:
        dec   a
        jr    nz,mm_loop
        ld    a,(m32_sg)
        bit   7,a
        ret   z
        jp    m32_neg32

; m32_div: DE:HL (signed 32) / BC (signed 16, != 0) -> DE:HL = the signed
; 32-bit quotient, truncated toward zero (C's /, v1model.tdiv).  Unsigned
; restoring division of |dividend| by |divisor|, 32 steps; the remainder
; stays below |divisor| <= 32768, so 2 * rem + 1 fits 16 bits.
; Destroys A, BC.
m32_div:
        ld    a,d
        xor   b
        ld    (m32_sg),a          ; bit 7 = the quotient's sign
        bit   7,d
        call  nz,m32_neg32        ; DE:HL = |dividend|
        bit   7,b
        jr    z,md_pos
        ld    a,c
        cpl
        ld    c,a
        ld    a,b
        cpl
        ld    b,a
        inc   bc                  ; BC = |divisor|
md_pos:
        push  hl
        ld    hl,0
        ld    (m32_rem),hl
        pop   hl
        ld    a,32
        ld    (m32_cnt),a
md_loop:
        add   hl,hl               ; shift the dividend left; its top bit
        rl    e                   ; leaves through the carry ...
        rl    d
        push  hl
        ld    hl,(m32_rem)
        adc   hl,hl               ; ... into the remainder (rem*2 + bit)
        or    a
        sbc   hl,bc
        jr    c,md_no             ; rem < divisor: restore, quotient bit 0
        ld    (m32_rem),hl
        pop   hl
        inc   l                   ; quotient bit 1 (bit 0 is 0 after the shift)
        jr    md_next
md_no:
        add   hl,bc
        ld    (m32_rem),hl
        pop   hl
md_next:
        ld    a,(m32_cnt)
        dec   a
        ld    (m32_cnt),a
        jr    nz,md_loop
        ld    a,(m32_sg)
        bit   7,a
        ret   z
        jp    m32_neg32

; HL = -HL.  Destroys A.
m32_neghl:
        ld    a,l
        cpl
        ld    l,a
        ld    a,h
        cpl
        ld    h,a
        inc   hl
        ret

; DE:HL = -DE:HL (32-bit two's complement).  Destroys A.
m32_neg32:
        ld    a,l
        cpl
        ld    l,a
        ld    a,h
        cpl
        ld    h,a
        ld    a,e
        cpl
        ld    e,a
        ld    a,d
        cpl
        ld    d,a
        inc   hl
        ld    a,h
        or    l
        ret   nz                  ; no carry out of the low word
        inc   de
        ret

m32_sg:         defb 0
m32_cnt:        defb 0
m32_rem:        defw 0
