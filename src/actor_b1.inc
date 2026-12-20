; SPDX-FileCopyrightText: 2026 asic79
; SPDX-License-Identifier: GPL-3.0-or-later
; ==================== ACTOR-SYS (2026-11-22): the actor core
; Runs in BASE RAM BLOCK 1 (0x4000-0x7FFF in config 0 with the ASIC hidden),
; once per pass, from act_pass_b2 (src/actor_b2.inc) with the snapshot of the
; actor records in ACT_TILE.  Each drawable actor (visible, in the current
; room, costume != 0) becomes a column of hardware sprites - 16 x 16 pixels
; each, x-magnification 4 (one sprite pixel = one mode-0 pixel = two art
; pixels), y-magnification 1 - on channels 1-15, the front-most actor (the
; largest y) on the lowest channel (the highest sprite priority).  The
; picture comes from the COSTUME SLOT (src/actor_slot.inc, docs/ACTOR-SLOT.md);
; the core clips it to the room band and the camera window and clears the
; pixels the room's foreground covers (the depth mask, when the actor's walk
; box has a mask).  Sprite RAM is rebuilt only when the picture, the position,
; the camera or the channel changes; the registers are written every pass.
;
; Block 1 map (rule (a) throughout; audited free - ACTOR-SYS step 2 H1):
;   0x4000-0x4FFF  this core                 0x5000-0x5FFF  the slot's code
;   0x6000-0x6AFF  the room mask (copied)    0x6B00-0x79FF  the slot's space
;   0x7900-0x7AEF  the core's variables      0x7AF0-0x7AFF  ACT_HDR
;   0x7B00-0x7FFF  ACT_PIC (16 x 80 pens; ACTOR-DRAW S4 - 5 sprite rows)

act_core:
        ld    hl,ACT_TILE
        ld    de,AC_SNAP
        ld    bc,ACT_SNAP_LEN
        ldir
        ld    a,(step_pend)         ; SCROLL-SLUG H2: a recorded camera step -
        or    a                     ; the sprites for the NEW window (cp_commit
        jr    z,ac_nostep           ; shows both in one frame)
        ld    a,(step_nx+1)
        ld    (AC_SNAP+1),a
