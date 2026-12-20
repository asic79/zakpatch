; SPDX-FileCopyrightText: 2026 asic79
; SPDX-License-Identifier: GPL-3.0-or-later
; aymusdma.inc - the music player's DMA output stage (SOUND-MUSIC-QUALITY,
; the DMA prototype, 2026-11-20).  src/aymus.inc's register writes become
; PSG LOAD instructions in a ring the Plus ASIC's DMA channel 0 plays - one
; instruction per scan line, a fixed 52-line slot per 300 Hz tick - so no
; CPU interrupt runs per tick and the timing is scan-line exact.  The ring
; layout and the DMA model: tools/aymusdma.py ([aymusdma] checks this code
; against it, frame-exact).
;
; The includer provides:
;   DMA_RING   the ring in BASE RAM (the DMA reads only the base 64 KB):
;              DMA_RING_LEN bytes - RAM rule (c), a hardware-required buffer
;   DMA_VARS   DMA_VARS_LEN bytes of state (rule (a))
;   ppi_ay_wr  D = register, E = value: the direct PSG write (mus_init's
;              silent start state goes straight to the chip)
; and includes src/aymus.inc with ay_wr = dma_ay_wr.
;
; Entry points:
;   dma_ring_init  writes the REPEAT / LOOP / INT+STOP frame of the ring
;   dma_fill_half  A = 0 / 1: decodes DH ticks (mus_tick each) into that
;                  half's slots (= dma_fill_begin + dma_fill_run DH).
;   dma_fill_begin A = 0 / 1: that half next, from its first slot.
;   dma_fill_run   A = the most slots to fill now (REFILL-BUDGET: a half
;                  may be filled in parts); Z = the half is complete.  Clobbers everything but IY... (it calls
;                  mus_tick: AF BC DE HL IX IY)
;   dma_ay_wr      the player's ay_wr: in fill mode appends (or updates)
;                  the slot's LOAD for register D; otherwise writes the PSG

 ifdef  MUS_300                            ; the prototype carts' 300 Hz ring
DH              equ   6                    ; slots per half (one frame)
 else                                      ; MUSIC-150HZ (2026-11-24): the
DH              equ   3                    ; game: 3 slots of 104 lines
 endif                                     ; (tools/musrate.py)
DSLOT_POS       equ   12                   ; LOAD / NOP / INT positions
DSLOT_BYTES     equ   2 * (DSLOT_POS + 1)  ; + the PAUSE word = 26
DMA_RING_LEN    equ   2 + 2 * DH * DSLOT_BYTES + 4    ; 318 bytes
D_NOP_HI        equ   0x40                 ; 0x4000: one line, no effect
D_INT_LO        equ   0x10                 ; 0x4010: interrupt
D_PAUSE         equ   312 / DH - DSLOT_POS ; 92 lines (+12 = 104; 300 Hz: 40 + 12)

DMA_SLOT        equ   DMA_VARS             ; word: the slot being filled
DMA_POS         equ   DMA_VARS + 2         ; (unused since REFILL-BUDGET: DMA_WP)
DMA_MODE        equ   DMA_VARS + 3         ; nonzero = append to the slot
DMA_HALFN       equ   DMA_VARS + 4         ; the fill's end: the last slot index + 1
DMA_SIDX        equ   DMA_VARS + 5         ; the slot index in the ring (0 .. 2*DH-1)
DMA_PREV        equ   DMA_VARS + 6         ; 2*DH: each slot's LOAD count last fill
DMA_WP          equ   DMA_VARS + 6 + 2 * DH ; word: the next LOAD's position (REFILL-BUDGET)
DMA_R7          equ   DMA_WP + 2           ; word: this slot's R7 LOAD (its value byte), 0 = none
DMA_LIM         equ   DMA_R7 + 2           ; dma_fill_run: the slots it may still fill
DMA_VARS_LEN    equ   11 + 2 * DH          ; 23

; GATE3-IRQ H12 (2026-11-20): the NOP padding, the INT and the PAUSE words
; never change - dma_ring_init writes them once; a fill writes the tick's
; LOADs and re-pads only the positions the slot's previous fill used beyond
; them (DMA_PREV).  The words the DMA reads are the same as before.

; ---------------------------------------------------------------- ring frame
dma_ring_init:
        ld    hl,DMA_RING
        ld    (hl),0xFF            ; REPEAT 4095 = 0x2FFF
        inc   hl
        ld    (hl),0x2F
        inc   hl
        ld    c,0                  ; C = the slot index
dri_slot:
        ld    b,DSLOT_POS
dri_nop:
        ld    (hl),0x00            ; every position a NOP
        inc   hl
        ld    (hl),D_NOP_HI
        inc   hl
        djnz  dri_nop
 ifndef DMA_RING_NOINT              ; (the game: no INT - NO-DMA-INT, 2026-11-21)
        ld    a,c                  ; the last slot of a half: INT in its last
        cp    DH - 1               ; position
        jr    z,dri_int
        cp    2 * DH - 1
        jr    nz,dri_pause
dri_int:
        dec   hl
        dec   hl
        ld    (hl),D_INT_LO
        inc   hl
        inc   hl
 endif
