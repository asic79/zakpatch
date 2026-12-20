; SPDX-FileCopyrightText: 2026 asic79
; SPDX-License-Identifier: GPL-3.0-or-later
; ==================== PERF-CLIP (2026-12-06): the core's overflow
; (block 1, the slot blob's tail past slot_code_end - the core is full).
; From aco_moved: a clipped picture (AL_PI 0) with ACT_HDR / AC_LEFT /
; AC_TOP set for the current camera.  When only the camera moved and the
; step only HIDES more of the picture, its tiles in sprite RAM are the old
; clip of the same picture: each is read back (b2_spr_copy, as TILE-MOVE),
; the columns / band rows now outside the window zeroed (act_full past its
; copy, acl_rc) and written back - no SLOT_DRAW.  It hides more when the
; camera moved left (the picture moves right) and its left edge was not cut
; (old AC_LEFT >= 0), or moved right and its right edge was not cut
; (0 <= old AC_LEFT + 2 W <= 320).  Else, as before: aco_build.
ac_reclip:
        ld    a,(iy+1)              ; x and (elevated) y unchanged
        cp    (ix+AL_X)
        jp    nz,aco_build
        call  ac_ey
        cp    (ix+AL_Y)
        jp    nz,aco_build
        ld    e,(ix+AL_CAM)         ; HL = 8 * (camera - old camera)
        ld    d,0
        ld    a,(AC_SNAP+1)
        ld    l,a
        ld    h,d
        or    a
        sbc   hl,de
        add   hl,hl
        add   hl,hl
        add   hl,hl
        ld    a,h                   ; bit 7: the camera moved left
        ld    de,(AC_LEFT)
        add   hl,de                 ; HL = the old AC_LEFT
        rla
        jr    nc,arc_r
        bit   7,h                   ; moved left: the old left edge in
        jp    nz,aco_build
        jr    arc_ok
arc_r:
        push  hl                    ; (the old AC_LEFT, for arc_ok)
        ld    e,(ix+AL_W)           ; moved right: the old right edge in
        ld    d,0
        add   hl,de
        add   hl,de
        ld    de,321
        or    a
        sbc   hl,de                 ; (unsigned: an old left < 0 fails too)
        pop   hl
        jp    nc,aco_build
arc_ok:
        ; PERF-RECLIP (2026-12-08): no round trip - x / y unchanged, so the
        ; band rows are as before (already 0); only the columns act_full
        ; now hides that the old clip showed are zeroed, in place in sprite
        ; RAM (p0_sprz, cart page 0): [lo_old, min(lo_new, hi_old)) and
        ; [max(hi_new, lo_old), hi_old).
        ld    de,(AC_LEFT)          ; HL = the old AC_LEFT, DE = the new
        push  de
        ld    (AC_LEFT),hl
        ld    a,1
        ld    (acl_rc),a            ; act_full: acl_lo / acl_hi only
        call  act_full
        ld    hl,(acl_lo)           ; L = lo_old, H = hi_old
        ex    (sp),hl
        ld    (AC_LEFT),hl
        call  act_full
        xor   a
        ld    (acl_rc),a
        pop   de                    ; E = lo_old, D = hi_old
        ld    a,(acl_lo)            ; [lo_old, min(lo_new, hi_old))
        cp    d
        jr    c,arc_s1
        ld    a,d
arc_s1: ld    b,e
        call  arc_span
        ld    a,(acl_hi)            ; [max(hi_new, lo_old), hi_old)
        cp    e
        jr    nc,arc_s2
        ld    a,e
arc_s2: ld    b,a
        ld    a,d
        call  arc_span
        ld    a,(AC_SNAP+1)
        ld    (ix+AL_CAM),a
        jp    aco_regs
; columns [B, A) of the channel's tiles zeroed in sprite RAM (none if A <= B).
; Keeps DE.
arc_span:
        sub   b
        ret   z
        ret   c
        push  de
        ld    c,a                   ; the width
        ld    a,(ix+AL_CH)
        add   a,ASIC_SPRRAM>>8
        ld    h,a
        ld    l,b
        ld    e,(ix+AL_NT)
        call  b0_in
        call  p0_sprz
        call  b0_out
        pop   de
        ret

; PERF-EVQ (2026-12-07): the core's per-pass copy of the engine's event ring
; (bank 5 from EVQ_P: the next-entry pointer, then EVQ_N entries of 3 bytes)
; into ACT_TILE for slot_events.  The pointer (2 bytes) every pass; the
; pointer and the entries (2 + 3 * EVQ_N bytes, was 256) only when it moved
; since the last copy (AC_EVP).  Unmoved, slot_events reads no entry: after
; a pass that read entries its cssl_rd equals the pointer (it reads until
; caught up), and an invalid pointer returns before any entry is read.
; (Here, not in the core: the e2e build's core had 15 bytes left.)
ac_evfetch:
        ld    hl,EVQ_P
        ld    bc,2
        ld    a,0xC5
        call  b2_getn
        ld    hl,(ACT_TILE)
        ld    de,(AC_EVP)
        or    a
        sbc   hl,de
        ret   z
        add   hl,de
        ld    (AC_EVP),hl
        ld    hl,EVQ_P
        ld    bc,2 + 3 * EVQ_N
        ld    a,0xC5
        jp    b2_getn

; ACTOR-COMMIT (2026-12-16, ACTOR-GLITCH-HW): a new picture's tiles reach
; sprite RAM in a bottom border, top tile first, ahead of the beam, with its
; registers (S1's publish) - never part old, part new, never the new picture
; at the old place.  ACT_PIC (5 tiles) stages them: no new RAM.
; ac_stage (aco_tile): tile AC_K.  A position-independent picture: ACT_PIC's
; 16 rows already are the tile.  Else the masked / clipped tile (ac_tile ->
; ACT_TILE) back over the same 16 rows (each tile reads only its own rows;
; the slot's cached picture is voided by aco_regs - DREAM-JITTER).
ac_stage:
        ld    a,(AC_PI)
        or    a
        ret   nz
        call  cssl_ca_mat           ; SLOT-STAGE: a cache hit's ACT_PIC first
        call  ac_tile
        ld    a,(AC_K)
        add   a,ACT_PIC>>8
        ld    d,a
        ld    e,0
        ld    hl,ACT_TILE
        jp    sp_copy
; ac_commit (aco_regs' tail, a staged picture): IX = its AC_LAST record.
; H2 (2026-12-16): the image to SPR_IMG unflagged (the bottom border must not
; show new places before their tiles), tile 0 to the bounce, HALT until the
; verbs split (VRB_FRM: the beam has left the band, line ~142), then the
; registers straight to the ASIC and the tiles top first - ~100 lines ahead
; of H1's bottom-border start.  A camera step pending: its registers at
; cp_commit's border (step_pend 2), the tiles at once, as before.
ac_commit:
        call  ac_regs_img
        xor   a
        ld    (AC_K),a
        call  acm_get               ; tile 0 -> ACT_TILE, before the wait
        ld    hl,step_pend
        ld    a,(hl)
        or    a
        jr    z,acm_v
        ld    (hl),2
        jr    acm_t
acm_v:
        ld    hl,VRB_FRM
        ld    a,(hl)
        ei                          ; (on in every pass; the HALT needs it)
acm_w:
        halt
        cp    (hl)
        jr    z,acm_w
        call  b2_regs_now           ; the places (the beam below the band)
acm_t:
        ld    a,(AC_K)
        add   a,(ix+AL_CH)
        add   a,ASIC_SPRRAM>>8
        ld    d,a
        ld    e,0
        call  b2_put_spr            ; ACT_TILE -> the channel's sprite RAM
        ld    hl,AC_K
        inc   (hl)
        ld    a,(hl)
        cp    (ix+AL_NT)
        ret   z
        call  acm_get
        jr    acm_t
acm_get:                            ; ACT_PIC's tile AC_K -> ACT_TILE
        ld    a,(CS_LAZY)           ; SLOT-STAGE: a cache hit's tiles come
        or    a                     ; straight from bank 6
        jr    z,acm_pic
        ld    hl,AC_K
        add   a,(hl)
        ld    h,a
        ld    l,0
        ld    de,ACT_TILE
        jp    C6_COPY
acm_pic:
        ld    a,(AC_K)
        add   a,ACT_PIC>>8
        ld    h,a
        ld    l,0
        ld    de,ACT_TILE
        jp    sp_copy
; ac_regs_img (ac_regs_out, ac_commit): AC_REGS + the slot's pens -> SPR_IMG,
; SPR_RDY 0 first (the handler never takes half an image; a newer image
; replaces an uncommitted one).  The caller flags it (or not).
ac_regs_img:
        xor   a
        ld    (SPR_RDY),a
        ld    hl,AC_REGS
        ld    de,SPR_IMG
        ld    bc,75
        ldir
        ld    hl,(AC_PALP)
        ld    c,28                  ; (B = 0 after the ldir)
        ldir
        ret