ac_nostep:
        ld    hl,AC_RESYNC          ; SAVELOAD-RESYNC: after a load the saved
        ld    a,(hl)                ; records (AC_LAST, AC_ROOM, cssl_lpic, the
        or    a                     ; pen tables) describe the saver's sprites,
        jr    z,ac_norsy            ; mask, cache and colours, not this
        xor   a                     ; machine's: every actor anew - the cache
        ld    (hl),a                ; empty, the picture composed again (no
        ld    (cssl_lact),a         ; actor 0: CS_LAZY is then set / cleared
                                    ; by that draw before any use), the pen
                                    ; tables rebuilt (their keys 0xFF), the
        ld    hl,CS_CA_TAG          ; room-change path (mask, object masks,
                                    ; AC_LAST, every actor's first call)
        ld    b,CS_CA_N * CS_CA_TL
ac_rsyt: ld   (hl),a
        inc   l
        djnz  ac_rsyt
        dec   a
        ld    (AC_ROOM),a
        ld    h,a
        ld    l,a
        ld    (cssl_xkey),hl
ac_norsy:
        ld    a,(AC_INIT)
        or    a
        jr    nz,ac_inited
        inc   a
        ld    (AC_INIT),a
        ld    a,0xFF
        ld    (AC_ROOM),a           ; force the first mask copy
        ld    (AC_EVP),a            ; PERF-EVQ: no ring copied yet (a low
                                    ; byte 0xFF is never a valid pointer's)
        call  SLOT_INIT             ; HL = the slot's 14 pens (pens 2-15)
        ld    (AC_PALP),hl
ac_inited:
        call  ac_evfetch            ; ACTOR-DRAW S3b: the engine's animation
                                    ; events (bank 5's ring) -> ACT_TILE, then
                                    ; the slot reads them - every pass, before
                                    ; anything reuses ACT_TILE (PERF-EVQ: the
                                    ; entries only when the pointer moved -
                                    ; actor_clip.inc)
        ld    hl,ACT_TILE
        ld    de,AC_SNAP
        call  SLOT_EVENTS
        ld    a,(AC_SNAP+2)         ; RR_BLANK: a render's band is black -
        or    a                     ; no actor shows
        jp    nz,ac_hide_all
        ld    a,(AC_SNAP)
        ld    hl,AC_ROOM
 ifdef  PLAYABLE
        cp    (hl)
        jr    z,ac_room_chk
 else
        cp    (hl)
        jr    z,ac_room_same
 endif
        ld    (hl),a                ; a new room: its mask, every actor anew
 ifdef  PLAYABLE
        xor   a                     ; DEPTH-OBJMASK: the drawn objects' masks
        ld    (om_stale),a          ; over the room's
        call  om_clear              ; OM-DEFER: nothing pending
        call  om_build
        call  os_build
        ld    (om_sum),hl           ; DEPTH-OBJMASK H3: this room's first
        call  sg_build              ; OM-SIG: and its plane map
 endif
        call  ac_getmask
        ld    hl,AC_LAST
        ld    b,12*AL_SZ
ac_inv:
        ld    (hl),0
        inc   hl
        djnz  ac_inv
        ld    hl,AC_FIRSTA
        ld    b,12
ac_fst:
        ld    (hl),1
        inc   hl
        djnz  ac_fst
 ifdef  PLAYABLE
        jr    ac_room_same
ac_room_chk:
        ld    a,(om_stale)          ; DEPTH-OBJMASK: an object changed - the
        or    a                     ; mask again, every actor re-rendered
        jr    z,ac_room_same
        ld    hl,AC_SNAP+4          ; DEPTH-OBJMASK H2: only while an actor
        ld    b,12                  ; shows in this room (masks only matter
        ld    a,(AC_SNAP)           ; for actors) - else the flag waits
        ld    c,a
acr_any:
        ld    a,(hl)                ; the actor's room
        cp    c
        jr    nz,acr_nx
        inc   hl
        inc   hl
        inc   hl
        ld    a,(hl)                ; visible
        dec   hl
        dec   hl
        dec   hl
        or    a
        jr    z,acr_nx
 ifdef  NO_OMDEFER                  ; (test hook: the A/B build - any shown actor)
        jr    acr_yes
 endif
        inc   hl                    ; OM-DEFER: only an actor near the redrawn
        ld    a,(hl)                ; columns (anchor x +- 6 covers its
        dec   hl                    ; picture, x-4 .. x+4) needs the mask now
        add   a,6
        ld    d,a                   ; D = x + 6
        ld    a,(om_px)
        cp    d
        jr    z,acr_lo
        jr    nc,acr_nx             ; the range starts right of it
acr_lo: ld    a,d
        sub   12                    ; x - 6 (from 0)
        jr    nc,acr_l2
        xor   a
acr_l2: ld    e,a
        ld    a,(om_px+1)           ; the range's end (exclusive)
        cp    e
        jr    z,acr_nx
        jr    nc,acr_yes            ; ends right of x - 6: overlap
acr_nx:
        ld    de,8
        add   hl,de
        djnz  acr_any
        jr    ac_room_same          ; none near: the mask waits
acr_yes:
        xor   a
        ld    (om_stale),a
        call  om_clear
        call  sg_build              ; OM-SIG: no plane record's drawn bit
        jr    z,ac_room_same        ; changed - the same mask, no rebuild
        call  om_build
        call  os_build              ; DEPTH-OBJMASK H3: the same mask as the
        ld    de,(om_sum)           ; last copy - no recopy, no re-render
        or    a
        sbc   hl,de
        jr    z,ac_room_same
        add   hl,de
        ld    (om_sum),hl
        call  ac_getmask
        ld    hl,AC_LAST
        ld    b,12*AL_SZ
ac_inv2:
        ld    (hl),0
        inc   hl
        djnz  ac_inv2
 endif
ac_room_same:
        ld    a,(VARS+24)           ; LIGHTS-REDRAW (2026-11-27): VAR_CURRENT_
        ld    hl,ac_lights          ; LIGHTS (var 12) changed - ScummVM's
        cp    (hl)                  ; o2_lights sets _fullRedraw: every actor
        jr    z,acl_lit             ; is drawn again with the new pens (the
        ld    (hl),a                ; wake-up: Zak stayed grey, the dark
        ld    hl,AC_LAST            ; room's pens, after the lights came on)
        ld    b,12*AL_SZ
acl_inv:
        ld    (hl),0
        inc   hl
        djnz  acl_inv
acl_lit:
        ld    a,(AC_SNAP+1)         ; CAM_X * 8: the window's first art pixel
        ld    l,a
        ld    h,0
        add   hl,hl
        add   hl,hl
        add   hl,hl
        ld    (AC_CAM8),hl

; --- the drawable actors
        ld    hl,AC_LIST
        ld    c,0
        ld    b,1
acl_lp:
        ld    a,b
        call  ac_rec                ; IY = the actor's snapshot
        ld    a,(iy+3)              ; visible
        or    a
        jr    z,acl_no
        ld    a,(iy+6)              ; costume
        or    a
        jr    z,acl_no
        ld    a,(AC_SNAP)
        cp    (iy+0)                ; in the current room
        jr    nz,acl_no
        ld    (hl),b
        inc   hl
        inc   c
        jr    acl_next
acl_no:
        ld    a,b                   ; not drawn: forget its sprites
        call  ac_last
        ld    (ix+AL_VALID),0
acl_next:
        inc   b
        ld    a,b
        cp    13
        jr    nz,acl_lp
        ld    a,c
        ld    (AC_N),a

; --- by y, descending (bubble sort, <= 12 entries)
acs_pass:
        ld    a,(AC_N)
        cp    2
        jr    c,acs_done
        dec   a
        ld    b,a
        ld    hl,AC_LIST
        ld    e,0
acs_lp:
        ld    a,(hl)
        call  ac_rec
        ld    d,(iy+2)              ; y of this one
        inc   hl
        ld    a,(hl)
        call  ac_rec
        ld    a,(iy+2)              ; y of the next
        dec   hl
        cp    d
        jr    z,acs_ok
        jr    c,acs_ok
        ld    a,(hl)                ; the next is further front: swap
        inc   hl
        ld    c,(hl)
        ld    (hl),a
        dec   hl
        ld    (hl),c
        ld    e,1
acs_ok:
        inc   hl
        djnz  acs_lp
        ld    a,e
        or    a
        jr    nz,acs_pass
acs_done:

; --- each actor: the slot, the tiles, the registers
        ; PERF-CHRES (2026-12-06): with at most 3 actors each takes a fixed
        ; 5-channel slot (aco_h caps a picture at 5 tiles: 15 always fit), so
        ; the actors behind no longer shift with a front actor's tile count
        ; (Zak's 4 / 5-tile walk frames re-decoded actor 11 every step)
        ld    a,(AC_N)
        cp    4
        sbc   a,a                   ; 0xFF: 3 or fewer
        ld    (ac_fix),a
        ld    a,1
        ld    (AC_CH),a
        ; BOSS-HEAD-FLICKER (2026-11-26): the register image keeps the last
        ; pass's values while the actors are drawn (TURN-JITTER writes it out
        ; after each actor's new tiles - cleared here, the actors not yet
        ; drawn went off for a frame: the boss's head blinked whenever Zak's
        ; picture changed); the channels no actor took are cleared at the end
        ld    hl,AC_LIST
        ld    a,(AC_N)
        or    a
        jr    z,acr_tail
        ld    b,a
ac_each:
        push  bc
        push  hl
        ld    a,(hl)
        ld    (AC_ACT),a
        call  ac_one
        pop   hl
        pop   bc
        inc   hl
        djnz  ac_each
acr_tail:                           ; channels AC_CH .. 15 off, then out
        ld    a,(AC_CH)
        dec   a
        ld    l,a
        add   a,a
        add   a,a
        add   a,l                   ; 5 * (AC_CH - 1)
        ld    e,a
        ld    a,75
        sub   e
        jp    z,ac_regs_out
        jp    c,ac_regs_out
        ld    b,a
        ld    d,0
        ld    hl,AC_REGS
        add   hl,de
acr_clr:
        ld    (hl),0
        inc   hl
        djnz  acr_clr
        jp    ac_regs_out

; One actor (AC_ACT).
ac_one:
        ld    a,(AC_ACT)
        call  ac_rec                ; IY = snapshot
        call  ac_last               ; IX = its last-drawn record
        ; the walk phase: steps every second pass while moving
        ld    a,(AC_ACT)
        ld    hl,AC_PH-1
        add   a,l
        ld    l,a
        jr    nc,aco_ph
        inc   h
aco_ph:
        ld    a,(iy+4)              ; moving
        or    a
        jr    nz,aco_mv
        ld    (hl),a
        jr    aco_st
aco_mv:
        inc   (hl)
aco_st:
        ld    a,(hl)
        rrca                        ; (phase counter >> 1) & 3 -> bits 3-4
        and   3
        add   a,a
        add   a,a
        add   a,a
        ld    c,a
        ld    a,(iy+4)
        or    a
        jr    z,aco_nw
        set   2,c                   ; walking
aco_nw:
        ld    a,(iy+5)              ; facing code 0-3
        and   3
        or    c
        ld    c,a
        ld    a,(AC_ACT)            ; the first call in this room: bit 7
        ld    hl,AC_FIRSTA-1
        add   a,l
        ld    l,a
        jr    nc,aco_f
        inc   h
aco_f:
        ld    a,(hl)
        ld    (hl),0
        or    a
        jr    z,aco_nf
        set   7,c
aco_nf:
        ld    a,c
        ld    (AC_STATE),a
        ld    a,(iy+6)
        ld    (AC_COST),a
        ld    b,a
        ld    a,(AC_ACT)
        push  ix
        push  iy
        call  SLOT_CHANGED          ; A = actor, B = costume, C = state
        pop   iy
        pop   ix
        cp    0xFF
        jr    nz,aco_vis
        ld    (ix+AL_VALID),0       ; the slot draws nothing for it
        ret
aco_vis:
        ld    e,a                   ; E = 1: a new picture
        ; anything else that forces a rebuild?
        ld    a,(ix+AL_VALID)
        or    a
        jp    z,aco_build           ; (jp: TILE-MOVE's aco_chg sits between)
        ld    a,e
        or    a
        jp    nz,aco_build
        ld    a,(AC_CH)
        cp    (ix+AL_CH)
        jr    nz,aco_chg
aco_pos:
        ld    a,(iy+1)
        cp    (ix+AL_X)
        jr    nz,aco_moved
        call  ac_ey                 ; ELEVATION: y - elevation
        cp    (ix+AL_Y)
        jr    nz,aco_moved
        ld    a,(AC_SNAP+1)
        cp    (ix+AL_CAM)
        jp    z,aco_regs            ; nothing changed: the registers only
aco_moved:
        ; DREAM-JITTER (2026-11-28): the slot's draw keeps ACT_HDR / ACT_PIC
        ; when the actor and picture match the last it composed (cssl_lact)
        ; - but this core uses ACT_HDR as scratch for each actor's cached
        ; geometry, so after another actor's turn the header held THAT
        ; actor's anchors: a picture redrawn unchanged (the dream's disguise,
        ; its limb holding one picture two passes) jumped to the other's
        ; anchor every other pass.  Every scratch write now voids the cache.
        ; ACT-PACE: a position-independent picture that stays wholly inside
        ; the band and the window only moves - no rebuild.  PERF-CLIP: a
        ; clipped one (AL_PI 0) may only need more columns hidden (ac_reclip,
        ; the slot blob's tail) - the geometry first, for both
        xor   a                     ; DREAM-JITTER: ACT_HDR becomes scratch
        ld    (cssl_lact),a         ; (this actor's own cached header)
        ld    a,(ix+AL_AX)
        ld    (ACT_HDR+2),a
        ld    a,(ix+AL_AY)
        ld    (ACT_HDR+3),a
        ld    a,(ix+AL_W)
        ld    (ACT_HDR),a
        ld    a,(ix+AL_H)
        ld    (ACT_HDR+1),a
        call  ac_geom
        ld    a,(ix+AL_PI)
        or    a
        jp    z,ac_reclip
        call  ac_inside             ; A = 1: wholly inside
        or    a
        jr    z,aco_build
        ld    a,(iy+7)              ; a depth mask: only clear characters
        or    a                     ; under it keep it position-independent
        jr    z,aco_mvok
        call  ac_rectclear
        or    a
        jr    z,aco_build
aco_mvok:
        ld    a,(iy+1)
        ld    (ix+AL_X),a
        call  ac_ey
        ld    (ix+AL_Y),a
        ld    a,(AC_SNAP+1)
        ld    (ix+AL_CAM),a
        jp    aco_regs

; TILE-MOVE (2026-12-06): only the first channel changed (the actors in front
; took more or fewer tiles) - the picture is the one in its old channels.
; Lower: its tiles are moved channel to channel, ascending (the destination
; below the source never overwrites a tile not yet moved), no re-decode;
; higher: the actors drawn before it this pass have written over its old
; channels - rebuilt.  A = AC_CH, carry from cp (ix+AL_CH).
aco_chg:
        jr    nc,aco_build
        add   a,ASIC_SPRRAM>>8
        ld    d,a
        ld    a,(ix+AL_CH)
        add   a,ASIC_SPRRAM>>8
        ld    h,a
        xor   a
        ld    e,a
        ld    l,a
        ld    b,(ix+AL_NT)
acc_t:
        push  bc
        call  b2_spr_copy           ; HL -> DE, both 256 on
        pop   bc
        djnz  acc_t
        ld    a,(AC_CH)
        ld    (ix+AL_CH),a
        ld    a,1                   ; TURN-JITTER: the registers out at once
        ld    (aco_up),a
        jp    aco_pos               ; then the move checks as before

aco_build:
        ld    a,(AC_COST)
        ld    b,a
        ld    a,(AC_STATE)
        ld    c,a
        ld    a,(AC_ACT)
        push  ix
        push  iy
        call  SLOT_DRAW             ; -> ACT_PIC, ACT_HDR
        pop   iy
        pop   ix
        ld    a,(ACT_HDR+1)         ; height -> tiles
        or    a
        jr    nz,aco_h
        ld    (ix+AL_VALID),0
        ret
aco_h:
        cp    81                    ; ACTOR-DRAW S4: 80 lines, 5 sprites
        jr    c,aco_h2
        ld    a,80
        ld    (ACT_HDR+1),a
aco_h2:
        add   a,15
        rrca
        rrca
        rrca
        rrca
        and   0x0F
        ld    (AC_NT),a
        ld    b,a
        ld    a,(AC_CH)             ; enough channels left?
        add   a,b
        cp    17
        jr    c,aco_fit
        ld    (ix+AL_VALID),0       ; no: not drawn (docs: <= 15 tiles)
        ret
aco_fit:
        ld    a,(ACT_HDR)           ; width, clamped to 16 (0 = nothing)
        or    a
        jr    nz,aco_w0
        ld    (ix+AL_VALID),a
        ret
aco_w0:
        cp    17
        jr    c,aco_w
        ld    a,16
        ld    (ACT_HDR),a
aco_w:
        ld    a,1
        ld    (ix+AL_VALID),a
        ld    a,(iy+1)
        ld    (ix+AL_X),a
        call  ac_ey
        ld    (ix+AL_Y),a
        ld    a,(AC_SNAP+1)
        ld    (ix+AL_CAM),a
        ld    a,(AC_CH)
        ld    (ix+AL_CH),a
        ld    a,(AC_NT)
        ld    (ix+AL_NT),a
        ld    a,(ACT_HDR+2)
        ld    (ix+AL_AX),a
        ld    a,(ACT_HDR+3)
        ld    (ix+AL_AY),a
        ld    a,(ACT_HDR)
        ld    (ix+AL_W),a
        ld    a,(ACT_HDR+1)
        ld    (ix+AL_H),a
        ld    a,(iy+7)              ; the walk box's mask: masking on
        ld    (AC_MASKON),a
        call  ac_geom               ; AC_LEFT, AC_TOP (screen art x, room line)
        call  ac_inside             ; ACT-PACE: wholly inside and no mask
        ld    (AC_INS),a
        ld    (AC_PI),a             ; (or only clear mask characters under
        or    a                     ; it) = position-independent
        jr    z,aco_pi
        ld    a,(AC_MASKON)
        or    a
        jr    z,aco_pi
        call  ac_rectclear
        ld    (AC_PI),a
        or    a
        jr    z,aco_pi
        xor   a
        ld    (AC_MASKON),a
aco_pi:
        ld    a,(AC_PI)
        ld    (ix+AL_PI),a
        ; (ACT-PACE H3's ac_pictrim: the slot keeps ACT_PIC 0 outside width x
        ; height in the picture's tiles itself - ACTOR-DRAW, ACTOR-SLOT.md 6)
        xor   a
        ld    (AC_K),a
        ld    a,2                   ; TURN-JITTER: new tiles this call
        ld    (aco_up),a            ; (ACTOR-COMMIT: 2 - staged, ac_commit)
aco_tile:
        call  ac_stage              ; ACTOR-COMMIT: tile AC_K staged in ACT_PIC
        ld    a,(AC_K)
        inc   a
        ld    (AC_K),a
        ld    hl,AC_NT
        cp    (hl)
        jr    nz,aco_tile

aco_regs:                           ; the registers of its tiles (every pass)
        ld    a,(AC_ACT)
        call  ac_rec
        call  ac_last
        ld    a,(ix+AL_VALID)
        or    a
        ret   z
        xor   a                     ; DREAM-JITTER: ACT_HDR becomes scratch -
        ld    (cssl_lact),a         ; the slot's buffer is nobody's picture now
        ld    a,(ix+AL_AX)
        ld    (ACT_HDR+2),a
        ld    a,(ix+AL_AY)
        ld    (ACT_HDR+3),a
        call  ac_geom
        ld    a,(AC_CH)             ; HL = &AC_REGS[(channel - 1) * 5]
        dec   a
        ld    l,a
        add   a,a
        add   a,a
        add   a,l
        ld    l,a
        ld    h,0
        ld    de,AC_REGS
        add   hl,de
        ex    de,hl                 ; DE = the register image
        ld    hl,(AC_LEFT)          ; X = 2 * screen art x (mode-2 pixels)
        add   hl,hl
        ld    (AC_SX),hl
        ld    hl,(AC_TOP)           ; Y = 16 + room line (the band starts at
        ld    bc,16                 ; display line 16)
        add   hl,bc
        ld    b,(ix+AL_NT)
acg_t:
        ld    a,(AC_SX)
        ld    (de),a
        inc   de
        ld    a,(AC_SX+1)
        ld    (de),a
        inc   de
        ld    a,l
        ld    (de),a
        inc   de
        ld    a,h
        ld    (de),a
        inc   de
        ld    a,0x0D                ; x-mag 4, y-mag 1
        ld    (de),a
        inc   de
        push  bc
        ld    bc,16
        add   hl,bc
        pop   bc
        djnz  acg_t
        ld    a,(ac_fix)            ; PERF-CHRES: a fixed slot - its unused
        or    a                     ; channels off, AC_CH 5 on
        jr    z,acg_pack
        ld    a,5
        sub   (ix+AL_NT)
        jr    z,acg_full
        ld    c,a
        add   a,a
        add   a,a
        add   a,c                   ; 5 bytes a channel
        ld    b,a
        xor   a
acg_off:
        ld    (de),a                ; DE: past this actor's last entry
        inc   de
        djnz  acg_off
acg_full:
        ld    a,(AC_CH)
        add   a,5
        jr    acg_ch
acg_pack:
        ld    a,(AC_CH)
        add   a,(ix+AL_NT)
acg_ch:
        ld    (AC_CH),a
        ; TURN-JITTER (owner HW-42, 2026-11-26): the new tiles are in sprite
        ; RAM now - write the registers at once, so the new picture never
        ; shows at the old place (they went out only at the pass's end, ~10
        ; frames later: a turn - its anchor moves - jumped).  Every other
        ; actor's registers still match its own sprite RAM.  Not while a
        ; camera step waits (its registers go out at the bottom border).
        ; ACTOR-COMMIT (2026-12-16): a new picture (aco_up 2) - its tiles and
        ; registers in the next bottom border (ac_commit); 1 = TILE-MOVE's
        ; channel move, as before.
        ld    a,(aco_up)
        or    a
        ret   z
        ld    b,a
        xor   a
        ld    (aco_up),a
        dec   b
        jp    nz,ac_commit
        ld    a,(step_pend)
        or    a
        ret   nz
        jp    ac_regs_out
aco_up:         defb  0
ac_fix:         defb  0             ; PERF-CHRES: 0xFF = fixed 5-channel slots

; ELEVATION: A = the snapshot's y - the actor's elevation (mod 256) - what
; AL_Y remembers, so an elevation change redraws like a move.  HL kept.
ac_ey:
        push  hl
        ld    a,(AC_ACT)
        add   a,ELEV & 0xFF
        ld    l,a
        ld    h,ELEV >> 8
        ld    a,(iy+2)
        sub   (hl)
        pop   hl
        ret

; AC_LEFT = x*8 - CAM_X*8 - 2*anchor_x (the picture's left edge, screen art
; pixels); AC_TOP = y*2 - anchor_y (its top line, room lines).  IY = the
; snapshot, ACT_HDR+2/+3 = the anchors.  Signed 16-bit.
ac_geom:
        ld    l,(iy+1)
        ld    h,0
        add   hl,hl
        add   hl,hl
        add   hl,hl
        ld    de,(AC_CAM8)
        or    a
        sbc   hl,de
        ld    a,(ACT_HDR+2)
        ld    e,a
        ld    d,0
        or    a
        sbc   hl,de
        or    a
        sbc   hl,de
        ld    a,(iy+5)              ; FACE-270 (2026-11-26): ScummVM
        cp    3                     ; Actor_v2::prepareDrawActorCostume -
        jr    nz,acg_x              ; v1 draws an actor facing 270 (left)
        ld    de,16                 ; 16 art pixels further right ("to match
        add   hl,de                 ; the original"); without it a left turn
acg_x:                              ; jumped 2 cells (KITCHEN-ALIEN-JUMP,
        ld    (AC_LEFT),hl          ; TURN-JITTER)
        ld    l,(iy+2)
        ld    h,0
        ld    a,(AC_ACT)            ; ELEVATION (2026-11-27): ScummVM draws at
        add   a,ELEV & 0xFF         ; (y - elevation) * 2
        ld    e,a
        ld    d,ELEV >> 8
        ld    a,(de)
        ld    e,a
        ld    d,0
        bit   7,e
        jr    z,acg_e
        dec   d
acg_e:
        or    a
        sbc   hl,de
        add   hl,hl
        ld    a,(ACT_HDR+3)
        ld    e,a
        ld    d,0
        or    a
        sbc   hl,de
        ld    (AC_TOP),hl
        ret

; Tile AC_K of the current picture -> ACT_TILE (16 x 16 pens): rows past the
; picture's height, rows outside the room band (room lines 0-127), pixels
; outside the camera window (screen art x 0-319) and - when AC_MASKON -
; pixels the room's foreground covers come out 0 (transparent).
ac_tile:
        ld    a,(AC_PI)             ; ACT-PACE H3: a position-independent
        or    a                     ; picture: the tile is ACT_PIC's 16 rows
        jr    nz,act_copy           ; (trimmed by ac_pictrim)
        ld    a,(AC_INS)            ; ACT-PACE H4: wholly inside but masked -
        or    a                     ; a clear tile is still a copy, the
        jr    z,act_full            ; others the fast masked rows
        call  ac_tileclear
        or    a
        jp    z,act_fastmask
act_copy:
        ld    a,(AC_K)
        add   a,ACT_PIC>>8
        ld    h,a
        ld    l,0
        ld    de,ACT_TILE
        jp    sp_copy               ; PERF-TILE: the script page's copy
act_full:
        ; ACT-CLIP (2026-11-26): a picture cut by the window's edges or the
        ; band's (an actor at the edge, a scroll: room 56's 160 ms passes,
        ; 14 ms a tile in the old per-pixel rows) - the fast masked rows (or
        ; a copy), then the columns outside the window and the rows outside
        ; the band zeroed: col c shows when 0 <= AC_LEFT + 2c <= 319, tile
        ; row r when 0 <= AC_TOP + 16 AC_K + r <= 127.  The mask map is
        ; room-wide, so the fast rows' lookups outside the window stay in
        ; it (and outside the band they read harmlessly; those rows are
        ; cleared anyway).  A picture wholly beside the window: a clear
        ; tile at once.
        ld    hl,(AC_LEFT)          ; c0 = AC_LEFT < 0 ? (1 - AC_LEFT) / 2 : 0
        ld    c,0
        bit   7,h
        jr    z,acl_c0
        ex    de,hl
        ld    hl,1
        or    a
        sbc   hl,de                 ; 1 - AC_LEFT (> 0)
        srl   h
        rr    l
        ld    a,h
        or    a
        ld    c,16
        jr    nz,acl_c0
        ld    a,l
        cp    16
        jr    nc,acl_c0
        ld    c,a
acl_c0:
        ld    a,c
        ld    (acl_lo),a
        ld    hl,321                ; c1 = (321 - AC_LEFT) / 2, clamped 0..16
        ld    de,(AC_LEFT)
        or    a
        sbc   hl,de
        ld    c,0
        bit   7,h
        jr    nz,acl_c1
        srl   h
        rr    l
        ld    c,16
        ld    a,h
        or    a
        jr    nz,acl_c1
        ld    a,l
        cp    16
        jr    nc,acl_c1
        ld    c,a
acl_c1:
        ld    a,c
        ld    (acl_hi),a
        ld    hl,acl_lo
        cp    (hl)
        jr    z,acl_none
        jr    nc,acl_some
acl_none:
        ld    hl,ACT_TILE           ; nothing of it in the window
        ld    de,ACT_TILE+1
        ld    bc,255
        ld    (hl),0
        ldir
        ret
acl_some:
        ld    a,(acl_rc)            ; PERF-RECLIP: a re-clip wants the
        or    a                     ; columns only (acl_lo / acl_hi)
        ret   nz
        ld    a,(AC_MASKON)
        or    a
        jr    z,acl_copy
        call  act_fastmask
        jr    acl_clip
acl_copy:
        ld    a,(AC_K)
        add   a,ACT_PIC>>8
        ld    h,a
        ld    l,0
        ld    de,ACT_TILE
        call  sp_copy               ; PERF-TILE: the script page's copy
acl_clip:
        ld    hl,ACT_TILE
        ld    c,16
acl_row:
        push  hl
        ld    a,(acl_lo)            ; columns 0 .. c0-1
        or    a
        jr    z,acl_r1
        ld    b,a
acl_z0:
        ld    (hl),0
        inc   hl
        djnz  acl_z0
acl_r1:
        pop   hl
        push  hl
        ld    a,(acl_hi)            ; columns c1 .. 15
        ld    e,a
        sub   16
        jr    z,acl_r2
        neg
        ld    b,a
        ld    a,l
        add   a,e
        ld    l,a
acl_z1:
        ld    (hl),0
        inc   hl
        djnz  acl_z1
acl_r2:
        pop   hl
        ld    de,16
        add   hl,de
        dec   c
        jr    nz,acl_row
        ld    a,(AC_K)              ; HL = AC_TOP + 16 AC_K (the tile's row 0)
        add   a,a
        add   a,a
        add   a,a
        add   a,a
        ld    e,a
        ld    d,0
        ld    hl,(AC_TOP)
        add   hl,de
        ld    de,ACT_TILE
        ld    c,16
acl_vr:
        ld    a,h                   ; 0 <= y <= 127: kept
        or    a
        jr    nz,acl_vz
        bit   7,l
        jr    z,acl_vk
acl_vz:
        xor   a
        ld    b,16
acl_vzl:
        ld    (de),a
        inc   de
        djnz  acl_vzl
        jr    acl_vn
acl_vk:
        ld    a,e
        add   a,16
        ld    e,a
        jr    nc,acl_vn
        inc   d
acl_vn:
        inc   hl
        dec   c
        jr    nz,acl_vr
        ret
acl_lo:         defb  0
acl_hi:         defb  16
acl_rc:         defb  0             ; PERF-CLIP: 1 = re-clip, no copy
ac_bits:
        defb  0x80,0x40,0x20,0x10,0x08,0x04,0x02,0x01

; ACT-PACE H4: A = 1 when tile AC_K's slice (its 16 lines, within the
; height) covers only clear mask characters.  Clobbers BC, DE, HL.
ac_tileclear:
        ld    hl,(AC_TOP)
        push  hl
        ld    a,(ACT_HDR+1)
        push  af
        ld    a,(AC_K)
        add   a,a
        add   a,a
        add   a,a
        add   a,a
        ld    e,a
        ld    d,0
        add   hl,de
        ld    (AC_TOP),hl
        pop   af
        push  af
        sub   e                     ; the rows left from this tile on
        cp    17
        jr    c,atc_h
        ld    a,16
atc_h:
        ld    (ACT_HDR+1),a
        call  ac_rectclear
        ld    c,a
        pop   af
        ld    (ACT_HDR+1),a
        pop   hl
        ld    (AC_TOP),hl
        ld    a,c
        ret

; ACT-PACE H4: tile AC_K of a wholly-inside, masked picture -> ACT_TILE.
; Per row the 5 mask bytes under its 32 art pixels are fetched once; each
; pixel then tests one bit (a clear bit = foreground = transparent).
act_fastmask:
        push  iy
        ld    hl,(AC_LEFT)          ; the room art x of the picture's left
        ld    de,(AC_CAM8)
        add   hl,de
        ld    a,l
        and   7
        ld    (AC_SH),a
        srl   h
        rr    l
        srl   h
        rr    l
        srl   h
        rr    l
        add   hl,hl
        add   hl,hl
        add   hl,hl
        add   hl,hl
        ld    de,AC_MASKMAP
        add   hl,de
        ld    (AC_MMB),hl
        ld    a,(AC_K)
        add   a,a
        add   a,a
        add   a,a
        add   a,a
        ld    (AC_ROW),a
        ld    de,ACT_TILE
        ld    b,16
afm_row:
        push  bc
        ld    a,(AC_ROW)
        ld    hl,ACT_HDR+1
        cp    (hl)
        jp    nc,afm_blank
        ld    c,a                   ; L = top + row (0..127: inside)
        ld    b,0
        ld    hl,(AC_TOP)
        add   hl,bc
        ld    a,l
        and   7
        ld    (AC_LY),a
        ld    a,l
        rrca
        rrca
        rrca
        and   0x1F
        ld    hl,(AC_MMB)           ; &MASKMAP[cx0 * 16 + cy]
        add   a,l
        ld    l,a
        jr    nc,afm_m0
        inc   h
afm_m0:
        push  de
        ld    de,AC_MB
        ld    b,5
afm_mb:
        push  bc
        push  hl
        ld    l,(hl)                ; the character -> its row byte
        ld    h,0
        add   hl,hl
        add   hl,hl
        add   hl,hl
        ld    a,(AC_LY)
        add   a,l
        ld    l,a
        jr    nc,afm_m1
        inc   h
afm_m1:
        ld    bc,AC_MASKCHR
        add   hl,bc
        ld    a,(hl)
        ld    (de),a
        inc   de
        pop   hl
        ld    bc,16                 ; the next cell column
        add   hl,bc
        pop   bc
        djnz  afm_mb
        pop   de
        ld    a,(AC_ROW)            ; HL = ACT_PIC + row * 16
        ld    l,a
        ld    h,0
        add   hl,hl
        add   hl,hl
        add   hl,hl
        add   hl,hl
        ld    bc,ACT_PIC
        add   hl,bc
        ld    iy,AC_MB
        ld    a,(AC_SH)
        ld    bc,ac_bits
        add   a,c
        ld    c,a
        jr    nc,afm_b
        inc   b
afm_b:
        ld    a,(bc)
        ld    c,a                   ; C = the first pixel's bit
        ld    a,(ACT_HDR)
        ld    b,a                   ; B = width
afm_px:
        ld    a,(iy+0)
        and   c
        ld    a,(hl)
        jr    nz,afm_vis
        xor   a                     ; foreground: transparent
afm_vis:
        ld    (de),a
        inc   hl
        inc   de
        rrc   c
        jr    nc,afm_n1
        inc   iy
afm_n1:
        rrc   c
        jr    nc,afm_n2
        inc   iy
afm_n2:
        djnz  afm_px
        ld    a,(ACT_HDR)           ; the columns past the width
        neg
        add   a,16
        jr    z,afm_next
        ld    b,a
        xor   a
afm_pad:
        ld    (de),a
        inc   de
        djnz  afm_pad
        jr    afm_next
afm_blank:
        ld    b,16
        xor   a
afm_bl:
        ld    (de),a
        inc   de
        djnz  afm_bl
afm_next:
        ld    hl,AC_ROW
        inc   (hl)
        pop   bc
        dec   b
        jp    nz,afm_row
        pop   iy
        ret

; ACT-PACE H3: zero ACT_PIC's columns >= width (rows < height) and its rows
; height .. AC_NT*16-1, so a tile is a plain 256-byte copy.  Clobbers all.
ac_pictrim:
        ld    a,(ACT_HDR)
        cp    16
        jr    nc,apt_rows
        ld    c,a                   ; C = width
        ld    a,(ACT_HDR+1)
        ld    b,a
        ld    hl,ACT_PIC
apt_r:
        push  bc
        push  hl
        ld    a,l
        add   a,c
        ld    l,a
        ld    a,16
        sub   c
        ld    b,a
        xor   a
apt_c:
        ld    (hl),a
        inc   hl
        djnz  apt_c
        pop   hl
        ld    de,16
        add   hl,de
        pop   bc
        djnz  apt_r
apt_rows:
        ld    a,(ACT_HDR+1)         ; HL = ACT_PIC + height * 16
        ld    l,a
        ld    h,0
        add   hl,hl
        add   hl,hl
        add   hl,hl
        add   hl,hl
        ld    a,(AC_NT)             ; BC = AC_NT * 256 - height * 16
        ld    b,a
        ld    c,0
        push  hl
        ld    a,c
        sub   l
        ld    c,a
        ld    a,b
        sbc   a,h
        ld    b,a
        pop   hl
        ld    de,ACT_PIC
        add   hl,de
        ld    a,b
        or    c
        ret   z
apt_z:
        ld    (hl),0
        inc   hl
        dec   bc
        ld    a,b
        or    c
        jr    nz,apt_z
        ret

; ACT-PACE: A = 1 when the picture (AC_LEFT, AC_TOP, ACT_HDR width/height)
; lies wholly inside the window (screen art x 0..319) and the band (room
; lines 0..127), else 0.  Clobbers BC, DE, HL.
ac_inside:
        ld    hl,(AC_LEFT)
        bit   7,h
        jr    nz,ain_no             ; left < 0
        ld    a,(ACT_HDR)           ; right = left + 2 * width <= 320
        ld    e,a
        ld    d,0
        add   hl,de
        add   hl,de
        ld    de,321
        or    a
        sbc   hl,de
        jr    nc,ain_no
        ld    hl,(AC_TOP)
        bit   7,h
        jr    nz,ain_no             ; top < 0
        ld    a,(ACT_HDR+1)         ; bottom = top + height <= 128
        ld    e,a
        ld    d,0
        add   hl,de
        ld    de,129
        or    a
        sbc   hl,de
        jr    nc,ain_no
        ld    a,1
        ret
ain_no:
        xor   a
        ret

; Every actor channel off (a render's black band).
ac_hide_all:
        ld    hl,AC_REGS
        ld    b,75
ach_lp:
        ld    (hl),0
        inc   hl
        djnz  ach_lp
; The register image + the slot's pens -> SPR_IMG, published (S1
; SPRITE-BORDER): the bottom-border split writes it to the ASIC (spr_commit)
; - never mid-frame.  SPR_RDY is 0 while it is written, so the handler never
; takes half an image; a newer one replaces an uncommitted one.  A recorded
; camera step (SCROLL-SLUG H2): unflagged, step_pend = 2 - cp_commit writes
; it after its own bottom-border wait.
ac_regs_out:
        call  ac_regs_img           ; (ACTOR-COMMIT H2: the slot's tail)
        ld    hl,step_pend
        ld    a,(hl)
        or    a
        jr    nz,aro_step
        inc   a
        ld    (SPR_RDY),a
        ret
aro_step:
        ld    (hl),2
        ret

; The room's mask (RAM bank 4, MASKMAP..MASKMAP+0xAFF) -> AC_MASKMAP, in 256-
; byte chunks through ACT_TILE.
ac_getmask:
        ld    hl,MASKMAP
        ld    de,AC_MASKMAP
        ld    b,11
agm_lp:
        push  bc
        push  de
        push  hl
        call  b2_get4
        pop   hl
        pop   de
        push  hl
        ld    hl,ACT_TILE
        ld    bc,256
        ldir
        pop   hl
        inc   h
        pop   bc
        djnz  agm_lp
        ; ACT-PACE H3: AC_CLEARB bit n = mask character n has no foreground
        ; (all 8 rows 0xFF - a clear bit is foreground)
        ld    hl,AC_CLEARB
        ld    b,16
agm_cz:
        ld    (hl),0
        inc   hl
        djnz  agm_cz
        ld    hl,AC_MASKCHR
        ld    c,0                   ; C = the character
agm_ch:
        ld    b,8
        ld    a,0xFF
agm_row:
        and   (hl)
        inc   hl
        djnz  agm_row
        inc   a                     ; 0xFF -> 0: clear
        jr    nz,agm_next
        push  hl
        ld    a,c
        call  ac_clrbit             ; HL = &byte, A = the bit
        or    (hl)
        ld    (hl),a
        pop   hl
agm_next:
        inc   c
        ld    a,c
        cp    MASKCHR_MAX/8
        jr    nz,agm_ch
        ret
; A = a mask character -> HL = &AC_CLEARB[A >> 3], A = its bit.  Clobbers DE.
ac_clrbit:
        ld    e,a
        rrca
        rrca
        rrca
        and   0x0F
        ld    hl,AC_CLEARB
        add   a,l
        ld    l,a
        jr    nc,acb_h
        inc   h
acb_h:
        ld    a,e
        and   7
        ld    de,ac_bits
        add   a,e
        ld    e,a
        jr    nc,acb_d
        inc   d
acb_d:
        ld    a,(de)
        ret
; ACT-PACE H3: A = 1 when every mask character under the picture (AC_LEFT,
; AC_TOP, ACT_HDR width/height - wholly inside, ac_inside) is clear.
; Clobbers BC, DE, HL.
ac_rectclear:
        ld    hl,(AC_LEFT)          ; first cell column = (left + cam8) >> 3
        ld    de,(AC_CAM8)
        add   hl,de
        push  hl
        srl   h
        rr    l
        srl   h
        rr    l
        srl   h
        rr    l
        ld    a,l
        ld    (AC_CX0),a
        pop   hl                    ; last = (left + cam8 + 2w - 1) >> 3
        ld    a,(ACT_HDR)
        ld    e,a
        ld    d,0
        add   hl,de
        add   hl,de
        dec   hl
        srl   h
        rr    l
        srl   h
        rr    l
        srl   h
        rr    l
        ld    a,l
        ld    (AC_CX1),a
        ld    a,(AC_TOP)            ; rows top >> 3 .. (top + h - 1) >> 3
        rrca
        rrca
        rrca
        and   0x1F
        ld    (AC_CY0),a
        ld    a,(ACT_HDR+1)
        ld    hl,AC_TOP
        add   a,(hl)
        dec   a
        rrca
        rrca
        rrca
        and   0x1F
        ld    (AC_CY1),a
arc_col:
        ld    a,(AC_CX0)            ; HL = AC_MASKMAP + cx*16 + cy0
        ld    l,a
        ld    h,0
        add   hl,hl
        add   hl,hl
        add   hl,hl
        add   hl,hl
        ld    a,(AC_CY0)
        ld    c,a
        add   a,l
        ld    l,a
        ld    de,AC_MASKMAP
        add   hl,de
arc_row:
        ld    a,(hl)
        push  hl
        call  ac_clrbit
        and   (hl)
        pop   hl
        jr    z,arc_no              ; a character with foreground
        ld    a,(AC_CY1)            ; (ACT-PACE H4: the compare decides -
        cp    c                     ; an `inc` after `cp` overwrote Z and
        jr    z,arc_coldone         ; both loops ran to a 256 wrap)
        inc   c
        inc   hl
        jr    arc_row
arc_coldone:
        ld    hl,AC_CX0
        ld    a,(AC_CX1)
        cp    (hl)
        jr    z,arc_yes
        inc   (hl)
        jr    arc_col
arc_yes:
        ld    a,1
        ret
arc_no:
        xor   a
        ret

; A = actor (1-12) -> IY = its snapshot record.  Preserves A, BC, DE, HL
; (ACT-SLOW, 2026-11-22: it clobbered A, and ac_one / aco_regs pass A on to
; ac_last - actor 1 became 0 and the records landed on the main block).
ac_rec:
        push  af
        push  hl
        push  de
        dec   a
        ld    l,a
        ld    h,0
        add   hl,hl
        add   hl,hl
        add   hl,hl
        ld    de,AC_SNAP+4
        add   hl,de
        push  hl
        pop   iy
        pop   de
        pop   hl
        pop   af
        ret
; A = actor (1-12) -> IX = its last-drawn record (AL_SZ bytes).  Preserves
; A, BC, DE, HL.
ac_last:
        push  af
        push  hl
        push  de
        dec   a
        ld    l,a
        ld    h,0
        add   hl,hl
        add   hl,hl                 ; * 4
        ld    d,h
        ld    e,l
        add   hl,hl                 ; * 8
        add   hl,de                 ; * 12 (AL_SZ)
        ld    de,AC_LAST
        add   hl,de
        push  hl
        pop   ix
        pop   de
        pop   hl
        pop   af
        ret
; ==================== MUSIC-TRIGGERS (2026-11-22): the v2 sound player
; model's logic (PLAYABLE), here for the space; its state is in the block-2
; sound blob (SND_*), reached through snd_b1.
 ifdef  PLAYABLE
; A = a sound -> SND_E = its table entry (zeros past 119).  Window read of
; cart page 31 (UROM_LIVE first, put back after).  Preserves BC, DE, HL.
snd_info:
        push  bc
        push  de
        push  hl
        ld    hl,SND_E
        ld    b,7
sni_z:
        ld    (hl),0
        inc   hl
        djnz  sni_z
        cp    120
        jr    nc,sni_out
        ld    l,a
        ld    h,0
        ld    e,l
        ld    d,h
        add   hl,hl
        add   hl,hl
        add   hl,hl                 ; * 8
        or    a
        sbc   hl,de                 ; * 7 (the entry size)
        ld    de,0xF000
        add   hl,de
        ld    a,(UROM_LIVE)
        push  af
        ld    a,0x80 + ACT_PAGE
        ld    (UROM_LIVE),a
        ld    b,0xDF
        out   (c),a
        ld    de,SND_E
        ld    bc,7
        ldir
        pop   af
        ld    (UROM_LIVE),a
        ld    b,0xDF
        out   (c),a
sni_out:
        pop   hl
        pop   de
        pop   bc
        ret
; A = nr: Player_V2::startSound.
snd_start:
        ld    (SND_NR),a
        call  snd_info
        ld    a,(SND_E+2)
        ld    (SND_PRIO),a
        ld    a,(SND_E+3)
        ld    (SND_RST),a
        ld    a,(SND_CUR)
        call  snd_prio
        ld    (SND_CPRIO),a
        ld    a,(SND_NEXT)
        call  snd_prio
        ld    (SND_NPRIO),a
        ld    a,(SND_CUR)           ; !cur || cprio <= prio: chain nr
        or    a
        jr    z,ss_chain
        ld    a,(SND_PRIO)
        ld    hl,SND_CPRIO
        cp    (hl)
        jr    c,ss_q
ss_chain:
        ld    a,(SND_CUR)           ; the displaced sound becomes nr
        ld    (SND_T),a
        ld    a,(SND_CPRIO)
        ld    (SND_TP),a
        ld    a,(SND_NR)
        call  snd_chain
        ld    a,(SND_T)
        ld    (SND_NR),a
        ld    a,(SND_TP)
        ld    (SND_PRIO),a
        xor   a
        ld    (SND_RST),a
        ld    a,(SND_T)
        or    a
        jr    z,ss_q
        call  snd_info
        ld    a,(SND_E+3)
        ld    (SND_RST),a
ss_q:
        ld    a,(SND_CUR)           ; !cur: nothing queues
        or    a
        jr    nz,ss_q2
        ld    (SND_NR),a
        ld    (SND_NEXT),a
ss_q2:
        ld    a,(SND_NR)            ; nr != cur && restartable &&
        ld    hl,SND_CUR            ; (!next || nprio <= prio): next = nr
        cp    (hl)
        ret   z
        ld    a,(SND_RST)
        or    a
        ret   z
        ld    a,(SND_NEXT)
        or    a
        jr    z,ss_set
        ld    a,(SND_PRIO)
        ld    hl,SND_NPRIO
        cp    (hl)
        ret   c
ss_set:
        ld    a,(SND_NR)
        ld    (SND_NEXT),a
        ret
; A = a sound -> A = its priority (0 for none).
snd_prio:
        or    a
        ret   z
        call  snd_info
        ld    a,(SND_E+2)
        ret
; A = nr -> it becomes the current sound, its length starts.
snd_chain:
        ld    (SND_CUR),a
        ld    hl,SND_RS             ; SFX-DOS: a (re)start - the same effect
        ld    (hl),1                ; again restarts its program
        ld    hl,SND_LCNT           ; KAZOO-START: a new sound ends the
        ld    l,(hl)                ; linger (B at the next pass: a restart
        ld    h,a                   ; if it wants the lingering track)
        ld    a,l
        ld    (SND_LWAS),a
        xor   a
        ld    (SND_LCNT),a
        ld    a,h
        ld    hl,0                  ; DREAM-WAIT: a new sound - the channels
        ld    (SND_EL),hl           ; clear, VAR_MUSIC_TIMER = 0
        ld    (VARS+34),hl
        ld    (SND_CUES),a          ; (A = 0 here only when there is none)
        or    a
        ret   z
        xor   a
        ld    (SND_CUES),a          ; no cues unless the table lists some
        ld    a,(SND_CUR)           ; (the sound - snd_info takes it in A)
        call  snd_info
        ld    hl,(SND_E)
        ld    a,h
        or    l
        jr    nz,sch_ok
        inc   hl                    ; no data: one frame
sch_ok:
        ld    (SND_LEFT),hl
        ld    hl,(SND_E+5)          ; its cue list -> SND_CUES (block 1)
        ld    a,h
        or    l
        ret   z
        ld    a,(UROM_LIVE)
        push  af
        ld    a,0x80 + ACT_PAGE
        ld    (UROM_LIVE),a
        ld    b,0xDF
        out   (c),a
        ld    a,(hl)                ; count (<= 80)
        ld    c,a
        add   a,a
        add   a,c                   ; 3 x count
        ld    c,a
        ld    b,0
        inc   bc                    ; + the count byte
        ld    de,SND_CUES
        ldir
        pop   af
        ld    (UROM_LIVE),a
        ld    b,0xDF
        out   (c),a
        ret
; A = nr: Player_V2::stopSound.
snd_stop:
        or    a
        ret   z
        ld    hl,SND_NEXT
        cp    (hl)
        jr    nz,sst_c
        ld    (hl),0
sst_c:
        ld    hl,SND_CUR
        cp    (hl)
        ret   nz
        ld    (hl),0
snd_chainnext:
        ld    a,(SND_NEXT)
        or    a
        ret   z
        ld    c,a
        xor   a
        ld    (SND_NEXT),a
        ld    a,c
        jr    snd_chain
; A = nr -> A = 1 while it is the current or the queued sound.
snd_running:
        or    a
        ret   z
        ld    hl,SND_CUR
        cp    (hl)
        jr    z,srn_y
        ld    hl,SND_NEXT
        cp    (hl)
        jr    z,srn_y
        xor   a
        ret
srn_y:
        ld    a,1
        ret
; Once a pass (from snd_tick, block 1 in): the current sound ages by the
; frames since the last tick; at its end the queued one chains.  Out: C =
; the track wanted - the current sound's, else the queued one's, else 0xFF.
snd_age:
 ifdef  SND_PASSCLOCK
        ; DTAB (2026-11-26), a TEST build only: the sounds age 4 frames a
        ; pass - the game logic no longer depends on the engine's speed, so
        ; a speed change can be checked pass for pass (sound timing is real
        ; time otherwise, as in the original)
        ; E2E-PCR (2026-12-01): at ScummVM fast mode's rate - a pass is var
        ; 25 jiffies, var 25 x 5 / 6 frames at 50 Hz (5 at var 25 = 6;
        ; tools/scummvm_local.patch pulls delta / 60 s of audio a pass), the
        ; remainder carried in SND_PCR.  It was 4: the music-cued intro ran
        ; ~20% long in passes (HYPOTHESES E2E-PASSCLOCK2).
        ld    a,(VARS+51)           ; var 25 high
        or    a
        ld    a,48
        jr    nz,spc_ok
        ld    a,(VARS+50)           ; var 25 low
        cp    49
        jr    c,spc_ok
        ld    a,48                  ; x5 + 5 stays in a byte
spc_ok: ld    c,a
        add   a,a
        add   a,a
        add   a,c                   ; var 25 x 5
        ld    hl,SND_PCR
        add   a,(hl)
        ld    c,0
spc_div:
        cp    6
        jr    c,spc_end
        sub   6
        inc   c
        jr    spc_div
spc_end:
        ld    (hl),a                ; the remainder
        ld    b,0                   ; BC = the frames this pass
 else
        ld    a,(SPR_FRM)
        ld    hl,SND_FRM
        ld    c,(hl)
        ld    (hl),a
        sub   c
        ld    c,a
        ld    b,0                   ; BC = the frames elapsed
 endif
        ld    a,(SND_LCNT)          ; KAZOO-START: the linger ages too
        or    a
        jr    z,sl_0
        sub   c
        jr    nc,sl_1
        xor   a
sl_1:
        ld    (SND_LCNT),a
sl_0:
        ld    a,(SND_CUR)
        or    a
        jr    z,stk_mus
        ld    hl,(SND_EL)           ; DREAM-WAIT: the current sound's frames
        add   hl,bc
        ld    (SND_EL),hl
        push  bc
        call  snd_cue               ; VAR_MUSIC_TIMER from its cues
        pop   bc
        ld    hl,(SND_LEFT)
        ld    a,h
        and   l
        inc   a
        jr    z,stk_mus             ; 0xFFFF: it loops
        or    a
        sbc   hl,bc
        jr    z,stk_end
        jr    c,stk_end
        ld    (SND_LEFT),hl
        jr    stk_mus
stk_end:
        push  bc                    ; KAZOO-START: a sound that ends on its
        ld    c,0xFF                ; own keeps its track wanted SND_LINGER
        ld    a,(SND_CUR)           ; frames more - the audio starts ~6
        call  snd_track             ; frames after the model's clock (the
        ld    a,c                   ; start, the arm, the DMA lead-in) and
        ld    (SND_LTRK),a          ; its tail was cut
        ld    a,SND_LINGER
        ld    (SND_LCNT),a
        pop   bc
        ld    a,(SND_RS)            ; SFX-DOS: started since the last pass
        or    a                     ; and already over (shorter than a
        jr    z,ste_n               ; pass: sound 2 is 2 frames) - it still
        ld    a,(SND_CUR)           ; gets its start; its program then ends
        ld    (SND_JUST),a          ; on its own
ste_n:
        xor   a
        ld    (SND_CUR),a
        call  snd_chainnext
stk_mus:
        ld    c,0xFF
        ld    a,(SND_CUR)
        call  snd_track
        jr    nz,stm_go
        ld    a,(SND_NEXT)
        call  snd_track
        jr    nz,stm_go
        ld    a,(SND_JUST)
        call  snd_track
        jr    nz,stm_go
        ld    a,(SND_LCNT)          ; KAZOO-START: nothing wanted - the
        or    a                     ; lingering track plays out
        jr    z,stm_go
        ld    a,(SND_LTRK)
        ld    c,a
stm_go:
        xor   a
        ld    (SND_JUST),a
        ld    hl,SND_LWAS           ; B = a chain cut a linger short
        ld    b,(hl)
        ld    (hl),a
        ld    hl,SND_RS             ; SFX-DOS: an effect chained again while
        ld    a,(hl)                ; it plays: a different "track" for one
        ld    (hl),0                ; pass, so snd_tick restarts it - and
        or    a                     ; (KAZOO-START) any track chained again
        ret   z                     ; while it lingered
        bit   7,c
        jr    nz,stg_r
        ld    a,b
        or    a
        ret   z
stg_r:
        ld    a,(GM_TRACK)
        cp    c
        ret   nz
        ld    a,0xFE
        ld    (GM_TRACK),a
        ret
SND_RS:         defb  0
SND_JUST:       defb  0             ; a sound over within its first pass
SND_LINGER      equ   10            ; KAZOO-START: frames a finished track stays
SND_LCNT:       defb  0             ; its frames left
SND_LTRK:       defb  0             ; the lingering track
SND_LWAS:       defb  0             ; a chain ended a linger (restart check)
 ifdef  SND_PASSCLOCK
SND_PCR:        defb  0             ; E2E-PCR: sixths of a frame carried
 endif
; DREAM-WAIT: var 17 = the value of the last cue at or before SND_EL (the
; reference: VAR_MUSIC_TIMER from channel 0's music_timer each frame).
snd_cue:
        ld    a,(SND_CUES)
        or    a
        ret   z
        ld    b,a
        ld    hl,SND_CUES+1
        ld    de,(SND_EL)
        ld    c,0xFF                ; none reached yet
scu_lp:
        push  hl
        ld    a,(hl)
        inc   hl
        ld    h,(hl)
        ld    l,a                   ; the cue's frame
        ex    de,hl
        or    a
        sbc   hl,de                 ; SND_EL - frame
        add   hl,de
        ex    de,hl
        pop   hl
        jr    c,scu_done            ; not reached
        inc   hl
        inc   hl
        ld    c,(hl)                ; its value
        inc   hl
        djnz  scu_lp
scu_done:
        ld    a,c
        cp    0xFF
        ret   z
        ld    (VARS+34),a
        xor   a
        ld    (VARS+35),a
        ret
SND_CUES:       ds    1 + 3*80      ; the current sound's cue list
; A = a sound -> NZ and C = its track when it has one (C kept otherwise).
; SFX-DOS (2026-11-24): an effect (table byte 0x80) is "track" 0x80 + the
; sound - src/fxplay.asm plays its DOS program through the music's ring.
snd_track:
        or    a
        ret   z
        ld    e,a
        call  snd_info
        ld    a,(SND_E+4)
        or    a
        ret   z
        jp    p,str_mus
        ld    a,e                   ; an effect
        or    0x80
        ld    c,a
        ret                         ; (NZ)
str_mus:
        dec   a
        ld    c,a
        or    0xFF                  ; NZ
        ret
 endif
; ZOOM-SWAP (2026-11-22): an object redraw over a large window (the dream's
; Mars-face zoom: whole-band pictures) froze the view first - the ring's
; visible window copied into the 0xC000 block's rows 2-17 (hidden under the
; room split) and split_room patched to show them; bb_thaw restores
; split_room once the ring holds the new picture.  Config 0, the ASIC
; hidden (snd_b1).  The copy reads base block 0 (the ring, under the cart
; ROM): runs of <= 8 bytes (LDIR), each under DI with the lower ROM off (<1 line -
; the splits' resyncs allow 4).
BB_ON:          defb  0             ; 1 = the view is frozen
BB_S:           defw  0             ; the ring row's offset (0 .. 0x7FF)
BB_D:           defw  0             ; the hidden copy's row address
BB_LEFT:        defb  0             ; the line's bytes still to copy
bb_freeze:
        ld    hl,DIRTY_X0           ; OM-DEFER: the redrawn columns pend for
        call  om_pend               ; the depth mask
        ld    hl,DIRTY2_X0
        call  om_pend
        xor   a
        ld    (BB_ON),a
        ; INTRO-SYNC H3: overlapping rectangles merge (the dream's zoom: the
        ; old picture off + the new one on = the whole band, drawn twice)
        ld    a,(DIRTY2_X0)
        ld    hl,DIRTY_X1
        cp    (hl)
        jr    nc,bm_no              ; (an empty DIRTY2: X0 = 0xFF)
        ld    a,(DIRTY_X0)
        ld    hl,DIRTY2_X0+1
        cp    (hl)
        jr    nc,bm_no
        ld    a,(DIRTY2_X0+2)
        ld    hl,DIRTY_Y1
        cp    (hl)
        jr    nc,bm_no
        ld    a,(DIRTY_Y0)
        ld    hl,DIRTY2_X0+3
        cp    (hl)
        jr    nc,bm_no
        ld    hl,DIRTY_X0           ; DIRTY = DIRTY u DIRTY2
        ld    de,DIRTY2_X0
        ld    b,2
bm_lp:
        ld    a,(de)                ; X0 / Y0: the minimum
        cp    (hl)
        jr    nc,bm_1
        ld    (hl),a
bm_1:
        inc   hl
        inc   de
        ld    a,(de)                ; X1 / Y1: the maximum
        cp    (hl)
        jr    c,bm_2
        ld    (hl),a
bm_2:
        inc   hl
        inc   de
        djnz  bm_lp
        ld    hl,DIRTY2_X0          ; DIRTY2 empty
        ld    (hl),0xFF
        inc   hl
        ld    (hl),0
        inc   hl
        ld    (hl),0xFF
        inc   hl
        ld    (hl),0
bm_no:
        ld    a,(DIRTY_X1)          ; only a large window (>= 16 x 8 cells)
        ld    hl,DIRTY_X0
        sub   (hl)
        cp    16
        ret   c
        ld    a,(DIRTY_Y1)
        ld    hl,DIRTY_Y0
        sub   (hl)
        cp    8
        ret   c
 ifndef NO_COVER                    ; (test hook: the A/B timing build)
        ld    a,(DIRTY2_X0)         ; INTRO-SYNC H4: one rectangle - does a
        inc   a                     ; drawn object cover it?  (BB_COVER)
        jr    nz,bbf_nocov          ; (DIRTY2 not empty: X0 != 0xFF)
        call  cv_build
bbf_nocov:
 endif
        ld    a,(CAM_X)
        ld    l,a
        ld    h,0
        add   hl,hl
        ld    (BB_S),hl             ; row 0: CAM_X * 2
        ld    hl,SCREEN + 160
        ld    (BB_D),hl             ; the 0xC000 block's row 2
        ld    c,16                  ; the band's rows
bbf_row:
        ld    b,0                   ; the line (high-byte step 8 = 0x800)
bbf_line:
        push  bc
        ld    hl,(BB_D)
        ld    a,h
        add   a,b
        ld    d,a
        ld    e,l                   ; DE = the copy's line
        ld    hl,(BB_S)
        ld    a,h
        add   a,b
        ld    h,a                   ; HL = the ring's line (block 0)
        ld    a,80                  ; the line's bytes left
        ld    (BB_LEFT),a
bbf_chunk:
        ld    a,(BB_LEFT)           ; a run: <= 8 bytes, not past the ring's
        cp    8                     ; 2 KB wrap
        jr    c,bbf_n
        ld    a,8
bbf_n:
        ld    c,a
        ld    a,h
        and   7
        cp    7
        jr    nz,bbf_go             ; the wrap is >= 256 bytes away
        xor   a
        sub   l                     ; 256 - L bytes to the wrap
        jr    z,bbf_go              ; (L = 0: 256 away)
        cp    c
        jr    nc,bbf_go
        ld    c,a
bbf_go:
        ld    a,(BB_LEFT)
        sub   c
        ld    (BB_LEFT),a
        ld    a,(MRER_LIVE)
        or    0x04                  ; the lower ROM off: block 0 readable
        ld    b,GA_PORT >> 8
        di
        out   (c),a
        ld    b,0                   ; BC = the run
        ldir
        ld    a,(MRER_LIVE)
        ld    b,GA_PORT >> 8
        out   (c),a
        ei
        ld    a,l                   ; at the 2 KB edge: the ring wraps
        or    a
        jr    nz,bbf_nw
        ld    a,h
        and   7
        jr    nz,bbf_nw
        ld    a,h
        sub   8
        ld    h,a
bbf_nw:
        ld    a,(BB_LEFT)
        or    a
        jr    nz,bbf_chunk
        pop   bc
        ld    a,b
        add   a,8
        ld    b,a
        cp    64
        jr    c,bbf_line
        ld    hl,(BB_S)             ; the next row: +80 bytes, in 2 KB
        ld    de,80
        add   hl,de
        ld    a,h
        and   7
        ld    h,a
        ld    (BB_S),hl
        ld    hl,(BB_D)
        add   hl,de
        ld    (BB_D),hl
        dec   c
        jr    nz,bbf_row
        di                          ; split_room: the 0xC000 block, row 2
        ld    a,SCREEN >> 10 & 0x30
        ld    (spr_hi+1),a
        ld    hl,0x503E             ; ld a,80
        ld    (spr_lo),hl
        xor   a
        ld    (spr_lo+2),a          ; nop
        ei
        ld    a,1
        ld    (BB_ON),a
        ld    a,(SPR_FRM)           ; a frame, so the frozen view is shown
bbf_w:                              ; before the ring is drawn over
        ld    hl,SPR_FRM
        cp    (hl)
        jr    z,bbf_w
        ret
bb_thaw:
        ld    a,1
        ld    (om_stale),a          ; DEPTH-OBJMASK: an object was redrawn
        xor   a
        ld    (BB_COVER),a          ; INTRO-SYNC H4: only for the frozen redraw
        ld    a,(BB_ON)
        or    a
        ret   z
        xor   a
        ld    (BB_ON),a
        di
        ld    a,ROOM_SCR >> 10 & 0x30
        ld    (spr_hi+1),a
        ld    a,0x3A                ; ld a,(CAM_X)
        ld    (spr_lo),a
        ld    hl,CAM_X
        ld    (spr_lo+1),hl
        ei
        ret
; DREAM-POS (2026-11-22): drawObject with an x,y (o2_drawObject) moves an
; object; the renderer draws from the staged room record (RES, bank 4) and
; the redraw window came from the ROM OBCD - a moved object stayed at its
; default place.  From h_drawobj (snd_b1, config 0): DM_ID = the object,
; DM_X / DM_Y = its new cells (0xFF = not moved).  dm_stub (position-
; independent, run from ACT_TILE - block 1 is unmapped while bank 4 is in)
; patches the record and returns its rectangle; the rectangle is marked
; dirty as obj_dirty does (the first change of a pass: DIRTY, a later one
; DIRTY2).  Like ScummVM (addObjectToDrawQue) the old place is not erased.
; DM-RESIDENT (2026-12-13): dm_stub runs in place in the actor page's ROM
; window (DM_RUN) - no copy into ACT_TILE (0.86 ms a call, DRAWOBJ-MAP);
; the slot goes in E, kept on the stack across the first look.  No push
; ix: nothing here (dm_stub, dm_add, oq_add, cfg_set) uses IX.  The page
; goes back through stub_copy's tail (sc_back).  (Block 1 has 2 bytes
; free on the e2e cart: the move test is `inc a` on DM_X's 0xFF.)
DM_RUN          equ   ST_WIN + (dm_stub_p - act_stubs_src)
dm_b1:
        ld    e,a                  ; DRAWOBJ-SLOT: A = the slot, 0xFF = scan
        ld    a,(UROM_LIVE)
        push  af                    ; the window's page, back at dm_x
        ld    a,0x80 + ACT_PAGE     ; UROM_LIVE first: a music read puts it back
        ld    (UROM_LIVE),a
        ld    b,0xDF
        out   (c),a
        push  de
        ; DREAM-COPIES (2026-11-25): a MOVE redraws the old place too - the
        ; record's rectangle before the move first (a read-only look), then
        ; the moved one.  The old image went only when something else covered
        ; it: every step of the dream's moving figure stayed on screen
        ; (ScummVM's frames: one at a time).
        ld    hl,(DM_X)             ; L = x, H = y: the move, kept
        ld    a,l
        inc   a
        jr    z,dm_one              ; x 0xFF - no move: the one rectangle
        push  hl
        ld    a,0xFF
        ld    (DM_X),a
        call  DM_RUN                ; the record as it stands (DM_X..H)
        or    a
        call  nz,dm_add
        pop   hl
        ld    (DM_X),hl             ; the move again
        pop   de                    ; E = the slot again
        push  de
dm_one: call  DM_RUN
        or    a
        jr    z,dm_x
        ld    a,b                   ; DREAM-ARM: B = n - slot at the match
        call  oq_add
        call  dm_add
dm_x:
        pop   de
        jp    sc_back               ; the caller's page (UROM_LIVE, port)
; DREAM-ARM: A = the record's rank (n - slot) -> appended to the draw
; queue (OQ_*; a new room's first entry sets OQ_ROOM; full: dropped)
oq_add:
        ld    e,a
        ld    hl,OQ_N
        ld    a,(hl)
        or    a
        jr    nz,oqa_1
        ld    a,(VARS+8)            ; VAR_ROOM
        ld    (OQ_ROOM),a
        xor   a
oqa_1:  cp    OQ_CAP
        ret   nc
        inc   (hl)
        ld    c,a
        ld    b,0
        ld    hl,OQ_Q
        add   hl,bc
        ld    (hl),e
        ret
; DM_X..DM_H (cells) -> unioned into the redraw window (DIRTY_* for the
; pass's first change, DIRTY2_* after), OBJ_REDRAW = 1
dm_add:
        ld    a,(DM_X)
        ld    d,a                   ; D = x0
        ld    hl,DM_W
        add   a,(hl)
        ld    c,a                   ; C = x1
        ld    a,(DM_Y)
        ld    e,a                   ; E = y0
        ld    hl,DM_H
        add   a,(hl)
        ld    b,a                   ; B = y1
        ld    hl,DIRTY2_X0
        ld    a,(OBJ_REDRAW)
        or    a
        jr    nz,dm_u
        call  dm_empty              ; the first change: both empty
        ld    hl,DIRTY_X0
        push  hl
        call  dm_empty
        pop   hl
dm_u:
        ld    a,d                   ; X0 = min
        cp    (hl)
        jr    nc,dm_1
        ld    (hl),a
dm_1:
        inc   hl
        ld    a,c                   ; X1 = max
        cp    (hl)
        jr    c,dm_2
        ld    (hl),a
dm_2:
        inc   hl
        ld    a,e                   ; Y0 = min
        cp    (hl)
        jr    nc,dm_3
        ld    (hl),a
dm_3:
        inc   hl
        ld    a,b                   ; Y1 = max
        cp    (hl)
        jr    c,dm_4
        ld    (hl),a
dm_4:
        ld    a,1
        ld    (OBJ_REDRAW),a
        ret
dm_empty:                           ; HL = a rectangle -> empty
        ld    (hl),0xFF
        inc   hl
        ld    (hl),0
        inc   hl
        ld    (hl),0xFF
        inc   hl
        ld    (hl),0
        ret
; The ACT_TILE stubs that live in the actor page's ROM (src/actor_stubs.inc,
; page offset ST_OFF - extract_bank5.py), not in block 1: stub_run copies one
; through the upper window into ACT_TILE and runs it.  HL = its window
; address, BC = its length.
om_build:                           ; DEPTH-OBJMASK
        ld    hl,ST_WIN + (om_stub_p - act_stubs_src)
        ld    bc,om_stub_end - om_stub
        jr    stub_run
os_build:                           ; DEPTH-OBJMASK H3: HL = MASKMAP's sum
        ld    hl,ST_WIN + (os_stub_p - act_stubs_src)
        ld    bc,os_stub_end - os_stub
        jr    stub_run
sg_build:                           ; OM-SIG: Z = the plane map unchanged
        ld    hl,ST_WIN + (sg_stub_p - act_stubs_src)
        ld    bc,sg_stub_end - sg_stub
        jr    stub_run
cv_build:                           ; INTRO-SYNC H4
        ld    hl,ST_WIN + (cv_stub_p - act_stubs_src)
        ld    bc,cv_stub_end - cv_stub
stub_run:
        call  stub_copy
        jp    ACT_TILE
; HL = a stub's window address, BC = its length -> copied into ACT_TILE
stub_copy:
        ld    a,(UROM_LIVE)
        push  af
        ld    a,0x80 + ACT_PAGE     ; UROM_LIVE first: a music read puts it back
        ld    (UROM_LIVE),a
        push  bc
        ld    b,0xDF
        out   (c),a
        pop   bc
        ld    de,ACT_TILE
        ldir
sc_back:                            ; DM-RESIDENT: dm_b1's exit too
        pop   af
        ld    (UROM_LIVE),a
        ld    b,0xDF
        out   (c),a
        ret
; OM-DEFER: HL = a redraw rectangle (X0, X1 cells; X0 0xFF = empty) ->
; unioned into the pending columns om_px .. om_px+1 (exclusive)
om_pend:
        ld    a,(hl)
        cp    0xFF
        ret   z
        ld    de,om_px
        ex    de,hl
        cp    (hl)
        jr    nc,omp_1
        ld    (hl),a
omp_1:  inc   de
        inc   hl
        ld    a,(de)
        cp    (hl)
        ret   c
        ld    (hl),a
        ret
om_clear:                           ; OM-DEFER: no columns pending
        ld    hl,0x00FF
        ld    (om_px),hl
        ret
ac_lights:      defb  0xFF          ; LIGHTS-REDRAW: var 12 as last drawn
om_px:          defb  0xFF, 0       ; OM-DEFER: the redrawn columns since the
                                    ; last mask build (first, end)
om_stale:       defb  0             ; 1 = an object was redrawn (bb_thaw)
om_sum:         defw  0             ; MASKMAP's sum at the last copy (H3)
; ROOM-COLOR (2026-11-22): roomOps sub-op 2 (h_ro2; RC_1 / RC_2 = the new
; C64 colours 1 and 2, RC_ON = 1; lr_core clears RC_ON at a room load, as
; resetRoomSubBlocks clears _roomPalette[0]; cam_pass re-applies it when the
; room's band unblanks - the call follows loadRoom, our render comes after).  ScummVM (V1 Zak) draws the room's colours 1 and 2
; from then on; here the pens the room's header colours 1 and 2 own are
; re-inked in a RAM copy of the room palette (PAL_RAM, P_PAL pointed at it;
; a room load points P_PAL back at the room's own palette and cam_pass
; re-applies RC_1 / RC_2 to it before the band shows).  rc_stub runs from ACT_TILE (the ART bank and bank 4
; are mapped while block 1 is not).
rc_b1:
        push  ix
        ld    hl,ST_WIN + (rc_stub_p - act_stubs_src)
        ld    bc,rc_stub_end - rc_stub
        call  stub_run              ; AIRPORT-SLOW: the stub in the page's ROM
        pop   ix
        ret
; SUN-DOOR (2026-12-02): after render_room (its rr_leave, through snd_b1) -
; op_stub puts the ENCD's drawObject moves onto the re-staged records; a
; move marks its columns for the object redraw (dm_add: OBJ_REDRAW), which
; the main loop runs before cam_pass shows the band.
op_b1:
        push  ix
        ld    hl,ST_WIN + (op_stub_p - act_stubs_src)
        ld    bc,op_stub_end - op_stub
        call  stub_run
        pop   ix
        or    a
        ret   z
        jp    dm_add
 ifdef  PLAYABLE
; ==================== TICKET-INV (2026-11-23): an inventory object's OBCD.
; The engine copies a picked-up object's OBCD into an Inventory resource, so
; its name and verb scripts outlive its room.  Here the OBCD is read from its
; HOME room's cart page (ROM first): the home slot comes from the build's
; table (tools/mkinvhome.py, cart page 31 at INV_HOME).  Reached through
; snd_b1 from the bank-5 bridges (on_inv / gve_inv, src/sd_data.inc).
;
; iv_find: IV_ID carried (OBJTAB owner not 0 and not 15 = the room) with a
; home slot -> that room's page in the upper window (iv_unmap puts the
; room's page back), HL = the OBCD (window), BC = its length, NC.  Carry =
; none, the window as it was.
iv_find:
        ld    bc,(IV_ID)
        call  obj_ent               ; HL = &OBJTAB[id] (an id >= OBJ_N: 0)
        ld    a,(hl)
        and   0x0F
        scf
        ret   z                     ; owner 0: nobody carries it
        cp    0x0F
        scf
        ret   z                     ; owner 15: a room object
        ld    a,(UROM_LIVE)
        ld    (iv_urom),a
        ld    a,0x80 + ACT_PAGE     ; the table's page (UROM_LIVE first: a
        call  iv_page               ; music read puts it back)
        ld    hl,(IV_ID)
        ld    de,INV_HOME
        add   hl,de
        ld    a,(hl)                ; the home slot + 1 (0 = none)
        sub   1
        jr    c,ivf_none
        push  af
        ld    e,a
        ld    d,0
        ld    hl,roomresb
        add   hl,de
        ld    a,(hl)                ; the home room's cart page
        add   a,0x80
        call  iv_page
        pop   af
        call  room_hdr              ; HL = its page header (window)
        ld    e,(hl)
        inc   hl
        ld    d,(hl)                ; DE = its OBJDATA (window)
        ex    de,hl
        push  hl                    ; the OBJDATA base
        ld    a,(hl)
        or    a
        jr    z,ivf_nopop           ; no object directory
        ld    b,a
        inc   hl
        ld    a,(IV_ID)
        ld    c,a
        ld    a,(IV_ID+1)
        ld    e,a
ivf_scan:
        ld    a,(hl)                ; id lo
        cp    c
        jr    nz,ivf_next
        inc   hl
        ld    a,(hl)                ; id hi
        dec   hl
        cp    e
        jr    z,ivf_hit
ivf_next:
        ld    a,l
        add   a,6
        ld    l,a
        jr    nc,ivf_nc
        inc   h
ivf_nc:
        djnz  ivf_scan
ivf_nopop:
        pop   hl
ivf_none:
        call  iv_unmap
        scf
        ret
ivf_hit:
        inc   hl
        inc   hl
        ld    e,(hl)
        inc   hl
        ld    d,(hl)                ; DE = the OBCD's offset in OBJDATA
        inc   hl
        ld    c,(hl)
        inc   hl
        ld    b,(hl)                ; BC = its length
        pop   hl
        add   hl,de                 ; HL = the OBCD (window)
        or    a                     ; NC
        ret
iv_unmap:
        ld    a,(iv_urom)
iv_page:                            ; A = an upper-ROM select -> the window
        ld    (UROM_LIVE),a
        push  bc
        ld    b,0xDF
        out   (c),a
        pop   bc
        ret
iv_urom:        defb  0

; obj_name's fallback: IV_ID -> ON_BUF = its name (the empty string when it
; is no inventory object of another room); C = ON_BUF's low byte.
inv_name_b1:
        call  iv_find
        ld    de,ON_BUF
        jr    c,ivn_end             ; none: the empty string
        ld    de,15
        add   hl,de                 ; the verb table
ivn_vt:
        ld    a,(hl)
        or    a
        jr    z,ivn_nm              ; the zero verb: the name follows
        inc   hl
        inc   hl
        jr    ivn_vt
ivn_nm:
        inc   hl
        ld    de,ON_BUF
        ld    b,21                  ; (the longest name is 21: mkinvhome)
ivn_cp:
        ld    a,(hl)
        or    a
        jr    z,ivn_un
        ld    (de),a
        inc   hl
        inc   de
        djnz  ivn_cp
ivn_un:
        call  iv_unmap
ivn_end:
        xor   a
        ld    (de),a                ; the terminator
        ld    c,ON_BUF & 0xFF
        ret

; get_verb_entry's fallback: IV_ID, IV_VERB -> A = the verb's entry (the
; exact verb, else the 0xFF fallback, else 0), C = IBUF's low byte; with an
; entry the OBCD is copied into IBUF (the script runs from there) - entry 0
; instead while a live slot runs from IBUF for another object.
inv_verb_b1:
        xor   a
        ld    (iv_ent),a
        call  iv_find
        jr    c,ivv_ret
        push  bc                    ; the length
        push  hl                    ; the OBCD
        ld    de,15
        add   hl,de
        ld    a,(IV_VERB)
        ld    c,a
        ld    b,0                   ; the 0xFF fallback's entry
ivv_vt:
        ld    a,(hl)
        or    a
        jr    z,ivv_end
        inc   hl
        ld    d,(hl)                ; the entry byte
        inc   hl
        cp    c
        jr    z,ivv_hit
        cp    0xFF
        jr    nz,ivv_vt
        ld    b,d
        jr    ivv_vt
ivv_end:
        ld    d,b
ivv_hit:
        pop   hl
        pop   bc
        ld    a,d
        ld    (iv_ent),a            ; BUS H6: the entry, BEFORE iv_busy (it
        or    a                     ; clobbers A and DE)
        jr    z,ivv_out             ; no script for this verb
        ; IBUF-CACHE (2026-11-28): always load - a script of another
        ; object still running from IBUF gets its own code back before it
        ; next runs (ivc_b1, from the scheduler and doSentence)
ivv_cp:
        ld    de,IBUF
        ldir                        ; (mkinvhome: every OBCD <= IBUF_LEN)
        ld    hl,(IV_ID)
        ld    (iv_own),hl
ivv_out:
        call  iv_unmap
ivv_ret:
        ld    a,(iv_ent)
        ld    c,IBUF & 0xFF
        ret
iv_ent:         defb  0
iv_own:         defw  0             ; the object IBUF holds (rule (a))
; IBUF-CACHE (2026-11-28): IBUF is a one-object cache of inventory OBCDs.
; Called (snd_b1) before a slot runs and after a nested doSentence returns:
; when the slot at CURSLOT has its pc inside IBUF but IBUF holds another
; object's code, that slot's object (its id's low byte - every carried
; object in the game is < 256) is copied back in.  The scripts are
; read-only copies, so reloading is exact.  (Leslie's helmet, 66, re-sends
; Take off to Melissa's, 65, nested: 65 loads, runs, and 66 resumes in its
; own code again - ScummVM keeps both in memory.)
ivc_b1:
        ld    hl,(CURSLOT)
        inc   hl
        ld    e,(hl)
        inc   hl
        ld    d,(hl)                ; DE = the slot's pc
        ld    hl,-IBUF
        add   hl,de
        ret   nc                    ; below IBUF
        ld    bc,-IBUF_LEN
        add   hl,bc
        ret   c                     ; past IBUF
        ld    hl,(CURSLOT)
        dec   hl
        ld    a,(hl)                ; the slot's id (low byte)
        ld    hl,iv_own
        cp    (hl)
        ret   z                     ; IBUF holds it
        ld    l,a
        ld    h,0
        ld    (IV_ID),hl
        call  iv_find
        ret   c                     ; (no longer carried: left as it is)
        ld    de,IBUF
        ldir
        ld    hl,(IV_ID)
        ld    (iv_own),hl
        jp    iv_unmap
; BUS H2: getObjPreposition's fallback: IV_ID -> A = its home OBCD+12 >> 5,
; 0xFF when it is no carried object of another room.
inv_prep_b1:
        call  iv_find
        ld    a,0xFF
        ret   c
        ld    de,12
        add   hl,de
        ld    a,(hl)
        rlca
        rlca
        rlca
        and   7
        push  af
        call  iv_unmap
        pop   af
        ret
; BUS H4: A = an OBCD offset -> A = that byte of IV_ID's home OBCD, C = 1;
; C = 0 when it is no carried object of another room.
inv_obyte_b1:
        ld    (iv_ent),a
        call  iv_find
        ld    c,0
        ret   c
        ld    a,(iv_ent)
        ld    e,a
        ld    d,0
        add   hl,de
        ld    a,(hl)
        push  af
        call  iv_unmap
        pop   af
        ld    c,1
        ret
; carry = a live slot's pc lies in IBUF and IBUF holds another object.
; BC, HL preserved.
iv_busy:
        push  bc
        push  hl
        ld    hl,SLOTS+1            ; &status of slot 0
        ld    b,NUM_SLOTS
ivb_lp:
        ld    a,(hl)
        and   0x7F
        jr    z,ivb_nx              ; dead
        inc   hl
        ld    e,(hl)
        inc   hl
        ld    d,(hl)                ; DE = its pc
        dec   hl
        dec   hl
        push  hl                    ; pc in [IBUF, IBUF + IBUF_LEN)?
        ex    de,hl                 ; HL = the pc
        ld    de,IBUF
        or    a
        sbc   hl,de                 ; carry: below IBUF
        jr    c,ivb_no
        ld    de,IBUF_LEN
        or    a
        sbc   hl,de                 ; carry: inside
        jr    nc,ivb_no
        pop   hl
        jr    ivb_live
ivb_no:
        pop   hl
ivb_nx:
        inc   hl
        inc   hl
        inc   hl
        inc   hl
        djnz  ivb_lp
        or    a
        jr    ivb_out
ivb_live:
        ld    hl,(iv_own)           ; busy: another object's copy?
        ld    de,(IV_ID)
        or    a
        sbc   hl,de
        scf
        jr    nz,ivb_out
        or    a                     ; the same object: copy again (same bytes)
ivb_out:
        pop   hl
        pop   bc
        ret
 endif
act_core_end:
