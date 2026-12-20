; SPDX-FileCopyrightText: 2026 asic79
; SPDX-License-Identifier: GPL-3.0-or-later
; aymus.inc - the CPC music player (SOUND-MUSIC-QUALITY B, 2026-11-20).
; Decodes tools/aymus.py's format - four per-voice token streams per track,
; read straight from ROM (no decompression buffer) - one 300 Hz frame per
; mus_tick, writing each AY register the moment a stream changes it (no
; per-frame assembly: most ticks only count down holds).  The Z80 twin of
; aymus.decode_track (the Python reference; [aymusz80] checks the AY state
; after every tick, frame-exact).
;
; The includer provides:
;   mus_rd   A = the byte at stream position HL (relative to the stream's
;            start; the stream's 24-bit linear base is at (IX+MS_BASE)).
;            Must preserve BC, DE, HL, IX, IY.  The storage lives here: the
;            unit test reads a flat image, a cart pages ROM banks.
;   ay_wr    D = register, E = value.  May clobber A, BC (define
;            AY_WR_KEEPS_BC if it preserves BC); must preserve DE, HL.
;   mus_seek HL = a stream position, IX = the stream: positions the reader
;            there (REFILL-BUDGET, 2026-11-21).  Preserves BC, HL; may
;            clobber A, DE.
;   MUS_JUMP (a macro) HL = a new position, DE = the reader's position
;            now (same stream): positions the reader at HL - a page-local
;            step where it can; `call mus_seek` is always correct.
;            Preserves BC, HL, IX, IY; may clobber A, DE.
;   MUS_NEXT (a macro) A = the reader's byte, the reader steps on.
;            Preserves BC, DE, HL, IX, IY (it may use the alternate set).
;   MUS_RAM  the state: MUS_RAM_LEN bytes (RAM rule (a), mutable state).
;
; Entry points:
;   mus_init  C:HL = the track's 24-bit linear offset (C = bits 16-23).
;             Reads the 24-byte header and writes all 14 AY registers in
;             the silent start state (0, the mixer 0x3F).
;   mus_tick  one frame.  Clobbers AF, BC, DE, HL, IX, IY - an interrupt
;             caller saves them.
;
; Token semantics (tools/aymus.py): 0x00-0x3F hold n+1 frames; 0x40-0x4F a
; change, low 4 bits = the mask of the items that follow (voice: period
; low, period high, volume, the tone/noise bits; noise stream: the noise
; period); 0x80 K lo hi = replay K tokens from stream offset hi:lo, nested
; (depth <= MS_DEPTH); 0xFF end -> the loop offset, or the stream stops
; (its registers go silent).

MS_DEPTH        equ   8
MS_BASE         equ   0           ; 3 bytes: the stream's linear base
MS_PTR          equ   3           ; 2 bytes: the position (stream-relative)
MS_LOOP         equ   5           ; 2 bytes: the loop offset, 0xFFFF = none
MS_HOLD         equ   7           ; frames still to hold
MS_DEPTHV       equ   8           ; the reference nesting depth now
MS_LEFT         equ   9           ; tokens left in the current reference run
MS_NVALS        equ   10          ; items per change (4 voice / 1 noise)
MS_STOP         equ   11          ; nonzero = the stream has stopped
MS_REG0         equ   12          ; 3 bytes: the AY registers of items 0..2
MS_CH           equ   15          ; the channel (0..2) of item 3; noise: 0xFF
MS_STK          equ   16          ; MS_DEPTH x (ptr lo, ptr hi, left)
 ifdef MUS_KEEP
; SEEK-KEEP (2026-12-15): the reader (HL' window, C' page select) kept per
; stream between calls - mk_save parks it, ms_tick resumes it (no seek).
; The includer's reader must be the alternate-set one (src/zak.asm's) and
; provides MUS_SCR: 13 bytes for mus_init's scratch (out of MUS_RAM).
MS_WIN          equ   MS_STK + 3 * MS_DEPTH        ; 2: HL', the window
MS_PG           equ   MS_WIN + 2                   ; C', the page select
MS_SIZE         equ   MS_PG + 1                    ; 43
 else