dri_pause:
        ld    a,c
        cp    2 * DH - 1           ; half B's last slot: the LOOP after it
        ld    a,D_PAUSE            ; takes a line - pause one line less
        jr    nz,dri_p
        dec   a
dri_p:
        ld    (hl),a               ; PAUSE = 0x1000 | lines
        inc   hl
        ld    (hl),0x10
        inc   hl
        inc   c
        ld    a,c
        cp    2 * DH
        jr    nz,dri_slot
        ld    (hl),0x01            ; LOOP = 0x4001
        inc   hl
        ld    (hl),0x40
        inc   hl
        ld    (hl),0x20            ; STOP = 0x4020 (after 4096 ring passes;
        inc   hl                   ; the owner restarts the ring before it)
        ld    (hl),0x40
        ld    hl,DMA_PREV          ; no LOADs anywhere yet
        ld    b,2 * DH
dri_prev:
        ld    (hl),0
        inc   hl
        djnz  dri_prev
        xor   a
        ld    (DMA_MODE),a
        ret

; ---------------------------------------------------------------- one half
dma_fill_half:
        call  dma_fill_begin
        ld    a,DH
        jr    dma_fill_run
dma_fill_begin:
        ld    hl,DMA_RING + 2
        ld    c,0
        or    a
        jr    z,dfh_base
        ld    de,DH * DSLOT_BYTES
        add   hl,de
        ld    c,DH
dfh_base:
        ld    (DMA_SLOT),hl
        ld    a,c
        ld    (DMA_SIDX),a
        add   a,DH
        ld    (DMA_HALFN),a        ; the end index
        ret
dma_fill_run:
        ld    (DMA_LIM),a
        ld    a,1
        ld    (DMA_MODE),a
dfh_slot:
        ld    hl,(DMA_SLOT)        ; REFILL-BUDGET: the LOADs go through a
        ld    (DMA_WP),hl          ; write pointer (the count derived once,
        ld    hl,0                 ; after the tick)
        ld    (DMA_R7),hl
        call  mus_tick             ; the tick's writes -> LOADs in the slot
        ; re-pad the positions the previous fill used beyond this one's LOADs
        ld    a,(DMA_SLOT)
        ld    b,a
        ld    a,(DMA_WP)
        sub   b
        rrca
        ld    b,a                  ; B = this fill's LOAD count (<= 12)
        ld    a,(DMA_SIDX)
        ld    e,a
        ld    d,0
        ld    hl,DMA_PREV
        add   hl,de                ; HL = &PREV[slot]
        ld    a,(hl)
        ld    (hl),b               ; PREV = it
        sub   b                    ; A = the positions to re-pad
        jr    c,dfh_next
        jr    z,dfh_next
        ld    b,a
        ld    hl,(DMA_WP)          ; the first position after the LOADs
dfh_pad:
        ld    (hl),0x00
        inc   hl
        ld    (hl),D_NOP_HI
        inc   hl
        djnz  dfh_pad
dfh_next:
        ld    hl,(DMA_SLOT)
        ld    de,DSLOT_BYTES
        add   hl,de
        ld    (DMA_SLOT),hl
        ld    a,(DMA_SIDX)
        inc   a
        ld    (DMA_SIDX),a
        ld    hl,DMA_HALFN
        cp    (hl)
        jr    z,dfh_done
        ld    hl,DMA_LIM
        dec   (hl)
        jr    nz,dfh_slot
        xor   a                    ; the limit: more of the half to fill (NZ)
        ld    (DMA_MODE),a
        inc   a
        ret
dfh_done:
        xor   a                    ; the half is complete (Z)
        ld    (DMA_MODE),a
        ret

; ---------------------------------------------------------------- ay_wr
; D = register, E = value.  Fill mode: a LOAD at the write pointer - or,
; for R7, the slot's R7 LOAD updated: R7 is the only register a tick can
; write twice (the mixer the three voices share; voice c writes 2c, 2c+1,
; 8+c once per tick at most, the noise stream R6).  Otherwise: the PSG
; directly.  Clobbers A; preserves BC, DE, HL (REFILL-BUDGET, 2026-11-21:
; was a scan of the slot's LOADs per write).
dma_ay_wr:
        ld    a,(DMA_MODE)
        or    a
        jr    z,daw_ppi
 ifdef MUS_AY_APP
; AY-APP (2026-12-15): daw_fill, the append's own entry (aymus.inc's
; mc_reg calls it: fill mode, never R7) - HL saved after the R7 test
        ld    a,d
        cp    7
        jr    z,daw_r7
daw_fill:
        push  hl
 else
        push  hl
        ld    a,d
        cp    7
        jr    z,daw_r7
 endif
daw_app:
        ld    hl,(DMA_WP)
        ld    (hl),e
        inc   hl
        ld    (hl),d
        inc   hl
        ld    (DMA_WP),hl
        pop   hl
        ret
daw_r7:
 ifdef MUS_AY_APP
        push  hl
 endif
        ld    hl,(DMA_R7)
        ld    a,h
        or    l
        jr    z,daw_r7n
        ld    (hl),e               ; the slot's R7 LOAD: the new value
        pop   hl
        ret
daw_r7n:
        ld    hl,(DMA_WP)
        ld    (DMA_R7),hl
        jr    daw_app
daw_ppi:
        push  bc
        call  ppi_ay_wr
        pop   bc
        ret
