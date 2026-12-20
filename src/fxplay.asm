; SPDX-FileCopyrightText: 2026 asic79
; SPDX-License-Identifier: GPL-3.0-or-later
; fxplay.asm - SFX-DOS (2026-11-24): the DOS release's sound effects, played
; by a Z80 port of the v1/v2 interpreter's PCjr / Tandy sound player (the
; reference: ScummVM Player_V2Base - execute_cmd, next_freqs, the hull and
; frequency-modulation curves; tools/mkfx.py is the same player in Python,
; checked tick for tick against ScummVM's own code, HYPOTHESES.md SFX-DOS
; H1).  The effect programs are the DOS sound resources' PCjr programs,
; compacted (tools/mkfx.py pack).
;
; Lives in ROM: cart page FX_PAGE at page offset FX_OFF, executed and read
; through the upper-ROM window (0xC000) - the music refill's context, where
; the window is the refill's own (src/zak.asm gm_ctx_in / gm_ctx_out).  Its
; state is in RAM BANK 6 at 0x4000-0x43FF (RAM-TABLES, owner 2026-11-26: the
; rest of banks 6/7 holds speed tables), mapped at 0x4000 (config C6) only
; inside fxr_start / fxr_fill; both
; are entered with bank 5 there (config C5) and leave it so.  Interrupts may
; stay on: the split handlers never use 0x4000-0x7FFF's RAM nor the window.
;
; Each 300 Hz slot of the music's DMA ring: the 236 Hz player advances by
; the ticks due (at most one: an accumulator, frame k shows the state after
; floor(k x 236 / 300) + 1 ticks), the four channels' state becomes the AY
; registers (tools/mkfx.py ay_regs: vgm2ay's SN -> AY rules, integer form)
; and the registers that changed are written as LOADs into the slot, as the
; music's dma_ay_wr does.  The ring's other words are the music's
; (dma_ring_init); the slot bookkeeping (DMA_SLOT / DMA_SIDX / DMA_HALFN,
; dma_fill_begin) and the re-padding (DMA_PREV) are the music's too.
;
; Entry points (fixed addresses):
;   FX_ORG + 0  fxr_start  A = the sound: its program starts (the player's
;                          chainSound), the next slot writes every register
;   FX_ORG + 3  fxr_fill   after dma_fill_begin: fills the half's slots
; Clobbers AF BC DE HL IX IY.

        include "fx_syms.inc"       ; FX_ORG, the DMA ring's symbols (generated)

FXS             equ   0x4000        ; bank 6: the five channels (50 B each,
                                    ; one 256-byte page: FXS low byte 0)
CHSZ            equ   50
FX_RET          equ   FXS + 0x100   ; word: the subroutine return (absolute)
FX_PB           equ   FXS + 0x102   ; word: the program's base (absolute)
FX_RUN          equ   FXS + 0x104   ; 1 while a channel has time left
FX_ACC          equ   FXS + 0x105   ; the 59/75 accumulator (byte; 0x106 spare)
FX_FIRST        equ   FXS + 0x107   ; 1: the first slot (one tick, no step)
FX_CUR          equ   FXS + 0x108   ; word: execute_cmd's own channel
FX_OP           equ   FXS + 0x10A   ; the note loop's opcode
FX_FORCE        equ   FXS + 0x10B   ; 1: write every register next slot
FX_DIRTY        equ   FXS + 0x10C   ; CUTSCENE-SLOW: nonzero = a channel's key
                                    ; may have changed this tick
FX_P            equ   FXS + 0x110   ; 4 x (period lo, hi, attenuation)
FX_K            equ   FXS + 0x120   ; 3 x (kind 0 none / 1 tone / 2 noise,
                                    ;      period lo, hi, attenuation)
FX_SH           equ   FXS + 0x130   ; 11: the AY registers last written
FX_NEW          equ   FXS + 0x140   ; 11: this slot's registers
FX_VLEN         equ   0x150         ; fxr_start clears FXS .. FXS + FX_VLEN
FX_KEY          equ   FXS + 0x150   ; 12: CUTSCENE-SLOW - each channel's last
                                    ; (attenuation, period lo, hi): the AY
                                    ; registers are a function of these only

; channel words (ScummVM channel_data; byte offsets)
O_TL            equ   0             ; time_left
O_NC            equ   2             ; next_cmd (offset in the program)
O_BF            equ   4             ; base_freq
O_FD            equ   6             ; freq_delta
O_FQ            equ   8             ; freq
O_VO            equ   10            ; volume
O_VD            equ   12            ; volume_delta
O_TE            equ   14            ; tempo
O_INP           equ   16            ; inter_note_pause
O_TR            equ   18            ; transpose
O_NL            equ   20            ; note_length
O_HC            equ   22            ; hull_curve
O_HO            equ   24            ; hull_offset
O_HCN           equ   26            ; hull_counter
O_FMT           equ   28            ; freqmod_table
O_FMO           equ   30            ; freqmod_offset
O_FMI           equ   32            ; freqmod_incr
O_FMM           equ   34            ; freqmod_multiplier
O_FMMOD         equ   36            ; freqmod_modulo
FX_FMC          equ   FXS + 0x200   ; CUTSCENE-SLOW: per channel (+ its low
                                    ; byte): the last modulation byte,
                                    ; multiplier, product (5 bytes) - a memo
                                    ; of a pure function (cleared once: boot)

        org   FX_ORG
fxr_start:
        jp    fx_start
fxr_fill:
        jp    fx_fill

; ---------------------------------------------------------------- start
fx_start:
        ld    bc,0x7FC6             ; bank 6 at 0x4000
        out   (c),c
        push  af
        ld    hl,FXS
        ld    de,FXS + 1
        ld    bc,FX_VLEN - 1
        ld    (hl),0
        ldir
        ld    hl,FX_FMC             ; the product memo: no power-on garbage
        ld    de,FX_FMC + 1         ; (its entries stay valid across sounds)
        ld    bc,0xFF
        ld    (hl),0
        ldir
        pop   af
        ld    l,a
        ld    h,0
        add   hl,hl
        ld    de,fx_index
        add   hl,de
        ld    e,(hl)
        inc   hl
        ld    d,(hl)
        ld    hl,fx_progs
        add   hl,de
        ld    (FX_PB),hl            ; HL = the program: 4 channel starts
        ld    ix,FXS
        ld    b,4
fs_ch:
        ld    e,(hl)
        inc   hl
        ld    d,(hl)
        inc   hl
        ld    (ix+O_NC),e
        ld    (ix+O_NC+1),d
        ld    a,d
        or    e
        jr    z,fs_n
        ld    (ix+O_TL),1           ; a channel with a program: time_left 1
fs_n:
        ld    de,CHSZ
        add   ix,de
        djnz  fs_ch
        ld    a,1
        ld    (FX_RUN),a
        ld    (FX_FIRST),a
        ld    (FX_FORCE),a
        ld    (FX_DIRTY),a
        ld    a,0xFF                ; CUTSCENE-SLOW: no attenuation is 0xFF -
        ld    (FX_KEY),a            ; the first tick maps the registers
        ld    bc,0x7FC5             ; bank 5 back
        out   (c),c
        ret

; ---------------------------------------------------------------- one half
fx_fill:
        ld    bc,0x7FC6
        out   (c),c
ff_slot:
        ld    hl,(DMA_SLOT)
        ld    (DMA_WP),hl
        call  fx_frame
        ld    a,(DMA_SLOT)          ; re-pad what the slot's previous fill
        ld    b,a                   ; used beyond this one's LOADs
        ld    a,(DMA_WP)
        sub   b
        rrca
        ld    b,a                   ; B = this fill's LOAD count
        ld    a,(DMA_SIDX)
        ld    e,a
        ld    d,0
        ld    hl,DMA_PREV
        add   hl,de
        ld    a,(hl)
        ld    (hl),b
        sub   b
        jr    c,ff_next
        jr    z,ff_next
        ld    b,a
        ld    hl,(DMA_WP)
ff_pad:
        ld    (hl),0x00
        inc   hl
        ld    (hl),D_NOP_HI
        inc   hl
        djnz  ff_pad
ff_next:
        ld    hl,(DMA_SLOT)
        ld    de,DSLOT_BYTES
        add   hl,de
        ld    (DMA_SLOT),hl
        ld    a,(DMA_SIDX)
        inc   a
        ld    (DMA_SIDX),a
        ld    hl,DMA_HALFN
        cp    (hl)
        jr    nz,ff_slot
        ld    bc,0x7FC5
        out   (c),c
        ret

; ---------------------------------------------------------------- one slot
; the ticks due, the registers, the LOADs of the changed ones at DMA_WP
; CUTSCENE-SLOW step 2: register R written if it changed (HL = FX_SH + R)
        macro FE_R r
        ld    a,(FX_NEW + r)
        cp    (hl)
        jr    z,.s
        ld    (hl),a
        ld    (iy+0),a              ; LOAD: value, register
        ld    (iy+1),r
        inc   iy
        inc   iy
.s:
        inc   l
        endm

fx_frame:
        ld    a,(FX_FIRST)
        or    a
        jr    z,fr_acc
        xor   a
        ld    (FX_FIRST),a
        jr    fr_tick
fr_acc:
        ld    a,(FX_ACC)            ; 236 ticks a second over MUS_HZ slots:
        add   a,FX_TADD             ; + FX_TADD / FX_TTHR a slot (150 Hz:
        cp    FX_TTHR               ; 118 / 75 - one or two ticks; 300 Hz:
        jr    c,fr_t0               ; 59 / 75 - at most one)
        sub   FX_TTHR
        cp    FX_TTHR
        jr    c,fr_t1
        sub   FX_TTHR
        ld    (FX_ACC),a
        call  fx_tick               ; MUSIC-150HZ: the first of two ticks
        jr    fr_tk                 ; (fx_tick tests FX_RUN itself; an end
                                    ; in the first still maps the registers)
fr_t0:
        ld    (FX_ACC),a
        jr    fr_out
fr_t1:
        ld    (FX_ACC),a
fr_tick:
        ld    a,(FX_RUN)            ; ended: the silent state stays
        or    a
        jr    z,fr_out
fr_tk:
        call  fx_tick
        ld    a,(FX_DIRTY)          ; CUTSCENE-SLOW: no key can have moved
        or    a
        jr    z,fr_out
        xor   a
        ld    (FX_DIRTY),a
        call  fx_keys               ; CUTSCENE-SLOW: Z = every channel's key
        jr    z,fr_out              ; as last tick - the registers too
        call  fx_regs               ; (the state changes only on a tick)
        jr    fr_emit
fr_out:
        ld    a,(FX_FORCE)          ; no tick: only a pending start writes
        or    a
        ret   z
fr_emit:
        ld    a,(FX_FORCE)          ; the start: every register differs
        or    a
        jr    z,fe_go
        xor   a
        ld    (FX_FORCE),a
        ld    hl,FX_NEW
        ld    de,FX_SH
        ld    b,11
fe_inv:
        ld    a,(hl)
        cpl
        ld    (de),a
        inc   l
        inc   e
        djnz  fe_inv
fe_go:
        ld    iy,(DMA_WP)           ; IY = the slot's next LOAD
        ld    hl,FX_SH              ; (FX_NEW, FX_SH: one 256-byte page)
        FE_R  0
        FE_R  1
        FE_R  2
        FE_R  3
        FE_R  4
        FE_R  5
        FE_R  6
        FE_R  7
        FE_R  8
        FE_R  9
        FE_R  10
        ld    (DMA_WP),iy
        ret

; ---------------------------------------------------------------- the tick
; Player_V2Base::nextTick (its music timer is not needed: v1 reads var 17
; from the sound model's cues).  CUTSCENE-SLOW (2026-11-24): next_freqs is
; unrolled per channel (NF_CH) - every field at a fixed address instead of
; the channel page's computed offsets.
; next_freqs for the channel at CH (a channel with time left).
        macro NF_CH ch
        ld    hl,(ch + O_TL)
        ld    a,h
        or    l
        jp    z,.out                ; no time left: the channel rests
        ld    hl,(ch + O_BF)        ; base_freq += freq_delta
        ld    de,(ch + O_FD)
        add   hl,de
        ld    (ch + O_BF),hl
        ld    b,h
        ld    c,l                   ; BC = the base frequency
        ld    hl,(ch + O_VO)        ; volume += volume_delta
        ld    de,(ch + O_VD)
        add   hl,de
        ld    a,(ch + O_VO + 1)     ; the key's attenuation: volume >> 12
        xor   h
        and   0xF0
        jr    z,.v
        ld    (FX_DIRTY),a
.v:
        ld    (ch + O_VO),hl
        ld    hl,(ch + O_FMM)       ; the frequency modulation
        ld    de,(ch + O_FMMOD)
        ld    a,h
        or    l
        or    d
        or    e
        jr    nz,.fm
        ld    (ch + O_FMO),hl       ; neither: offset 0 (HL = 0),
        ld    a,(ch + O_FQ + 1)     ; the key's period: freq >> 6
        xor   b
        jr    nz,.f1
        ld    a,(ch + O_FQ)
        xor   c
        and   0xC0
        jr    z,.f2
.f1:
        ld    (FX_DIRTY),a
.f2:
        ld    (ch + O_FQ),bc        ; freq = base_freq
        jp    .fqd
.fm:
        push  bc
        ld    a,d
        or    e
        ld    hl,0
        jr    z,.ms                 ; modulo 0: offset 0
        ld    hl,(ch + O_FMO)       ; offset = (offset + incr) % modulo
        ld    bc,(ch + O_FMI)
        add   hl,bc                 ; CF:HL = the sum
        jr    c,.mf                 ; bit 16 set: the long way (CF kept)
        ld    a,l                   ; the usual case: below the modulo -
        sub   e                     ; no division
        ld    a,h
        sbc   a,d
        jr    c,.ms
        or    a                     ; CF = 0: a 16-bit sum
.mf:
        call  mod17
.ms:
        ld    (ch + O_FMO),hl
        ld    a,l                   ; fm[table + (offset >> 4)]
        srl   h
        rra
        srl   h
        rra
        srl   h
        rra
        srl   h
        rra
        ld    l,a
        ld    de,(ch + O_FMT)
        add   hl,de
        ld    de,fx_fmtab
        add   hl,de
        ld    a,(hl)
        or    a
        jr    z,.q0
        ld    c,a                   ; C = the signed modulation
        ld    de,(ch + O_FMM)
        ld    a,d
        or    e
        jr    z,.q0
        ld    hl,FX_FMC + ((ch) & 0xFF)
        call  nf_prod               ; HL = fm x multiplier / 256
        jr    .add
.q0:
        ld    hl,0
.add:
        pop   bc
        add   hl,bc                 ; freq = it + base_freq
        ld    a,(ch + O_FQ + 1)     ; the key's period: freq >> 6
        xor   h
        jr    nz,.g1
        ld    a,(ch + O_FQ)
        xor   l
        and   0xC0
        jr    z,.g2
.g1:
        ld    (FX_DIRTY),a
.g2:
        ld    (ch + O_FQ),hl
.fqd:
        ld    hl,(ch + O_NL)        ; note_length: at its end the hull's
        ld    a,h                   ; release (offset 16)
        or    l
        jr    z,.nl
        dec   hl
        ld    (ch + O_NL),hl
        ld    a,h
        or    l
        jr    nz,.nl
        ld    l,16                  ; (H = 0: the count just reached 0)
        ld    (ch + O_HO),hl
        ld    l,1
        ld    (ch + O_HCN),hl
.nl:
        ld    hl,(ch + O_TL)        ; time_left: at 0 the next commands
        dec   hl
        ld    (ch + O_TL),hl
        ld    a,h
        or    l
        jr    nz,.hu
        inc   a                     ; (A = 0) the commands may change
        ld    (FX_DIRTY),a          ; any channel's key
        ld    ix,ch
        call  fx_exec
.hu:
        ld    hl,(ch + O_HCN)       ; the hull: at its counter's end, the
        ld    a,h                   ; next steps
        or    l
        jr    z,.out
        dec   hl
        ld    (ch + O_HCN),hl
        ld    a,h
        or    l
        jr    nz,.out
        inc   a                     ; (A = 0) the hull sets the volume
        ld    (FX_DIRTY),a
        ld    ix,ch
        call  nf_hl
.out:
        endm

fx_tick:
        ld    a,(FX_RUN)
        or    a
        ret   z
        NF_CH FXS
        NF_CH FXS + CHSZ
        NF_CH FXS + 2 * CHSZ
        NF_CH FXS + 3 * CHSZ
        ret


; C = the signed modulation, DE = the multiplier (nonzero), HL = the
; channel's memo (FX_FMC) -> HL = -/+ (|fm| x multiplier) >> 8.  The memo
; keeps the last (modulation, multiplier, product).
nf_prod:
        ld    a,c
        cp    (hl)
        jr    nz,np_0
        inc   l
        ld    a,e
        cp    (hl)
        jr    nz,np_1
        inc   l
        ld    a,d
        cp    (hl)
        jr    nz,np_2
        inc   l
        ld    a,(hl)
        inc   l
        ld    h,(hl)
        ld    l,a
        ret
np_0:
        ld    (hl),c
        inc   l
np_1:
        ld    (hl),e
        inc   l
np_2:
        ld    (hl),d
        inc   l
        push  hl                    ; &the product
        ld    a,c
        push  af
        or    a
        jp    p,np_p
        neg
np_p:
        call  mul8x16               ; C:HL = |fm| x multiplier
        ld    l,h                   ; / 256
        ld    h,c
        pop   af
        or    a
        jp    p,np_s
        ld    a,l                   ; negative: -(|fm| x mult / 256)
        cpl
        ld    l,a
        ld    a,h
        cpl
        ld    h,a
        inc   hl
np_s:
        ex    de,hl
        pop   hl
        ld    (hl),e
        inc   l
        ld    (hl),d
        ex    de,hl
        ret

nf_hl:
        ld    l,(ix+O_HC)           ; &hulls[curve + offset / 2]
        ld    h,(ix+O_HC+1)
        add   hl,hl
        ld    a,(ix+O_HO)
        and   0xFE
        ld    e,a
        ld    d,(ix+O_HO+1)
        add   hl,de
        ld    de,fx_hulls
        add   hl,de
        ld    e,(hl)
        inc   hl
        ld    d,(hl)                ; DE = hull[0]
        inc   hl
        ld    a,(hl)
        inc   hl
        and   (hl)
        inc   a                     ; Z: hull[1] = -1
        jr    nz,nf_hd
        ld    (ix+O_VO),e           ; a level: volume = it (0: no delta)
        ld    (ix+O_VO+1),d
        ld    a,d
        or    e
        jr    nz,nf_h4
        ld    (ix+O_VD),a
        ld    (ix+O_VD+1),a
nf_h4:
        call  ho_add4
        jr    nf_hl
nf_hd:
        ld    (ix+O_VD),e           ; a ramp: delta and its length
        ld    (ix+O_VD+1),d
        dec   hl
        ld    a,(hl)
        ld    (ix+O_HCN),a
        inc   hl
        ld    a,(hl)
        ld    (ix+O_HCN+1),a
ho_add4:
        ld    l,(ix+O_HO)
        ld    h,(ix+O_HO+1)
        ld    de,4
        add   hl,de
        ld    (ix+O_HO),l
        ld    (ix+O_HO+1),h
        ret

; CF:HL mod DE (DE != 0) -> HL: restoring division over the 17 bits.
mod17:
        jr    c,md_full             ; >= 65536: the long way
        or    a                     ; fast paths: sum < modulo, or < 2 x
        sbc   hl,de
        jr    c,md_add              ; (sum < modulo: it stays)
        or    a
        sbc   hl,de
        jr    c,md_add              ; (one modulo off)
        add   hl,de
        add   hl,de
        or    a                     ; (CF = 0: the 16-bit dividend)
        jr    md_full
md_add:
        add   hl,de
        ret
md_full:
        ld    a,0
        rla                         ; A = bit 16
        ld    b,h
        ld    c,l                   ; BC = bits 15-0
        ld    hl,0
        rra
        adc   hl,hl                 ; R = bit 16
        or    a
        sbc   hl,de
        jr    nc,md_0
        add   hl,de
md_0:
        ld    a,16
md_lp:
        sla   c
        rl    b                     ; the next bit
        adc   hl,hl                 ; R = R x 2 + bit (17 bits: CF)
        jr    c,md_big
        or    a
        sbc   hl,de
        jr    nc,md_n
        add   hl,de
        jr    md_n
md_big:
        or    a                     ; R >= 65536 > DE: R - DE fits
        sbc   hl,de
md_n:
        dec   a
        jr    nz,md_lp
        ret

; A x DE -> C:HL (24 bits), unrolled
mul8x16:
        ld    hl,0
        ld    c,l
        add   hl,hl
        rl    c
        rla
        jr    nc,m8_0
        add   hl,de
        jr    nc,m8_0
        inc   c
m8_0:
        add   hl,hl
        rl    c
        rla
        jr    nc,m8_1
        add   hl,de
        jr    nc,m8_1
        inc   c
m8_1:
        add   hl,hl
        rl    c
        rla
        jr    nc,m8_2
        add   hl,de
        jr    nc,m8_2
        inc   c
m8_2:
        add   hl,hl
        rl    c
        rla
        jr    nc,m8_3
        add   hl,de
        jr    nc,m8_3
        inc   c
m8_3:
        add   hl,hl
        rl    c
        rla
        jr    nc,m8_4
        add   hl,de
        jr    nc,m8_4
        inc   c
m8_4:
        add   hl,hl
        rl    c
        rla
        jr    nc,m8_5
        add   hl,de
        jr    nc,m8_5
        inc   c
m8_5:
        add   hl,hl
        rl    c
        rla
        jr    nc,m8_6
        add   hl,de
        jr    nc,m8_6
        inc   c
m8_6:
        add   hl,hl
        rl    c
        rla
        jr    nc,m8_7
        add   hl,de
        jr    nc,m8_7
        inc   c
m8_7:
        ret

; ---------------------------------------------------------------- commands
; execute_cmd, IX = the channel; IX is that channel again on return
fx_exec:
        ld    (FX_CUR),ix
        ld    l,(ix+O_NC)
        ld    h,(ix+O_NC+1)
        ld    a,h
        or    l
        jp    z,fx_chk
        ld    de,(FX_PB)
        add   hl,de                 ; HL = the command pointer
ex_lp:
        ld    a,(hl)
        inc   hl
        cp    0xF8
        jp    c,ex_note
        sub   0xF8
        jr    z,ex_f8
        dec   a
        jr    z,ex_f9
        dec   a
        jp    z,ex_fa
        dec   a
        jp    z,ex_fb
        dec   a
        jp    z,ex_fc
        dec   a
        jp    z,ex_fd
        dec   a
        jp    z,ex_fe
ex_ff:                              ; set parameter: channel word idx = value
        ld    a,(hl)
        inc   hl
        srl   a
        ld    c,a
        ld    e,(hl)
        inc   hl
        ld    d,(hl)
        inc   hl
        cp    25
        jr    nc,ex_ffn
        push  hl
        call  ch_word
        ld    (hl),e
        inc   hl
        ld    (hl),d
        pop   hl
ex_ffn:
        ld    a,c
        or    a
        jr    nz,ex_lp
        jp    ex_end                ; time_left set: this command ends
ex_f8:                              ; hull curve
        ld    a,(hl)
        inc   hl
        srl   a
        push  hl
        ld    l,a
        ld    h,0
        add   hl,hl
        ld    de,fx_hoff
        add   hl,de
        ld    a,(hl)
        ld    (ix+O_HC),a
        inc   hl
        ld    a,(hl)
        ld    (ix+O_HC+1),a
        pop   hl
        jr    ex_lp
ex_f9:                              ; freqmod curve
        ld    a,(hl)
        inc   hl
        srl   a
        srl   a
        push  hl
        ld    l,a
        ld    h,0
        add   hl,hl
        push  hl
        ld    de,fx_fmoff
        add   hl,de
        ld    a,(hl)
        ld    (ix+O_FMT),a
        inc   hl
        ld    a,(hl)
        ld    (ix+O_FMT+1),a
        pop   hl
        ld    de,fx_fmlen
        add   hl,de
        ld    a,(hl)
        ld    (ix+O_FMMOD),a
        inc   hl
        ld    a,(hl)
        ld    (ix+O_FMMOD+1),a
        pop   hl
        jp    ex_lp
ex_fd:                              ; clear another channel: word / 50
        ld    e,(hl)                ; (4 and up: channel 4), which the
        inc   hl                    ; following commands then address
        ld    d,(hl)
        inc   hl
        push  hl
        ld    hl,FXS
        ld    b,4
fd_lp:
        ld    a,e
        sub   50
        ld    e,a
        ld    a,d
        sbc   a,0
        ld    d,a
        jr    c,fd_ok
        push  de
        ld    de,CHSZ
        add   hl,de
        pop   de
        djnz  fd_lp
fd_ok:
        push  hl
        pop   ix
        pop   hl
ex_fa:                              ; clear the channel
        call  ch_clear
        jp    ex_lp
ex_fb:                              ; return from the subroutine
        ld    hl,(FX_RET)
        jp    ex_lp
ex_fc:                              ; call a subroutine (absolute offset)
        ld    e,(hl)
        inc   hl
        ld    d,(hl)
        inc   hl
        ld    (FX_RET),hl
        ld    hl,(FX_PB)
        add   hl,de
        jp    ex_lp
ex_fe:                              ; loop: counter word idx, relative jump
        ld    a,(hl)
        inc   hl
        srl   a
        cp    25
        jr    c,fe_ok
        ld    a,24
fe_ok:
        ld    c,a
        ld    e,(hl)
        inc   hl
        ld    d,(hl)
        inc   hl
        push  hl
        call  ch_word
        ld    a,(hl)
        inc   hl
        or    (hl)
        jr    z,fe_j                ; zero: jump
        dec   hl
        ld    a,(hl)
        sub   1
        ld    (hl),a
        inc   hl
        ld    a,(hl)
        sbc   a,0
        ld    (hl),a
        dec   hl
        ld    a,(hl)
        inc   hl
        or    (hl)
        jr    z,fe_nj               ; counted down to zero: fall through
fe_j:
        pop   hl
        add   hl,de
        jp    ex_lp
fe_nj:
        pop   hl
        jp    ex_lp

; notes: A = the opcode (< 0xF8), HL past it; IX = the commanding channel
ex_note:
        ld    (FX_OP),a
nt_lp:
        ld    a,(FX_OP)
        rlca                        ; dest = channels[(op >> 5) & 3]
        rlca
        rlca
        and   3
        push  hl
        ld    hl,FXS
        or    a
        jr    z,nt_d
        ld    b,a
        ld    de,CHSZ
nt_m:
        add   hl,de
        djnz  nt_m
nt_d:
        push  hl
        pop   iy
        pop   hl
        ld    a,(FX_OP)
        bit   7,a
        jr    nz,nt_long
        and   0x1F                  ; time_left = tempo (0 -> 1) x length
        push  hl
        ld    e,a
        ld    d,0
        ld    hl,fx_nlen
        add   hl,de
        ld    b,(hl)
        ld    e,(ix+O_TE)
        ld    d,(ix+O_TE+1)
        ld    a,d
        or    e
        jr    nz,nt_t
        inc   e
nt_t:
        ld    hl,0                  ; HL = DE x B (16 bits)
        ld    a,b
        ld    b,8
nt_mul:
        add   hl,hl
        rla
        jr    nc,nt_mn
        add   hl,de
nt_mn:
        djnz  nt_mul
        ld    (ix+O_TL),l
        ld    (ix+O_TL+1),h
        pop   hl
        ld    a,(hl)
        inc   hl
        ld    c,a                   ; C bit 7: the last note
        and   0x7F
        cp    0x7F
        jp    z,ex_end              ; a pause
        jr    nt_play
nt_long:
        and   7                     ; time_left = (op & 7) << 8 | byte
        ld    (ix+O_TL+1),a
        ld    a,(hl)
        inc   hl
        ld    (ix+O_TL),a
        ld    a,(FX_OP)
        and   0x10
        jp    nz,ex_end             ; a pause
        ld    a,(hl)
        inc   hl
        and   0x7F
        ld    c,0
nt_play:                            ; A = the note, C = last, IY = dest
        push  hl
        push  bc
        ld    e,(ix+O_TL)
        ld    d,(ix+O_TL+1)
        ld    (iy+O_TL),e           ; dest.time_left = time_left
        ld    (iy+O_TL+1),d
        ex    de,hl
        ld    e,(iy+O_INP)
        ld    d,(iy+O_INP+1)
        or    a
        sbc   hl,de
        ld    (iy+O_NL),l           ; note_length = it - inter_note_pause
        ld    (iy+O_NL+1),h
        ld    l,a                   ; note += transpose (16 bits, signed)
        ld    h,0
        ld    e,(iy+O_TR)
        ld    d,(iy+O_TR+1)
        add   hl,de
        ld    de,12
nt_neg:
        bit   7,h
        jr    z,nt_pos
        add   hl,de
        jr    nt_neg
nt_pos:
        ld    de,0                  ; DE = the octave, HL = the note
        ld    bc,-12
nt_dv:
        add   hl,bc
        jr    nc,nt_dd
        inc   de
        jr    nt_dv
nt_dd:
        ld    bc,12
        add   hl,bc
        ld    (iy+O_HO),0
        ld    (iy+O_HO+1),0
        ld    (iy+O_HCN),1
        ld    (iy+O_HCN+1),0
        push  iy
        pop   bc
        ld    a,c
        cp    low (FXS + 3 * CHSZ)
        jr    nz,nt_tone
        ld    a,l                   ; channel 3: hull = 196 + note x 12,
        add   a,a                   ; freq = 384 - 64 x octave
        add   a,l
        add   a,a
        add   a,a
        ld    c,a
        ld    b,0
        ld    hl,196
        add   hl,bc
        ld    (iy+O_HC),l
        ld    (iy+O_HC+1),h
        ex    de,hl
        add   hl,hl
        add   hl,hl
        add   hl,hl
        add   hl,hl
        add   hl,hl
        add   hl,hl
        ex    de,hl
        ld    hl,384
        or    a
        sbc   hl,de
        jr    nt_setf
nt_tone:
        ld    a,l                   ; freq = pcjr_freq_table[note] >> octave
        add   a,a
        ld    c,a
        ld    b,0
        ld    hl,fx_pcjr
        add   hl,bc
        ld    a,(hl)
        inc   hl
        ld    h,(hl)
        ld    l,a
        ld    a,d
        or    a
        jr    nz,nt_z
        ld    a,e
        cp    16
        jr    nc,nt_z
        or    a
        jr    z,nt_setf
        ld    b,a
nt_sh:
        srl   h
        rr    l
        djnz  nt_sh
        jr    nt_setf
nt_z:
        ld    hl,0
nt_setf:
        ld    (iy+O_FQ),l
        ld    (iy+O_FQ+1),h
        ld    (iy+O_BF),l
        ld    (iy+O_BF+1),h
        pop   bc
        pop   hl
        bit   7,c
        jr    nz,ex_end
        ld    a,(hl)                ; the next note opcode
        inc   hl
        ld    (FX_OP),a
        jp    nt_lp

ex_end:
        ld    ix,(FX_CUR)
        ld    a,(ix+O_TL)
        or    (ix+O_TL+1)
        jr    z,ex_stop
        ld    de,(FX_PB)
        or    a
        sbc   hl,de
        ld    (ix+O_NC),l
        ld    (ix+O_NC+1),h
        ret
ex_stop:
        ld    (ix+O_NC),a
        ld    (ix+O_NC+1),a
fx_chk:                             ; check_stopped: no channel 0-3 has time
        ld    hl,FXS
        ld    de,CHSZ
        ld    b,4
fc_lp:
        ld    a,(hl)
        inc   hl
        or    (hl)
        dec   hl
        ret   nz
        add   hl,de
        djnz  fc_lp
        xor   a
        ld    (FX_RUN),a
        ret

; HL = &channel word C of IX
ch_word:
        push  ix
        pop   hl
        ld    a,c
        add   a,a
        add   a,l
        ld    l,a
        ret   nc
        inc   h
        ret

; clear_channel (the 0xFA / 0xFD form): every word but time_left, tempo,
; note_length and the unused tail
ch_clear:
        push  ix
        pop   hl
        inc   hl
        inc   hl
        xor   a
        ld    b,12                  ; next_cmd .. volume_delta
cc_1:
        ld    (hl),a
        inc   hl
        djnz  cc_1
        inc   hl                    ; tempo kept
        inc   hl
        ld    b,4                   ; inter_note_pause, transpose
cc_2:
        ld    (hl),a
        inc   hl
        djnz  cc_2
        inc   hl                    ; note_length kept
        inc   hl
        ld    b,16                  ; hull_curve .. freqmod_modulo
cc_3:
        ld    (hl),a
        inc   hl
        djnz  cc_3
        ret

; ---------------------------------------------------------------- AY
; the four channels -> FX_NEW (registers 0-10; 11-13 stay 0).  FX_K keeps
; per AY channel: the voice's attenuation (16 = none) for the noise voice's
; placement.
; CUTSCENE-SLOW (2026-11-24): the four channels' keys (rg_chan: the
; attenuation and freq >> 6) against the last tick's; stored.  Z = none
; changed.  (Heavy effects change their registers about once a frame while
; the player ticks ~5 times: the mapping is skipped on the others.)
        macro FK_CH ch, key
        ld    hl,(ch + O_FQ)        ; rg_chan: B = freq bits 13-6,
        ld    a,h                   ; C = bits 15-14
        rlca
        rlca
        and   3
        ld    c,a
        ld    a,l
        rla
        rl    h
        rla
        rl    h
        ld    b,h
        ld    hl,(ch + O_VO)
        ld    a,h
        or    l
        jr    z,.off
        ld    a,(ch + O_TL)
        ld    l,a
        ld    a,(ch + O_TL + 1)
        or    l
        jr    z,.off
        ld    a,(ch + O_VO + 1)
        rrca
        rrca
        rrca
        rrca
        and   15
        cpl
        and   15                    ; 15 - (volume >> 12)
        jr    .cmp
.off:
        ld    a,15
.cmp:
        ld    hl,key                ; equal -> no stores
        cp    (hl)
        jr    nz,.s0
        inc   l
        ld    a,b
        cp    (hl)
        jr    nz,.s1
        inc   l
        ld    a,c
        cp    (hl)
        jr    z,.nx
        jr    .s2
.s0:
        ld    (hl),a
        inc   l
        ld    a,b
.s1:
        ld    (hl),a
        inc   l
        ld    a,c
.s2:
        ld    (hl),a
        inc   e
.nx:
        endm

fx_keys:
        ld    e,0                   ; E = the changes
        FK_CH FXS, FX_KEY
        FK_CH FXS + CHSZ, FX_KEY + 3
        FK_CH FXS + 2 * CHSZ, FX_KEY + 6
        FK_CH FXS + 3 * CHSZ, FX_KEY + 9
        ld    a,e
        or    a
        ret

; a tone voice (rg_tone inline): voice vc's key -> AY channel ac
; (SFX-CENTRE: voice 0 -> B, 1 -> A, 2 -> C; tools/mkfx.py TONE_AY)
        macro RG_T vc, ac
        ld    a,16                  ; (none)
        ld    (FX_K + ac),a
        ld    a,(FX_KEY + 3 * vc)    ; the attenuation
        cp    15
        jr    nc,.n
        ld    b,a
        ld    de,(FX_KEY + 3 * vc + 1)   ; the period
        ld    a,d                   ; audible (<= 20 kHz): period 0 or >= 6
        or    a
        jr    nz,.a
        ld    a,e
        or    a
        jr    z,.a
        cp    6
        jr    c,.n
.a:
        ld    a,b
        ld    (FX_K + ac),a          ; the voice's attenuation
        push  bc
        call  ay_period             ; HL = the AY period
        pop   bc
        ld    (FX_NEW + 2 * ac),hl
        ld    a,(FX_NEW + 7)        ; the mixer: tone ac on
        and   0xFF ^ (1 << ac)
        ld    (FX_NEW + 7),a
        ld    e,b
        ld    d,0
        ld    hl,fx_level
        add   hl,de
        ld    a,(hl)
        ld    (FX_NEW + 8 + ac),a
.n:
        endm

fx_regs:
        ld    hl,FX_NEW             ; (one page: INC L)
        xor   a
        ld    (hl),a                ; 0-6: periods, noise
        inc   l
        ld    (hl),a
        inc   l
        ld    (hl),a
        inc   l
        ld    (hl),a
        inc   l
        ld    (hl),a
        inc   l
        ld    (hl),a
        inc   l
        ld    (hl),a
        inc   l
        ld    (hl),0x3F             ; 7: the mixer, all off
        inc   l
        ld    (hl),a                ; 8-10: levels
        inc   l
        ld    (hl),a
        inc   l
        ld    (hl),a
        RG_T  0, 1                  ; CUTSCENE-SLOW step 2: the tone
        RG_T  1, 0                  ; voices unrolled (fixed addresses)
        RG_T  2, 2
        ld    iy,FX_KEY + 9
        ld    a,(iy+0)              ; channel 3: the noise voice
        ld    e,(iy+1)
        ld    d,(iy+2)
        cp    15
        ret   nc
        ld    (FX_P),a              ; its attenuation
        ld    a,e                   ; the noise register: (freq >> 6) & 7
        and   7
        ld    c,a
        and   3
        ld    b,a                   ; B = the rate
        bit   2,c
        jr    z,rg_per
        cp    3                     ; white noise: an AY noise period
        jr    z,rg_w3
        ld    e,b
        ld    d,0
        ld    hl,fx_noise
        add   hl,de
        ld    l,(hl)
        ld    h,0
        jr    rg_wk
rg_w3:
        call  rg_p2
        call  ay_period
        ld    a,h
        or    a
        jr    nz,rg_w31
        ld    a,l
        cp    32
        jr    c,rg_w1
rg_w31:
        ld    hl,31
rg_w1:
        ld    a,l
        or    a
        jr    nz,rg_wk
        inc   l
rg_wk:
        ld    c,2                   ; kind: noise
        jr    rg_x
rg_per:                             ; periodic noise: a tone at shift / 15
        ld    a,b
        cp    3
        jr    z,rg_p3
        ld    e,b
        ld    d,0
        ld    hl,fx_ntone
        add   hl,de
        add   hl,de
        ld    a,(hl)
        inc   hl
        ld    h,(hl)
        ld    l,a
        jr    rg_pk
rg_p3:
        call  rg_p2                 ; (p2 x 15 x 143 + 128) >> 8, <= 4095
        ld    a,d
        or    e
        jr    nz,rg_p3a
        ld    d,4
rg_p3a:
        ld    h,d
        ld    l,e
        add   hl,hl
        add   hl,hl
        add   hl,hl
        add   hl,hl
        or    a
        sbc   hl,de                 ; x 15
        ex    de,hl
        call  ay_mul143
        ld    a,h
        cp    0x10
        jr    c,rg_pk
        ld    hl,4095
rg_pk:
        ld    c,1                   ; kind: tone
rg_x:                               ; C = kind, HL = period: the channel
        ld    de,FX_K               ; a free AY channel: B, C, A
        ld    b,1                   ; (SFX-CENTRE; tools/mkfx.py NOISE_ORDER)
        ld    a,(FX_K+1)
        cp    16
        jr    z,rg_put
        inc   b
        ld    a,(FX_K+2)
        cp    16
        jr    z,rg_put
        ld    b,0
        ld    a,(FX_K)
        cp    16
        jr    z,rg_put
        ld    b,1                   ; else the quietest (the largest
        ld    a,(FX_K+1)            ; attenuation; ties: B, C, A)
        ld    e,a
        ld    a,(FX_K+2)
        cp    e
        jr    z,rg_q1
        jr    c,rg_q1
        ld    b,2
        ld    e,a
rg_q1:
        ld    a,(FX_K)
        cp    e
        jr    z,rg_q2
        jr    c,rg_q2
        ld    b,0
        ld    e,a
rg_q2:
        ld    a,(FX_P)
        cp    e
        jr    z,rg_rep
        ret   nc                    ; quieter than the quietest: dropped
rg_rep:
        push  hl                    ; the replaced voice's registers off:
        push  bc                    ; its tone bits back on in the mixer
        ld    a,9                   ; (tone + noise off), its period 0
        call  rg_bit0
        ld    hl,FX_NEW
        ld    a,b
        add   a,a
        add   a,l
        ld    l,a
        xor   a
        ld    (hl),a
        inc   hl
        ld    (hl),a
        pop   bc
        pop   hl
rg_put:
        ld    a,(FX_P)              ; A = the attenuation
        dec   c
        jr    z,rg_tone             ; a tone voice on channel B (= the
                                    ; AY channel in B)
        ld    a,l                   ; noise: register 6, the noise bit
        ld    (FX_NEW+6),a
        ld    a,(FX_P)
        push  af
        ld    a,8
        jr    rg_lv
; HL = the period, A = the attenuation, B = the AY channel
rg_tone:
        push  af
        push  hl
        ld    hl,FX_NEW
        ld    a,b
        add   a,a
        add   a,l
        ld    l,a
        pop   de
        ld    (hl),e
        inc   hl
        ld    (hl),d
        ld    a,1
rg_lv:                              ; A = the mixer bit (channel 0), the
        call  rg_bit                ; attenuation on the stack: the level
        pop   af
        ld    e,a
        ld    d,0
        ld    hl,fx_level
        add   hl,de
        ld    a,(hl)
        ld    hl,FX_NEW+8
        ld    e,b
        add   hl,de
        ld    (hl),a
        ret
; IY = a channel -> DE = freq >> 6, A = its attenuation (15 when silent).
; Through the channel page (H = high FXS, L = IY's low byte + the field).
; Keeps BC, HL.
rg_chan:
        push  hl
        ld    a,iyl
        add   a,O_FQ
        ld    l,a
        ld    h,high FXS
        ld    e,(hl)                ; freq
        inc   l
        ld    d,(hl)
        ld    a,e
        rla
        rl    d
        rla
        rl    d
        ld    e,d                   ; E = freq bits 13-6
        ld    a,(hl)
        rlca
        rlca
        and   3
        ld    d,a                   ; D = freq bits 15-14
        inc   l                     ; volume
        ld    a,(hl)
        inc   l
        or    (hl)
        jr    z,rc_off0
        ld    a,iyl                 ; time_left
        ld    l,a
        ld    a,(hl)
        inc   l
        or    (hl)
        jr    z,rc_off0
        ld    a,iyl
        add   a,O_VO + 1
        ld    l,a
        ld    a,(hl)
        rrca
        rrca
        rrca
        rrca
        and   15
        cpl
        and   15                    ; 15 - (volume >> 12)
        pop   hl
        ret
rc_off0:
        pop   hl
rc_off:
        ld    a,15
        ret
; DE = channel 2's period (freq >> 6)
rg_p2:
        ld    de,(FX_KEY + 7)       ; CUTSCENE-SLOW: fx_keys stored it
        ret
; C = a channel -> A = its attenuation, DE = its period: fx_keys' copy
; (CUTSCENE-SLOW: read once a tick).  Keeps BC, HL.
rg_key:
        push  hl
        ld    a,c
        add   a,a
        add   a,c
        add   a,low FX_KEY
        ld    l,a
        ld    h,high FX_KEY
        ld    a,(hl)
        inc   l
        ld    e,(hl)
        inc   l
        ld    d,(hl)
        pop   hl
        ret
; A = the mixer bits for channel 0, B = the channel: mixer &= ~(A << B)
rg_bit:
        push  bc
        inc   b
        jr    rgb_2
rgb_1:
        add   a,a
rgb_2:
        djnz  rgb_1
        pop   bc
        cpl
        ld    e,a
        ld    a,(FX_NEW+7)
        and   e
        ld    (FX_NEW+7),a
        ret
; A = the mixer bits for channel 0, B = the channel: mixer |= A << B
rg_bit0:
        push  bc
        inc   b
        jr    rgc_2
rgc_1:
        add   a,a
rgc_2:
        djnz  rgc_1
        pop   bc
        ld    e,a
        ld    a,(FX_NEW+7)
        or    e
        ld    (FX_NEW+7),a
        ret

; DE = an SN period (10 bits; 0 = 0x400) -> HL = (p x 143 + 128) >> 8:
; p x 15 + 128 (16 bits) plus p x 128 = (p >> 1) << 8 | (p & 1) << 7
ay_period:
        ld    a,d
        or    e
        jr    nz,ap_1
        ld    d,4
ap_1:
        ld    h,d
        ld    l,e
        add   hl,hl
        add   hl,hl
        add   hl,hl
        add   hl,hl
        or    a
        sbc   hl,de
        ld    bc,128
        add   hl,bc                 ; HL = p x 15 + 128
        srl   d
        rr    e                     ; DE = p >> 1, CF = p & 1
        ld    a,0
        rra                         ; A = (p & 1) << 7
        add   a,l                   ; the low byte's carry only
        ld    a,h
        adc   a,e
        ld    l,a
        ld    a,d
        adc   a,0
        ld    h,a
        ret
; DE (any 16 bits) x 143 + 128, >> 8 -> HL (the periodic noise, rate 3)
ay_mul143:
        ld    a,143
        call  mul8x16               ; C:HL
        ld    de,128
        add   hl,de
        jr    nc,am_n
        inc   c
am_n:
        ld    l,h
        ld    h,c
        ret

        include "fx_data.inc"       ; the tables and the programs (generated)
fx_end:
        assert fx_end <= 0x10000