MS_SIZE         equ   MS_STK + 3 * MS_DEPTH        ; 40
 endif

MUS_ST          equ   MUS_RAM                      ; 4 x MS_SIZE
MUS_REGS        equ   MUS_RAM + 4 * MS_SIZE        ; 14: what the AY holds
 ifdef MUS_KEEP
mi_blk          equ   MUS_SCR                      ; 3: the header's base
 else
mi_blk          equ   MUS_REGS + 14                ; 3: the header's base
 endif
mi_trk          equ   mi_blk + 3                   ; 3: the track's base
mi_hdr          equ   mi_trk + 3                   ; 6: one header entry
mn_k            equ   mi_hdr + 6                   ; a reference's K
 ifdef MUS_KEEP
MUS_RAM_LEN     equ   4 * MS_SIZE + 14             ; 186 bytes (the scratch at MUS_SCR)
 else
MUS_RAM_LEN     equ   4 * MS_SIZE + 14 + 13        ; 187 bytes
 endif

; ---------------------------------------------------------------- init
mus_init:
        ld    (mi_trk),hl
        ld    a,c
        ld    (mi_trk+2),a
        ld    (mi_blk),hl         ; the header is read through its own
        ld    (mi_blk+2),a        ; base block (= the track)
        ld    ix,MUS_ST
        ld    b,0                 ; B = the stream index
        ld    hl,0                ; HL = the header position
mi_loop:
        push  bc
        push  hl
        push  ix
        ld    ix,mi_blk - MS_BASE
        ld    de,mi_hdr
        ld    b,6
mi_rd:
        call  mus_rd
        ld    (de),a
        inc   de
        inc   hl
        djnz  mi_rd
        pop   ix
        ; base = the track base + the u32 start (24 bits kept)
        ld    hl,(mi_trk)
        ld    de,(mi_hdr)
        add   hl,de
        ld    (ix+MS_BASE),l
        ld    (ix+MS_BASE+1),h
        ld    a,(mi_trk+2)
        ld    c,a
        ld    a,(mi_hdr+2)
        adc   a,c
        ld    (ix+MS_BASE+2),a
        ld    a,(mi_hdr+4)
        ld    (ix+MS_LOOP),a
        ld    a,(mi_hdr+5)
        ld    (ix+MS_LOOP+1),a
        xor   a
        ld    (ix+MS_PTR),a
        ld    (ix+MS_PTR+1),a
        ld    (ix+MS_HOLD),a
        ld    (ix+MS_DEPTHV),a
        ld    (ix+MS_LEFT),a
        ld    (ix+MS_STOP),a
 ifdef MUS_KEEP
        ld    l,a
        ld    h,a                 ; the reader at position 0, parked
        call  mus_seek
        call  mk_park
 endif
        pop   hl
        pop   bc
        ; the register map: voice c -> 2c, 2c+1, 8+c, channel c; noise -> 6
        ld    a,b
        cp    3
        jr    z,mi_noise
        add   a,a
        ld    (ix+MS_REG0),a
        inc   a
        ld    (ix+MS_REG0+1),a
        ld    a,b
        add   a,8
        ld    (ix+MS_REG0+2),a
        ld    (ix+MS_CH),b
        ld    (ix+MS_NVALS),4
        jr    mi_nxt
mi_noise:
        ld    (ix+MS_REG0),6
        ld    (ix+MS_CH),0xFF
        ld    (ix+MS_NVALS),1
mi_nxt:
        ld    de,6
        add   hl,de               ; the next header entry
        ld    de,MS_SIZE
        add   ix,de               ; the next stream block
        inc   b
        ld    a,b
        cp    4
        jp    nz,mi_loop
        ; --- the silent start state, written out in full
        ld    hl,MUS_REGS
        ld    b,14
