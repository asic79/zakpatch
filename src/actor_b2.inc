; SPDX-FileCopyrightText: 2026 asic79
; SPDX-License-Identifier: GPL-3.0-or-later
; ==================== ACTOR-SYS (2026-11-22): the always-mapped helpers
; Block 2 at ACT_B2 (0xB300; rule (a) - audited free, HYPOTHESES.md ACTOR-SYS
; step 2 H1).  The actor core and the costume slot live in BASE RAM BLOCK 1
; (0x4000-0x7FFF in config 0 with the ASIC hidden - src/actor_b1.inc); the
; room's mask (RAM bank 4), the actor records (RAM bank 5) and the sprite
; registers (the ASIC page) all share that 0x4000 window, so every access to
; them goes through these helpers and the 256-byte bounce ACT_TILE (0xB400).
; Every bank switch uses cfg_set / rm_set (CFG_LIVE / RMR2_LIVE first), so the
; split interrupt restores whatever state it interrupted.

; act_pass_b2 - once per pass, from cam_pass (bank 5 in, config 5): snapshot
; what the core needs into ACT_TILE, then run the core in block 1.  Leaves
; bank 5 in (cam_pass's contract).  Snapshot layout (ACT_SNAP_LEN bytes):
;   +0 CURRENT_ROOM  +1 CAM_X  +2 RR_BLANK  +3 0
;   +4 + 8*(actor-1), actors 1..12: room, x, y, visible, moving, facing,
;      costume, the walk box's mask byte (0 = none / no box)
act_pass_b2:
        ld    a,(ACT_READY)         ; the boot found the actor page
        or    a
        ret   z
        ld    de,ACT_TILE
        ld    a,(CURRENT_ROOM)
        ld    (de),a
        inc   de
        ld    a,(CAM_X)
        ld    (de),a
        inc   de
        ld    a,(RR_BLANK)
        ld    (de),a
        inc   de
        xor   a
        ld    (de),a
        inc   de
        ld    hl,COSTUMES+1         ; PERF-SNAP: the costumes and the
        push  hl                    ; records walked by pointer (actor 1..12)
        ld    hl,ACTORS+24
apb_actor:                          ; HL = &record, DE = the snapshot,
        ldi                         ; (SP) = &COSTUMES[actor]
        ldi                         ; room, x, y, visible, moving
        ldi
        ldi
        ldi
        ld    a,(hl)                ; +5 walkbox
        inc   hl
        ldi                         ; +6 facing
        ld    bc,24-7
        add   hl,bc                 ; the next record
        ex    (sp),hl
        ldi                         ; the costume
        ex    (sp),hl               ; (SP) = the next costume
        push  hl                    ; the next record
        ld    c,a                   ; the walk box's mask byte
        inc   a                     ; (0: no walk box, no mask)
        jr    z,apb_mask
        ld    a,c
        ld    hl,NBCOUNT
        cp    (hl)
        ld    a,0
        jr    nc,apb_mask
        push  de
        call  bfa_rec               ; HL = &box record (the room page window)
        ld    de,6
        add   hl,de
        ld    a,(hl)                ; uy ly ulx urx llx lrx MASK flags
        pop   de
apb_mask:
        ld    (de),a
        inc   de
        pop   hl
        ld    a,e
        cp    (ACT_TILE+ACT_SNAP_LEN) & 0xFF
        jr    nz,apb_actor
        pop   hl
        ld    a,0xC0                ; block 1 in: config 0, the ASIC hidden
        call  cfg_set
        ld    a,(RMR2_BASE)
        and   0xE7
        call  rm_set
        call  ACT_CORE
        jp    ibank_in              ; bank 5 again

; b2_get4 - HL = a RAM bank 4 address -> ACT_TILE (256 bytes).  Called from
; block 1 (config 0, ASIC hidden); returns there.  b2_getb: A = the bank's
; config (0xC5: bank 5 - ACTOR-DRAW S3b's event ring).  b2_getn: BC = the
; length too (PERF-EVQ; cfg_set keeps BC - same bytes as before).
b2_get4:
        ld    a,0xC4
b2_getb:
        ld    bc,256
b2_getn:
        call  cfg_set
        ld    de,ACT_TILE
        ldir
        ld    a,0xC0
        jp    cfg_set

; b2_put_spr - DE = a sprite RAM address (ASIC_SPRRAM + 256 * channel):
; ACT_TILE -> sprite RAM.  Called from block 1; returns there.
; b2_spr_copy (TILE-MOVE): HL -> DE, 256 bytes, the ASIC page in - one tile
; from channel to channel; HL / DE come back 256 on (the next tile).
b2_put_spr:
        ld    hl,ACT_TILE
b2_spr_copy:
        ld    a,(RMR2_BASE)         ; the ASIC page visible
        call  rm_set
        call  sp_copy               ; PERF-TILE: the script page's copy
b2_hide:
        ld    a,(RMR2_BASE)
        and   0xE7
        jp    rm_set
; b2_regs_now (ACTOR-COMMIT H2): SPR_IMG -> the ASIC now (ac_commit, the
; beam below the band).  Called from block 1; returns there.
b2_regs_now:
        ld    a,(RMR2_BASE)         ; the ASIC page visible
        call  rm_set
        call  spr_out
        jr    b2_hide

; S1 SPRITE-BORDER (2026-12-15; ACTOR-COMMIT 2026-12-16): the published
; register image (SPR_IMG) -> the ASIC (visible): channels 1-15's X / Y /
; magnification, then the sprite pens 2-15 (pen 1 is the crosshair's).
; spr_commit from at_spr (the bottom border, SPR_RDY = 1); spr_out also from
; cp_commit (a camera step, after its bottom-border wait).  ~0.6 ms.  Here
; (block 2 RAM, always mapped - the split handler's code, rule (b)) in place
; of b2_regs, which wrote the image from ACT_TILE wherever the beam was.
spr_commit:
        xor   a
        ld    (SPR_RDY),a
spr_out:
        ld    hl,SPR_IMG
        ld    de,ASIC_SPR+8         ; channel 1
        ld    a,15
spo_ch:
        ld    bc,5
        ldir
        inc   e                     ; the next channel (+8; E stays < 0x80)
        inc   e
        inc   e
        dec   a
        jr    nz,spo_ch
        ld    de,ASIC_SPRPAL+2      ; pen 2
        ld    c,28                  ; (B = 0 after the ldir)
        ldir
        ret
; ROOM-COLOR (2026-11-22): RC_ON's boot value - the boot copy of this blob
; zeroes it (power-on RAM is not zero on the real machine)
        defs  RC_ON - $, 0          ; PERF-SNAP: free (the pin below)
rc_on_boot:
        defb  0
act_b2_end:
