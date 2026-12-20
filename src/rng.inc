; SPDX-FileCopyrightText: 2026 asic79
; SPDX-License-Identifier: GPL-3.0-or-later
; rng.inc - the game's random numbers (RNG-FAST, 2026-12-10; included by
; fx_code.inc, assembled alone by tools/test_rngz80.py).
; Common::RandomSource::getRandomNumber with the engine's --random-seed=1
; (v1ref.get_random_number): s ^= s >> 13; s ^= s << 21; s ^= s >> 11
; (32-bit), then (s * 0xDEADBF03) mod 2^32 mod (max + 1).  Byte-wise, in
; registers: the earlier version did every shift one bit at a time through
; memory (7.5 ms a call, SCR-OPS).
;
; rng_next: C = max -> A = the number (0..max); rng_s advanced.
; IX, IY kept; BC, DE, HL, F clobbered.
rng_next:
        push  bc                  ; C = max
        ; --- s ^= s >> 13: (s3:s2:s1) >> 5 into s2:s1:s0
        ld    b,5
        call  rng_hi
        call  rng_x3
        ; --- s ^= s << 21: (s1:s0) << 5 into s3:s2
        ld    hl,(rng_s)
        add   hl,hl
        add   hl,hl
        add   hl,hl
        add   hl,hl
        add   hl,hl
        ex    de,hl
        ld    hl,rng_s+2
        call  rng_x2
        ; --- s ^= s >> 11: (s3:s2:s1) >> 3 into s2:s1:s0
        ld    b,3
        call  rng_hi
        call  rng_x3
        ; --- DE:HL = s * 0xDEADBF03 (low 32 bits), the constant MSB first:
        ; its top bit is 1, so start from s and do 0xDE's other 7 bits
        ld    hl,(rng_s)
        ld    de,(rng_s+2)
        ld    bc,0x07BC           ; B = 7 bits, C = 0xDE << 1
        call  rm_l
        ld    c,0xAD
        call  rng_mb
        ld    c,0xBF
        call  rng_mb
        ld    c,0x03
        call  rng_mb
        ; --- mod (max + 1): 256 -> the low byte; else byte by byte, MSB first
        pop   bc
        inc   c                   ; C = the divisor (1..255), 0 = 256
        ld    a,l
        ret   z
        xor   a                   ; A = the running remainder (< C)
        ld    b,d
        call  rng_db
        ld    b,e
        call  rng_db
        ld    b,h
        call  rng_db
        ld    b,l
rng_db:                           ; A = (A * 256 + B) mod C
        scf
        rl    b                   ; carry = B's top bit; a 1 marks the end
rd_bit:
        rla                       ; A = 2A + bit; carry = the 9th bit
        jr    c,rd_sub            ; >= 256 > C: subtract
        cp    c
        jr    c,rd_nx
rd_sub: sub   c                   ; (the 9th bit makes it exact mod 256)
rd_nx:  sla   b                   ; the next bit; B = 0 once the 1 is out
        jr    nz,rd_bit
        ret

rng_hi:                           ; H:L:A = (s3:s2:s1) >> B
        ld    hl,(rng_s+2)
        ld    a,(rng_s+1)
rh_l:   srl   h
        rr    l
        rra
        djnz  rh_l
        ret

rng_x3:                           ; s0 ^= A, s1 ^= L, s2 ^= H
        ex    de,hl
        ld    hl,rng_s
        xor   (hl)
        ld    (hl),a
        inc   hl
rng_x2:                           ; (HL) ^= E, (HL+1) ^= D
        ld    a,(hl)
        xor   e
        ld    (hl),a
        inc   hl
        ld    a,(hl)
        xor   d
        ld    (hl),a
        ret

rng_mb:                           ; DE:HL = DE:HL * 256 + s * C (mod 2^32)
        ld    b,8
rm_l:   add   hl,hl
        rl    e
        rl    d
        sla   c
        jr    nc,rm_n
        ld    a,(rng_s)
        add   a,l
        ld    l,a
        ld    a,(rng_s+1)
        adc   a,h
        ld    h,a
        ld    a,(rng_s+2)
        adc   a,e
        ld    e,a
        ld    a,(rng_s+3)
        adc   a,d
        ld    d,a
rm_n:   djnz  rm_l
        ret

rng_s:          defb 1, 0, 0, 0     ; the seed, 32-bit LE (--random-seed=1)