mi_clr:
        ld    (hl),0
        inc   hl
        djnz  mi_clr
        ld    a,0x3F
        ld    (MUS_REGS+7),a
        ld    d,0
mi_wr:
 ifdef  PLAYABLE
        ei                        ; KAZOO-START: a split may come between two
        nop                       ; writes - port A set to output for each;
        di                        ; SFX-FLICKER: the NOP is the window (an
                                  ; interrupt only after ei's NEXT instruction)
        ld    a,0x82              ; (the scan leaves it an input; a real 8255
        ld    bc,0xF700           ; drops writes to an input port)
        out   (c),a
 endif
        ld    hl,MUS_REGS
        ld    a,l
        add   a,d
        ld    l,a
        ld    a,h
        adc   a,0
        ld    h,a
        ld    e,(hl)
        push  de
        call  ay_wr
        pop   de
        inc   d
        ld    a,d
        cp    14
        jr    nz,mi_wr
        ret

; ---------------------------------------------------------------- tick
; HOLD-UNROLL (2026-12-14): an includer that defines MUS_TICK_EXT provides
; its own mus_tick (the same walk: zak.asm's, unrolled in its cart page 0).
 ifndef MUS_TICK_EXT
mus_tick:
        ; GATE3-IRQ H12: the hold counters walked through HL (a holding
        ; stream: no IX, no call).  A stopped stream always has HOLD = 0 (STOP
        ; is set only while reading a token, i.e. at HOLD 0, and nothing sets
        ; HOLD after it), so it takes the call and ms_tick's STOP check.
        ld    hl,MUS_ST + MS_HOLD
        ld    b,4
mt_streams:
        ld    a,(hl)
        or    a
        jr    z,mt_tok
        dec   (hl)
        jr    mt_nx
mt_tok:
        push  bc
        push  hl
        push  hl
        pop   ix
        ld    de,-MS_HOLD
        add   ix,de               ; IX = the stream block
        call  ms_tick
        pop   hl
        pop   bc
mt_nx:
        ld    de,MS_SIZE
        add   hl,de
        djnz  mt_streams
        ret
 endif

; D = register, E = value: write it if the AY holds something else.
; Preserves BC, DE, HL, IX, IY.
; REFILL-BUDGET (2026-11-21): MUS_REGS stays inside one 256-byte page
; (asserted) - an 8-bit index; every ay_wr preserves DE; an includer whose
; ay_wr also preserves BC defines AY_WR_KEEPS_BC (no save here).
mus_set:
        push  hl
 ifndef AY_WR_KEEPS_BC
        push  bc
 endif
        ld    hl,MUS_REGS
        ld    a,l
        add   a,d
        ld    l,a
        ld    a,(hl)
        cp    e
        jr    z,msr_same
        ld    (hl),e
        call  ay_wr
msr_same:
 ifndef AY_WR_KEEPS_BC
        pop   bc
 endif
        pop   hl
        ret
        assert (MUS_REGS & 0xFF) <= 0x100 - 14      ; REFILL-BUDGET: one page

; A = the channel's tone/noise bits (bit 0 tone on, bit 1 noise on) ->
; the mixer's two bits for channel (IX+MS_CH).  Preserves BC, HL, IX, IY.
mus_mixer:
        push  hl
        push  bc
        ld    c,a                 ; C = the bits
        ld    b,(ix+MS_CH)
        ld    a,1
        inc   b
mm_sh:
        dec   b
        jr    z,mm_have
        add   a,a
        jr    mm_sh
mm_have:
        ld    l,a                 ; L = the tone bit (1 << ch)
        add   a,a
        add   a,a
        add   a,a
        ld    h,a                 ; H = the noise bit (8 << ch)
        or    l
        ld    b,a                 ; B = both bits
        ld    a,(MUS_REGS+7)
        or    b                   ; both off ...
        bit   0,c
        jr    z,mm_t
        ld    b,a
        ld    a,l
        cpl
        and   b                   ; ... the tone on
mm_t:
        bit   1,c
        jr    z,mm_n
        ld    b,a
        ld    a,h
        cpl
        and   b                   ; ... the noise on
mm_n:
        ld    e,a
        ld    d,7
        call  mus_set
        pop   bc
        pop   hl
        ret

; ---------------------------------------------------------------- one stream
; IX = the stream block (HOLD = 0: mus_tick calls only then).
; aymus._Stream.tick, plus the register writes.
; REFILL-BUDGET (2026-11-21): the token chain runs in registers - HL = the
; stream position, B = the reference depth, C = the tokens left in the
; current run, IY = the reference stack's slot B, the reader (the
; includer's mus_seek / mus_jump / MUS_NEXT) positioned at HL - and the
; fields are written back once.  The old path recomputed the 24-bit
; address and the page for every byte (mus_rd) and kept every step in IX
; fields: ~2.8 lines per byte read at the music's peaks.
ms_tick:
        ld    a,(ix+MS_STOP)
        or    a
        ret   nz
        ld    l,(ix+MS_PTR)
        ld    h,(ix+MS_PTR+1)
 ifdef MUS_KEEP
mk_res:                           ; the reader parked at mk_save, resumed
        exx
        ld    l,(ix+MS_WIN)
        ld    h,(ix+MS_WIN+1)
        ld    c,(ix+MS_PG)
        ld    b,0xDF
        out   (c),c
        exx
 else
        call  mus_seek
 endif
mk_rese:
        ld    b,(ix+MS_DEPTHV)
        ld    c,(ix+MS_LEFT)
        ld    a,b                 ; IY = IX + MS_STK + 3 * depth
        add   a,a
        add   a,b
        add   a,MS_STK
        ld    e,a
        ld    d,0
        push  ix
        pop   iy
        add   iy,de
; aymus._Stream._next_token: unwinds finished reference runs, follows
; references and the end / loop
mk_next:
        ld    a,b
        or    a
        jr    z,mk_read
        ld    a,c
        or    a
        jr    nz,mk_read
        dec   b                   ; the run is done: back to the caller
        ld    de,-3
        add   iy,de
        ld    e,l
        ld    d,h                 ; DE = the reader's position
        ld    l,(iy+0)
        ld    h,(iy+1)
        ld    c,(iy+2)
        MUS_JUMP
        jr    mk_next
mk_read:
        MUS_NEXT                  ; A = the token
        inc   hl
        cp    0x80
        jr    z,mk_ref
        cp    0xFF
        jr    z,mk_end
        inc   b
        dec   b
        jr    z,mk_tok
        dec   c                   ; a token of the current run
mk_tok:
        cp    0x40
        jr    nc,mk_change
        ld    (ix+MS_HOLD),a      ; hold: this frame + n more
mk_save:
        ld    (ix+MS_PTR),l
        ld    (ix+MS_PTR+1),h
        ld    (ix+MS_DEPTHV),b
        ld    (ix+MS_LEFT),c
 ifdef MUS_KEEP
mk_park:                          ; the reader parked (mus_init calls it)
        exx
        ld    (ix+MS_WIN),l
        ld    (ix+MS_WIN+1),h
        ld    (ix+MS_PG),c
        exx
 endif
        ret
mk_end:
        ld    a,(ix+MS_LOOP)
        and   (ix+MS_LOOP+1)
        inc   a
        jr    z,mk_stop
        ld    l,(ix+MS_LOOP)
        ld    h,(ix+MS_LOOP+1)
        call  mus_seek            ; (rare: a full seek, not MUS_JUMP's inline step)
        jr    mk_next
mk_stop:
        ld    (ix+MS_STOP),1      ; no loop: the stream stops
        jp    ms_silence
mk_ref:
        ; 0x80 K lo hi: replay K tokens from offset hi:lo.  The return
        ; entry goes on the stack first (the position after the reference,
        ; HL + 3, and the run's count), so K can land in C directly.
        inc   b
        dec   b
        jr    z,mk_push
        dec   c                   ; the reference counts as one token
mk_push:
        inc   hl
        inc   hl
        inc   hl                  ; HL = the position after the reference
        ld    (iy+0),l
        ld    (iy+1),h
        ld    (iy+2),c
        ld    de,3
        add   iy,de
        inc   b
        MUS_NEXT
        ld    c,a                 ; C = K, the new run's tokens
        MUS_NEXT
        ld    e,a
        MUS_NEXT
        ld    d,a                 ; DE = the target offset
        ex    de,hl               ; HL = the target, DE = the reader's position
        MUS_JUMP
        jp    mk_next
; a change: low 4 bits = the mask of the items that follow
mk_change:
        and   0x0F
        push  bc
 ifdef MUS_ITEM_DE
; ITEM-DE (2026-12-15): IY is not kept (mk_save never reads it); each
; item's shadow is read through DE' - D' = MUS_REGS's page here (the
; alternate DE is free between the reader's HL' / C' / B'; MUS_JUMP's pop
; de never comes inside a change).  The includer asserts MUS_REGS's 14
; bytes inside one 256-byte page.
        exx
        ld    d,MUS_REGS >> 8
        exx
 else
        push  iy
 endif
        ld    c,a                 ; C = the mask
        push  ix
        pop   iy                  ; IY walks the register map
        ld    b,(ix+MS_NVALS)
mc_item:
        srl   c
        jr    nc,mc_next
        MUS_NEXT                  ; A = the item's new value
        inc   hl
        ld    e,a
        ld    d,(iy+MS_REG0)      ; the item's register - for a voice's LAST
        ld    a,b                 ; item (B = 1) the map holds MS_CH, the
        dec   a                   ; channel 0..2: the tone/noise bits (the
        jr    nz,mc_reg           ; noise stream's only item maps to R6)
        ld    a,d
        cp    3
        jr    nc,mc_reg
        ld    a,e
        call  mus_mixer
        jr    mc_next
mc_reg:                           ; mus_set, inline: write if the AY holds
 ifdef MUS_ITEM_DE                ; something else
        ld    a,d
        add   a,MUS_REGS & 0xFF
        exx
        ld    e,a                 ; DE' = the register's shadow
        ld    a,(de)
        exx
        cp    e
        jr    z,mc_next
        ld    a,e
        exx
        ld    (de),a
        exx
 ifdef MUS_AY_APP
; AY-APP (2026-12-15): the includer's DMA append directly (aymusdma.inc's
; daw_fill: the LOAD at DMA_WP, keeps HL) - mk_change runs only in fill
; mode (DMA_MODE 1: mus_tick's only caller is dma_fill_run) and mc_reg's
; register is never R7 (the map: 2c, 2c+1, 8+c, noise 6).
        call  daw_fill
 else
        call  ay_wr               ; (keeps DE, HL, BC: AY_WR_KEEPS_BC)
 endif
 else
        push  hl
 ifndef AY_WR_KEEPS_BC
        push  bc
 endif
        ld    hl,MUS_REGS
        ld    a,l
        add   a,d
        ld    l,a
        ld    a,(hl)
        cp    e
        jr    z,mc_same
        ld    (hl),e
        call  ay_wr
mc_same:
 ifndef AY_WR_KEEPS_BC
        pop   bc
 endif
        pop   hl
 endif
mc_next:
        inc   iy
        djnz  mc_item
 ifndef MUS_ITEM_DE
        pop   iy
 endif
        pop   bc
        jp    mk_save
; the stream stopped: its registers fall silent
ms_silence:
        ld    e,0
        ld    d,(ix+MS_REG0)
        call  mus_set
        ld    a,(ix+MS_NVALS)
        cp    4
        ret   nz                  ; the noise stream: register 6 only
        ld    d,(ix+MS_REG0+1)
        call  mus_set
        ld    d,(ix+MS_REG0+2)
        call  mus_set
        xor   a                   ; tone and noise off
        jp    mus_mixer
