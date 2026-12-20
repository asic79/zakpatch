; SPDX-FileCopyrightText: 2026 asic79
; SPDX-License-Identifier: GPL-3.0-or-later
stage_d_start:
; ============================================================ Stage D (2026-11-16)
; The actor/box/walk/message/object-script model and the intro opcode set,
; transcribed from tools/v1ops.py + tools/v1model.py (both engine-verified by
; [v1play] against data/trace_play.log).  Compiled under BOTH layouts: the
; harness keeps it inline in the main block, the full cart pages it into
; bank 5 (SD_CODE) so the interaction model is available in the game loop.
; Every semantic below traces back to the verified reference; anything the
; reference does not model ends loudly.
;
; Actor record (13 actors x 24 bytes at ACTORS, index = number 1..12):
;   +0 room          +1 x            +2 y            +3 visible
;   +4 moving        +5 walkbox      +6 facing       +7 target_facing
;   +8 dest_x        +9 dest_y       +10 destbox     +11 destdir
;   +12 curbox       +13 xfrac       +14 yfrac       +15 xadd
;   +16 yadd         +17 threshold   +18 delta_x     +19 delta_y
;   +20 walk_facing  +21 sound       +22 talk_color  +23 number
; facing/target_facing hold the direction divided by 90 (0 = 0 deg, 1 = 90,
; 2 = 180, 3 = 270) so a byte carries every case; the reference's degree
; values are that code times 90.  Positions are the raw byte units (x = 8-px,
; y = 2-px).
; Movement flags: bit0 MF_NEW_LEG, bit1 MF_IN_LEG, bit2 MF_TURN, bit3
; MF_LAST_LEG.
;
; Skipped by design (the verified reference never reads them):
;   talking_actor (always 0, so putActor's stopTalk branch never fires),
;   ego_positioned (set by the reference, never read),
;   putActorInRoom's act-7 Caponian workaround (needs object state for id
;   344, which the port's 256-entry state tables cannot represent; the
;   reference never has it either, because setState effects are unmodelled
;   and consume-only on both sides).  The full cart (RENDER_EN) has it since
;   CAPONIAN-WA (2026-12-01): cap_wa in the fsrc block, OBJTAB holds 344.
;
; Loud-stop markers (DONE_FLAG values):
;   0xEE unmodelled dynamic opcode (h_default, existing)
;   0xEA actorOps sub-op 3 (actor name) or an unknown sub-opcode - the
;        reference raises Stop, the slot dies
;   0xEC cross-box walk step (getNextBox + getClosestPtOnBox): not ported -
;        the intro never leaves the current box (room 46 has one box, room 58
;        none) and the gate-point math needs 32-bit signed multiply/divide.
;        Ported when a multi-box room enters a verified trace.
;   0xED the box-snap binary search did not converge (hang guard; the
;        engine's search converges for valid data)
;
; Known limitations (documented debt, same class as the existing 256-entry
; state tables):
;   - slot records carry an 8-bit id, so object-script slots store the object
;     id's low byte (671 -> 0x9F); a global script numbered 0x9F would alias.
;   - stop_object_script matches room-local slots by that low byte.

; --- operand resolvers for the third parameter -----------------------------
resolve_byte_p3:
        push  af
        ld    a,(ix+0)
        and   0x20
        jp    z,rb_direct_pop
        pop   af
        jp    rb_var

; --- direction helpers -----------------------------------------------------
; facing/target_facing hold the direction divided by 90 (0 = 0 degrees, 1 =
; 90, 2 = 180, 3 = 270) so a byte carries the 270-degree case; the reference's
; 0/90/180/270 values are that byte times 90.  The old-direction index (0-3)
; exists only inside these helpers.
; A = new-direction code (0-3) -> A = old-direction index (0-3)
nd2o:
        or    a
        jr    z,nd2o_0
        dec   a
        jr    z,nd2o_1
        dec   a
        jr    z,nd2o_2
        ld    a,0               ; code 3 = 270 degrees
        ret
nd2o_0:
        ld    a,3               ; code 0 = 0 degrees
        ret
nd2o_1:
        ld    a,1               ; code 1 = 90 degrees
        ret
nd2o_2:
        ld    a,2               ; code 2 = 180 degrees
        ret

; A = old-direction index (0-3) -> A = new-direction code (0-3)
od2n:
        push  de               ; the callers address the actor record via
        ld    e,a              ; DE after the call - the old body's
        ld    d,0              ; ld e,a/ld d,0 wiped it and every rec+7
        ld    hl,OD2N          ; /moving store landed at 0x0005-0x0008
        add   hl,de
        ld    a,(hl)
        pop   de
        ret

; A = actor number -> HL = &record, carry clear; carry set = invalid
; (0 or > 12).  A is preserved.
actor_rec:
        push  af
        or    a
        jp    z,ar_bad
        cp    13
        jp    nc,ar_bad
        ld    l,a
        ld    h,0
        add   hl,hl             ; *2
        add   hl,hl             ; *4
        add   hl,hl             ; *8
        push  hl
        add   hl,hl             ; *16
        pop   de
        add   hl,de             ; *24
        ld    de,ACTORS
        add   hl,de
        pop   af
        or    a                 ; carry clear
        ret
ar_bad:
        pop   af
        scf
        ret

; C = box number -> HL = &the box record (BOXDATA_PTR + 2 + 8*box)
bfa_rec:
        ld    b,0
        ld    l,c
        ld    h,0
        add   hl,hl
        add   hl,hl
        add   hl,hl             ; 8*box
        ld    de,2
        add   hl,de             ; the records start after [width][count]
        ld    de,(BOXDATA_PTR)
        add   hl,de
        ret

; C = box number -> A = the record's flags byte.  Mirrors v1ref.box_flags:
; a count-sized request returns the last box, anything above returns 0.
box_flags_a:
 ifdef  PLAYABLE
        jp    bfx               ; BOXFLAGS: the flags from RAM (sd_data.inc)
 else
        ld    a,(NBCOUNT)
 endif
        or    a
        ret   z                 ; no room data: flags 0
        ld    a,c
        ld    hl,NBCOUNT
        cp    (hl)
        jp    c,bfa_ok
        jp    nz,bfa_none       ; above the count: flags 0
        ld    a,(NBCOUNT)       ; == count: the engine returns the LAST box
        dec   a
bfa_ok:
        ld    c,a
        call  bfa_rec
        ld    de,7
        add   hl,de             ; the flags byte sits at record offset 7
        ld    a,(hl)
        ret
bfa_none:
        ld    a,0
        ret

; DE = actor record base -> A = 1 when the actor is the player
; (Actor_v2::isPlayer: number == VAR(VAR_EGO), var 0), else 0.
is_player:                      ; PLAYER-RANGE (2026-11-27): ScummVM
        ld    hl,23                 ; Actor_v2::isPlayer for v1 Zak is
        add   hl,de                 ; VAR(42) <= number <= VAR(43) (the kids
        ld    c,(hl)                ; - every kid, not just the ego); this
        ld    a,(VARS+84)           ; was number == VAR_EGO
        ld    b,a
        ld    a,c
        cp    b
        jr    c,ipl_no              ; number < var 42
        ld    a,(VARS+86)
        cp    c
        jr    c,ipl_no              ; var 43 < number
        ld    a,1
        ret
ipl_no: xor   a
        ret

; A = 8-bit value -> A = |A|
abs_a:
        or    a
        ret   p
        neg
        ret

; The 5-arg checkXYInBoxBounds (actor.cpp, used by Actor_v2::
; adjustXYToBeInBox).  HL = &box record (uy, ly, ulx, urx, llx, lrx, ...),
; A = x, C = y -> B = dist, A = foundX, C = foundY.  All integer math on
; bytes; the sums fit 9 bits, so (a+b)>>1 is add + rra.
check5:
        ld    (c5_x),a
        ld    a,c
        ld    (c5_y),a
        ld    a,(hl)            ; uy
        ld    (c5_uy),a
        inc   hl
        ld    a,(hl)
        ld    (c5_ly),a
        inc   hl
        ld    a,(hl)
        ld    (c5_ulx),a
        inc   hl
        ld    a,(hl)
        ld    (c5_urx),a
        inc   hl
        ld    a,(hl)
        ld    (c5_llx),a
        inc   hl
        ld    a,(hl)
        ld    (c5_lrx),a
        ; branch 1: y < uy -> dest_y = uy, xmin = ulx, xmax = urx
        ld    a,(c5_y)
        ld    c,a
        ld    a,(c5_uy)
        cp    c                 ; carry = uy < y, zero = uy == y
        jr    c,c5_b2
        jr    z,c5_b2
        ld    a,(c5_uy)
        ld    (c5_dy),a
        ld    a,(c5_ulx)
        ld    (c5_xmin),a
        ld    a,(c5_urx)
        ld    (c5_xmax),a
        jp    c5_clamp
c5_b2:
        ; branch 2: y >= ly -> dest_y = ly, xmin = llx, xmax = lrx
        ld    a,(c5_y)
        ld    c,a
        ld    a,(c5_ly)
        cp    c                 ; carry = ly < y, zero = ly == y
        jr    c,c5_b2hit
        jr    z,c5_b2hit
        jr    c5_b3             ; ly > y: neither branch 1 nor 2
c5_b2hit:
        ld    a,(c5_ly)
        ld    (c5_dy),a
        ld    a,(c5_llx)
        ld    (c5_xmin),a
        ld    a,(c5_lrx)
        ld    (c5_xmax),a
        jp    c5_clamp
c5_b3:
        ; branch 3: x >= ulx, x >= llx, x < urx, x < lrx -> the point itself
        ld    a,(c5_x)
        ld    c,a
        ld    a,(c5_ulx)
        cp    c                 ; carry = ulx < x, zero = equal
        jr    c,c5_b3a
        jr    z,c5_b3a
        jr    c5_b4             ; x < ulx
c5_b3a:
        ld    a,(c5_x)
        ld    c,a
        ld    a,(c5_llx)
        cp    c
        jr    c,c5_b3b
        jr    z,c5_b3b
        jr    c5_b4             ; x < llx
c5_b3b:
        ld    a,(c5_x)
        ld    c,a
        ld    a,(c5_urx)
        cp    c                 ; carry = urx < x, zero = equal
        jp    c,c5_b4           ; x > urx fails x < urx
        jp    z,c5_b4           ; x == urx fails x < urx
c5_b3c:
        ld    a,(c5_x)
        ld    c,a
        ld    a,(c5_lrx)
        cp    c                 ; carry = lrx < x, zero = equal
        jp    c,c5_b4           ; x > lrx fails x < lrx
        jp    z,c5_b4
        ; branch 3 hits: dest = (x, y), xmin = xmax = x
c5_exact:
        ld    a,(c5_x)
        ld    (c5_dx),a
        ld    (c5_xmin),a         ; xmin = xmax = x - both loads must come
        ld    (c5_xmax),a         ; from c5_x (storing the y here clamped
        ld    a,(c5_y)            ; every branch-3 snap to (y, y) and the
        ld    (c5_dy),a           ; opctest caught it)
        jp    c5_clamp
c5_b4:
        ; branch 4: the binary search down the trapezoid
        ld    a,(c5_y)
        ld    (c5_dy),a
        ld    a,(c5_ulx)
        ld    (c5_ul),a
        ld    a,(c5_llx)
        ld    (c5_ll),a
        ld    a,(c5_urx)
        ld    (c5_ur),a
        ld    a,(c5_lrx)
        ld    (c5_lr),a
        ld    a,(c5_uy)
        ld    (c5_top),a
        ld    a,(c5_ly)
        ld    (c5_bot),a
        ld    a,64
        ld    (c5_cnt),a        ; hang guard: the engine's search converges
c5_srch:
        ld    a,(c5_ul)
        ld    c,a
        ld    a,(c5_ll)
        add   a,c
        rra
        ld    (c5_xmin),a       ; (ul+ll)//2
        ld    a,(c5_ur)
        ld    c,a
        ld    a,(c5_lr)
        add   a,c
        rra
        ld    (c5_xmax),a       ; (ur+lr)//2
        ld    a,(c5_top)
        ld    c,a
        ld    a,(c5_bot)
        add   a,c
        rra
        ld    (c5_cury),a       ; (top+bottom)//2
        ld    a,(c5_y)
        ld    c,a
        ld    a,(c5_cury)
        cp    c                 ; carry = cury < y, zero = equal
        jp    z,c5_sout
        jp    c,c5_slow         ; cury < y: the top half narrows
        ; cury > y: bottom = cury, ll = xmin, lr = xmax
        ld    a,(c5_cury)
        ld    (c5_bot),a
        ld    a,(c5_xmin)
        ld    (c5_ll),a
        ld    a,(c5_xmax)
        ld    (c5_lr),a
        jr    c5_snext
c5_slow:
        ld    a,(c5_cury)
        ld    (c5_top),a
        ld    a,(c5_xmin)
        ld    (c5_ul),a
        ld    a,(c5_xmax)
        ld    (c5_ur),a
c5_snext:
        ld    a,(c5_cnt)
        dec   a
        ld    (c5_cnt),a
        jp    z,c5_guard
        jp    c5_srch
c5_sout:
        jp    c5_clamp
c5_guard:
        ld    a,0xED
        ld    (DONE_FLAG),a
        jp    halt
c5_clamp:
        ; dest_x = clamp(x, xmin, xmax)
        ld    a,(c5_x)
        ld    c,a
        ld    a,(c5_xmin)
        cp    c                 ; carry = xmin < x, zero = equal
        jp    c,c5_cl2
        jp    z,c5_cl2
        ld    a,(c5_xmin)       ; x < xmin: dest_x = xmin
        ld    (c5_dx),a
        jr    c5_dist
c5_cl2:
        ld    a,(c5_x)
        ld    c,a
        ld    a,(c5_xmax)
        cp    c                 ; carry = xmax < x
        jp    c,c5_cl3
        ld    a,(c5_x)          ; xmin <= x <= xmax: dest_x = x
        ld    (c5_dx),a
        jr    c5_dist
c5_cl3:
        ld    a,(c5_xmax)
        ld    (c5_dx),a
c5_dist:
        ; x_dist = |x - dx|; y_dist = |y - dy| // 4
        ld    a,(c5_x)
        ld    c,a
        ld    a,(c5_dx)
        sub   c
        call  abs_a
        ld    c,a               ; C = x_dist (kept: y goes through B -
        ld    a,(c5_y)          ; the old body reloaded C with y here, so
        ld    b,a               ; every box scored with x_dist = y and the
        ld    a,(c5_dy)         ; tie rule picked box 0 - PLAYGAME-DIV4)
        sub   b
        call  abs_a
        srl   a
        srl   a                 ; y_dist // 4
        ld    b,a               ; B = y_dist
        ; dist = x_dist < y_dist ? (x_dist >> 1) + y_dist : (y_dist >> 1) + x_dist
        ld    a,c               ; A = x_dist
        cp    b                 ; carry = x_dist < y_dist
        jr    c,c5_d1
        ld    a,b
        srl   a
        add   a,c               ; (y_dist >> 1) + x_dist
        jr    c5_dout
c5_d1:
        ld    a,c
        srl   a
        add   a,b               ; (x_dist >> 1) + y_dist
c5_dout:
        ld    b,a               ; B = dist
        ld    a,(c5_dy)
        ld    c,a
        ld    a,(c5_dx)
        ret                   ; B = dist, A = foundX, C = foundY

; DE = actor record base -> adjustXYToBeInBox: A = foundX, C = foundY,
; B = box.  DE is preserved (the caller's record base).
adjust_xy:
        push  de
        push  hl
        push  bc
        ld    (ax_de),de
        ld    (ax_x),a           ; the DESTINATION x (passed in A) - not the
        ld    a,c                ; actor's current position: reading the
        ld    (ax_y),a           ; record here snapped every walk to where
        ld    a,(ax_x)           ; the actor already stood and the
        ld    (ax_fx),a          ; "already there" check killed the walk
        ld    a,(ax_y)           ; (caught by the opctest)
        ld    (ax_fy),a
        ld    a,0xFF
        ld    (ax_bx),a
        ld    (ax_best),a
        ld    a,(NBCOUNT)
        or    a
        jp    z,ax_out
        ld    a,(NBCOUNT)
        dec   a
        ld    (ax_i),a          ; the boxes descend: count-1 .. 0
ax_loop:
        ld    a,(ax_i)
        ld    c,a               ; C = the box number
        call  bfa_rec           ; HL = &record
        push  hl
 ifdef  PLAYABLE
        call  bfx_ax            ; BOXFLAGS: the flags from RAM
        nop
        nop
 else
        ld    de,7
        add   hl,de
        ld    a,(hl)            ; the flags byte
 endif
        pop   hl
        bit   7,a
        jr    z,ax_proc         ; not invisible: process
        bit   5,a
        jr    z,ax_skip         ; invisible, not player-only: skip
        ld    de,(ax_de)
        push  hl                ; BOX-SNAP (2026-11-27, E2E): is_player uses
        call  is_player         ; HL - the box record check5 reads next; a
        pop   hl                ; non-player's invisible player-only box was
        or    a                 ; scored from a wrong address (Lou, room 7)
        jr    nz,ax_skip        ; the player skips player-only boxes
ax_proc:
        ld    de,(ax_de)
        ld    a,(ax_y)
        ld    c,a
        ld    a,(ax_x)
        call  check5            ; HL = &record -> B = dist, A = fx, C = fy
        ld    (ax_t1),a         ; fx
        ld    a,c
        ld    (ax_t2),a         ; fy
        ld    a,b               ; dist
        or    a
        jr    nz,ax_cmp
        ; dist == 0: take this box immediately
        ld    a,(ax_t1)
        ld    (ax_fx),a
        ld    a,(ax_t2)
        ld    (ax_fy),a
        ld    a,(ax_i)
        ld    (ax_bx),a
        jp    ax_out
ax_cmp:
        ld    c,a               ; dist
        ld    a,(ax_best)
        cp    c                 ; carry = best < dist: keep the old one
        jp    c,ax_next
        jp    z,ax_next         ; a tie keeps the FIRST box found too
                                ; (v1model: dist < best_dist - PLAYGAME-DIV4)
        ld    a,c
        ld    (ax_best),a
        ld    a,(ax_t1)
        ld    (ax_fx),a
        ld    a,(ax_t2)
        ld    (ax_fy),a
        ld    a,(ax_i)
        ld    (ax_bx),a
ax_next:
        ld    a,(ax_i)
        dec   a
        ld    (ax_i),a
        inc   a
        jp    nz,ax_loop
        jp    ax_out
ax_skip:
        ld    a,(ax_i)
        dec   a
        ld    (ax_i),a
        inc   a
        jp    nz,ax_loop
ax_out:
        pop   bc
        pop   hl
        pop   de
        ld    a,(ax_fy)
        ld    c,a
        ld    a,(ax_bx)
        ld    b,a
        ld    a,(ax_fx)
        ret

; --- actor subroutines ------------------------------------------------------
; DE = record base.  hide_actor.
actor_hide:
        push  hl
        push  de
        ld    hl,3
        add   hl,de
        ld    a,(hl)
        or    a
        jr    z,ah_out
        ld    hl,4
        add   hl,de
        ld    (hl),0            ; stop the walk
        ld    hl,3
        add   hl,de
        ld    (hl),0
ah_out:
        pop   de
        pop   hl
        ret

; DE = record base.  show_actor: nothing in room 0 or when already visible;
; otherwise snap to the box and become visible.
actor_show:
        ld    a,(CURRENT_ROOM)
        or    a
        ret   z
        push  hl
        push  de
        ld    hl,3
        add   hl,de
        ld    a,(hl)
        or    a
        jr    nz,as_out
        call  actor_adjust_pos
        ld    hl,3
        add   hl,de
        ld    (hl),1
as_out:
        pop   de
        pop   hl
        ret

; DE = record base.  adjust_actor_pos: snap (x, y) into the nearest box,
; park dest_x at -1 and stop the walk.
actor_adjust_pos:
        push  hl
        push  bc
        ld    hl,1
        add   hl,de
        ld    a,(hl)            ; x
        inc   hl
        ld    c,(hl)            ; y
        call  adjust_xy         ; DE preserved -> A = fx, C = fy, B = box
        ld    hl,1
        add   hl,de
        ld    (hl),a            ; x = fx
        inc   hl
        ld    (hl),c            ; y = fy
        ld    hl,10
        add   hl,de
        ld    (hl),b            ; destbox
        ld    hl,5
        add   hl,de
        ld    (hl),b            ; walkbox
        ld    hl,8
        add   hl,de
        ld    (hl),0xFF         ; dest_x = -1
        ld    hl,4
        add   hl,de
        ld    (hl),0            ; stop the walk
        pop   bc
        pop   hl
        ret

; DE = record base, A = x, C = y.  Actor::putActor(x, y, own room).
actor_put:
        push  hl
        push  de
        inc   de
        ld    (de),a            ; x
        ld    a,c
        inc   de
        ld    (de),a            ; y
        pop   de
        ld    hl,3
        add   hl,de
        ld    a,(hl)            ; visible
        or    a
        jr    z,ap_show
        ; visible: in the current room -> stop + re-snap; otherwise hide
        ld    a,(de)            ; the actor's room
        ld    hl,CURRENT_ROOM
        cp    (hl)
        jr    z,ap_inroom
        call  actor_hide
        jr    ap_out
ap_inroom:
        ld    hl,4
        add   hl,de
        ld    a,(hl)
        ld    (hl),0            ; stop the walk
        or    a                 ; ACTOR-DRAW S3b: it was moving - the stand
        ld    c,1               ; frame (event)
        call  nz,ev_chore
        call  actor_adjust_pos
        jr    ap_out
ap_show:
        ; invisible: show it when the room is the current one
        ld    a,(de)
        ld    hl,CURRENT_ROOM
        cp    (hl)
        call  z,actor_show
ap_out:
        pop   hl
        ret

; DE = record base.  One Actor_v2::walkActor pass.
walk_actor:
        ld    hl,4
        add   hl,de
        ld    a,(hl)            ; moving
        bit   2,a               ; MF_TURN
        jr    z,wk_nt
        ; turning: one facing step per pass
        push  de
        call  upd_direction     ; A = the new direction (DE preserved)
        pop   de
        ld    c,a
        ld    hl,7
        add   hl,de
        ld    a,(hl)            ; target_facing
        cp    c
        jr    nz,wk_ts
        ld    hl,4
        add   hl,de
        ld    a,(hl)
        and   0xFB              ; the turn is over
        ld    (hl),a
wk_ts:
        ld    a,c
        ld    hl,6
        add   hl,de
        cp    (hl)              ; set_direction: facing == dir -> done
        ret   z
        ld    (hl),a            ; facing = new_dir
        ret
wk_nt:
        bit   0,a               ; MF_NEW_LEG
        ret   z
        bit   1,a               ; MF_IN_LEG
        jr    z,wk_step
        bit   3,a               ; MF_LAST_LEG
        jr    z,wk_leg
        ; the last leg finished: turn to the destination direction
        ld    (hl),4            ; moving = MF_TURN
        ld    c,1               ; ACTOR-DRAW S3b: the stand frame (event)
        call  ev_chore
        ld    hl,11
        add   hl,de
        ld    a,(hl)            ; destdir
        inc   a
        ret   z                 ; -1: no turn
        dec   a
        ld    hl,7
        add   hl,de
        ld    (hl),a            ; target_facing = destdir
        ret
wk_step:
        jp    actor_walk_step
wk_leg:
        ; set_box(curbox), then either the last leg or the next gate point
        ld    hl,12
        add   hl,de
        ld    a,(hl)            ; curbox
        ld    hl,5
        add   hl,de
        ld    (hl),a            ; walkbox = curbox
        ld    hl,10
        add   hl,de
        ld    a,(hl)            ; destbox
        ld    hl,5
        add   hl,de
        cp    (hl)
        jr    nz,wk_cross
        ; same box: straight to the destination
        ld    hl,4
        add   hl,de
        ld    a,(hl)
        or    0x08              ; MF_LAST_LEG
        ld    (hl),a
        jr    wk_calc
wk_cross:
        jp    walk_cross        ; the cross-box step (fx_code.inc, 2026-11-20 -
                                ; it was the 0xEC loud stop)
wk_calc:
        ; calc_movement_factor(dest)
        ld    hl,1
        add   hl,de
        ld    a,(hl)
        ld    (cmc_px),a
        inc   hl
        ld    a,(hl)
        ld    (cmc_py),a
        ld    hl,8
        add   hl,de
        ld    a,(hl)
        ld    (cmc_nx),a
        inc   hl
        ld    a,(hl)
        ld    (cmc_ny),a
wk_calc_f:                      ; walk_cross enters here with cmc_* = found
        call  setnxt            ; the leg target (v1model: self.next = nxt)
        ; already at the destination: park in the leg
        ld    a,(cmc_px)
        ld    c,a
        ld    a,(cmc_nx)
        cp    c
        jr    nz,cmc_go
        ld    a,(cmc_py)
        ld    c,a
        ld    a,(cmc_ny)
        cp    c
        jr    nz,cmc_go
        ld    hl,4
        add   hl,de
        ld    a,(hl)
        or    0x02              ; MF_IN_LEG
        ret
cmc_go:
        ld    a,(cmc_px)
        ld    c,a
        ld    a,(cmc_nx)
        sub   c                 ; diff_x = nx - px (signed byte) - the
        ld    (cmc_dx),a        ; operand order matters: px - nx walked
        call  abs_a             ; every actor the wrong way
        ld    (cmc_ax),a
        ld    a,(cmc_py)
        ld    c,a
        ld    a,(cmc_ny)
        sub   c                 ; diff_y (signed byte)
        ld    (cmc_dy),a
        call  abs_a
        ld    (cmc_ay),a
        ; threshold = max(|dy|, |dx|)
        ld    a,(cmc_ay)
        ld    c,a
        ld    a,(cmc_ax)
        cp    c                 ; carry = ax < ay
        jr    c,cmc_thay
        ld    (cmc_thr),a       ; ax >= ay: threshold = ax
        jr    cmc_thd
cmc_thay:
        ld    a,(cmc_ay)
        ld    (cmc_thr),a
cmc_thd:
        ; delta_x / walk_facing / the target's old index, by diff_x's sign
        ld    a,(cmc_dx)
        or    a
        jp    m,cmc_nx2         ; diff_x < 0
        ld    a,1
        ld    (cmc_delx),a
        ld    a,(cmc_dy)
        or    a
        jp    m,cmc_wf0
        ld    a,1               ; diff_y >= 0
        jr    cmc_wfs
cmc_wf0:
        xor   a                 ; diff_y < 0
cmc_wfs:
        ld    (cmc_wf),a
        ld    a,(cmc_ay)
        ld    c,a
        ld    a,(cmc_ax)
        cp    c                 ; carry = ax < ay = |dy| > |dx|
        jr    c,cmc_t1
        ld    a,1               ; diff_x >= 0 -> old 1
        jr    cmc_ts
cmc_t1:
        ld    a,(cmc_dy)
        or    a
        jp    m,cmc_t1n
        ld    a,2               ; 3 - 1
        jr    cmc_ts
cmc_t1n:
        ld    a,3               ; 3 - 0
cmc_ts:
        ld    (cmc_tgt),a
        jr    cmc_st
cmc_nx2:
        ld    a,0xFF
        ld    (cmc_delx),a      ; delta_x = -1
        ld    a,(cmc_dy)
        or    a
        jp    m,cmc_wf2
        ld    a,2               ; diff_y >= 0
        jr    cmc_wfs2
cmc_wf2:
        ld    a,3               ; diff_y < 0
cmc_wfs2:
        ld    (cmc_wf),a
        ld    a,(cmc_ay)
        ld    c,a
        ld    a,(cmc_ax)
        cp    c
        jr    c,cmc_t2
        ld    a,0               ; diff_x < 0 -> old 0
        jr    cmc_ts2
cmc_t2:
        ld    a,(cmc_dy)
        or    a
        jp    m,cmc_t2n
        ld    a,2
        jr    cmc_ts2
cmc_t2n:
        ld    a,3
cmc_ts2:
        ld    (cmc_tgt),a
cmc_st:
        ; delta_y
        ld    a,(cmc_dy)
        or    a
        ld    a,1
        jp    p,cmc_dy1
        ld    a,0xFF
cmc_dy1:
        ld    (cmc_dely),a
        ; store the leg state (record offsets 13..20)
        ld    hl,13
        add   hl,de
        ld    a,(cmc_ax)
        ld    (hl),a            ; xfrac = xadd
        inc   hl
        ld    a,(cmc_ay)
        ld    (hl),a            ; yfrac = yadd
        inc   hl
        ld    a,(cmc_ax)
        ld    (hl),a            ; xadd
        inc   hl
        ld    a,(cmc_ay)
        ld    (hl),a            ; yadd
        inc   hl
        ld    a,(cmc_thr)
        ld    (hl),a            ; threshold
        inc   hl
        ld    a,(cmc_delx)
        ld    (hl),a            ; delta_x
        inc   hl
        ld    a,(cmc_dely)
        ld    (hl),a            ; delta_y
        inc   hl
        ld    a,(cmc_wf)
        ld    (hl),a            ; walk_facing
        ; target_facing = od2n(tgt)
        ld    a,(cmc_tgt)
        call  od2n
        ld    (cmc_ntgt),a
        ld    hl,7
        add   hl,de
        ld    (hl),a            ; target_facing = the calc's target
        ; moving &= ~MF_IN_LEG; turn first when the facing differs, else step
        ld    hl,4
        add   hl,de
        ld    a,(hl)
        and   0xFD
        ld    (hl),a
        ld    a,(cmc_ntgt)
        ld    hl,6
        add   hl,de
        cp    (hl)
        jr    z,cmc_stp
        ld    hl,4
        add   hl,de
        ld    a,(hl)
        or    0x04              ; MF_TURN
        ld    (hl),a
        ld    c,1               ; ACTOR-DRAW S3b: a leg's walk start, the
        jp    ev_walk           ; facing differs
cmc_stp:
        ld    c,0               ; ACTOR-DRAW S3b: a leg's walk start
        call  ev_walk           ; (then the step - actor_walk_step follows)

; DE = record base.  One Actor_v2::actorWalkStep.
actor_walk_step:
        ; x axis: xfrac += xadd; at the threshold the position moves
        ld    hl,15
        add   hl,de
        ld    a,(hl)            ; xadd
        ld    hl,13
        add   hl,de
        add   a,(hl)            ; A = xfrac + xadd (unsigned, < 2*room width)
        ld    c,a
        ld    hl,17
        add   hl,de
        ld    b,(hl)            ; threshold
        ld    a,c
        cp    b
        jr    c,aws_xst         ; below the threshold: keep the accumulated frac
        ld    a,c
        sub   b
        ld    c,a               ; xfrac -= threshold
        ld    hl,1
        add   hl,de
        ld    a,(hl)            ; x
        call  nxp               ; HL = this actor's LEG target x (not dest)
        cp    (hl)              ; x == dest_x?
        jr    z,aws_xst
        ld    hl,18
        add   hl,de
        ld    a,(hl)            ; delta_x (signed)
        ld    hl,1
        add   hl,de
        add   a,(hl)
        ld    (hl),a            ; x += delta_x
aws_xst:
        ld    hl,13
        add   hl,de
        ld    (hl),c            ; store xfrac
        ; y axis
        ld    hl,16
        add   hl,de
        ld    a,(hl)            ; yadd
        ld    hl,14
        add   hl,de
        add   a,(hl)
        ld    c,a
        ld    hl,17
        add   hl,de
        ld    b,(hl)            ; threshold
        ld    a,c
        cp    b
        jr    c,aws_yst
        ld    a,c
        sub   b
        ld    c,a               ; yfrac -= threshold
        ld    hl,2
        add   hl,de
        ld    a,(hl)            ; y
        call  nyp               ; HL = this actor's LEG target y (not dest)
        cp    (hl)              ; y == dest_y?
        jr    z,aws_yst
        ld    hl,19
        add   hl,de
        ld    a,(hl)            ; delta_y (signed)
        ld    hl,2
        add   hl,de
        add   a,(hl)
        ld    (hl),a            ; y += delta_y
aws_yst:
        ld    hl,14
        add   hl,de
        ld    (hl),c            ; store yfrac
        ; arrived? (x, y) == dest -> MF_IN_LEG
        ld    hl,1
        add   hl,de
        ld    a,(hl)
        call  nxp               ; HL = this actor's LEG target x (not dest)
        cp    (hl)
        jr    nz,aws_out
        ld    hl,2
        add   hl,de
        ld    a,(hl)
        call  nyp               ; HL = this actor's LEG target y (not dest)
        cp    (hl)
        jr    nz,aws_out
        ld    hl,4
        add   hl,de
        ld    a,(hl)
        or    0x02              ; MF_IN_LEG
        ld    (hl),a
aws_out:
        ret

; DE = record base -> the pass's facing step (Actor::
; updateActorDirection).  Returns A = the new direction (new domain).
upd_direction:
        push  bc
        ld    hl,7
        add   hl,de
        ld    a,(hl)            ; target_facing (the remap's input)
        call  nd2o
        ld    (upd_ndo),a
        ld    hl,4
        add   hl,de
        ld    a,(hl)
        and   0xFB              ; moving & ~MF_TURN
        jr    z,upd_t3
        ; walking: TABLE2 through TABLE1 (walk_facing, the box flags).
        ; DE is the record base and must survive every table walk: the tail
        ; addresses rec+7/rec+6 through it (a destroyed DE once made the
        ; remap read the TABLE bytes as the facing and store the target
        ; into the table - the turn never converged).
        ld    hl,20
        add   hl,de
        ld    a,(hl)
        add   a,a
        add   a,a
        add   a,a               ; walk_facing * 8
        ld    b,a               ; B = walk_facing * 8
        ld    hl,5
        add   hl,de
        ld    c,(hl)            ; C = walkbox
        push  de
        push  bc
        call  box_flags_a       ; C = box -> A = flags
        pop   bc                ; B = walk_facing * 8
        pop   de
        and   0x07
        add   a,b               ; walk_facing*8 + (flags & 7)
        push  de
        ld    e,a
        ld    d,0
        ld    hl,REMAP_TABLE1
        add   hl,de
        ld    a,(hl)            ; the TABLE1 value (an old index 0-3)
        pop   de
        ld    c,a               ; C = the TABLE1 value - E must stay the
                                ; record pointer's low byte: ld e,a here
                                ; clobbered DE and the push/pop pair below
                                ; saved and restored the clobbered pair, so
                                ; the tail's tgt store and facing read hit
                                ; (rec_hi, T1val) and the turn never
                                ; converged (the [playE] walk-3 freeze)
        ld    a,(upd_ndo)
        add   a,a
        add   a,a
        add   a,a               ; ndo * 8
        add   a,c               ; + the T1 value: the TABLE2 index
        push  de                ; DE = the record base - protect it
        ld    e,a
        ld    d,0
        ld    hl,REMAP_TABLE2
        add   hl,de
        ld    a,(hl)            ; the remapped old-direction index
        pop   de                ; DE = the record base - really restored now
        jr    upd_map
upd_t3:
        ld    hl,5
        add   hl,de
        ld    c,(hl)            ; C = walkbox (remapDirection adds flags & 7)
        push  de
        call  box_flags_a       ; A = the box flags
        pop   de
        and   0x07
        ld    c,a
        ld    a,(upd_ndo)
        add   a,a
        add   a,a
        add   a,a               ; ndo * 8
        add   a,c               ; + (flags & 7)
        push  de
        ld    e,a
        ld    d,0
        ld    hl,REMAP_TABLE3
        add   hl,de
        ld    a,(hl)            ; the remapped old-direction index
        pop   de
upd_map:
        call  od2n              ; DE = the record base again
        ld    hl,7
        add   hl,de
        ld    (hl),a            ; target_facing = the remapped direction
        push  af
        call  nd2o              ; ndo(updated target)
        ld    (upd_ti),a
        pop   af
        ld    hl,6
        add   hl,de
        ld    a,(hl)            ; facing
        call  nd2o
        add   a,a
        add   a,a               ; ndo(facing) << 2
        ld    c,a
        ld    a,(upd_ti)
        add   a,c               ; the interpolate index 0-15
        push  de
        ld    e,a
        ld    d,0
        ld    hl,TURN_INTERP
        add   hl,de
        ld    a,(hl)
        pop   de
        call  od2n
        pop   bc
        ret

; --- message model ----------------------------------------------------------
; stop_talk
stop_talk:
        ld    b,5               ; ACTOR-DRAW S3b: the event STOPTALK
        call  ev_push
        xor   a                 ; stopTalk: _keepText = false
        ld    (MSG_KEEP),a
stop_talk_t:                    ; (actorTalk: the timing half only - the
        xor   a                 ; kept flag stays, TEXT-TUM: ScummVM's
        ld    (MSG_HAVE),a      ; actorTalk stops the talk only when the
        ld    (MSG_TALKDEL),a   ; text is not kept; _talkDelay = 0 always)
        ld    (MSG_TALKDEL+1),a
        ret

; resetSentence (ScummEngine_v2): vars 26/27/28 = var 38 / 0 / 0 and
; var 29 = 0 - direct C++ writes, invisible to the trace's writeVar lines.
; sentence_num is KEPT (v1ref.reset_sentence).
reset_sentence:
        ld    a,(VARS+76)        ; var 38 = VAR_BACKUP_VERB
        ld    (VARS+52),a        ; var 26 = the sentence verb
        ld    a,(VARS+77)
        ld    (VARS+53),a
        xor   a
        ld    (VARS+54),a        ; var 27 = 0
        ld    (VARS+55),a
        ld    (VARS+56),a        ; var 28 = 0
        ld    (VARS+57),a
        ld    (VARS+58),a        ; var 29 = 0
        ret

; freezeScripts(0) for v<=2 (v1ref.freeze_scripts): every slot except the
; executing one gets the freeze bit - status | 0x40 (the machine's encoding
; of the engine's status | 0x80) and FRFLAGS bit 0.  Dead slots, the
; executing slot and freezeResistant slots (FRFLAGS bit 1, verb 250's
; background object scripts) are exempt.  A frozen slot neither dispatches
; nor counts down its delay.
freeze_scripts:
        push  ix                  ; the caller's script pc lives in IX
        ld    ix,(CURSLOT)        ; the executing slot's &status
        ld    de,SLOTS+1
        push  ix
        pop   hl
        or    a
        sbc   hl,de
        srl   h
        rr    l
        srl   h
        rr    l
        ld    a,l                 ; A = the executing slot's index
        ld    (fs_ex),a
        xor   a                   ; B = the slot index
fs_loop:
        ld    (fs_idx),a
        ld    e,a
        ld    d,0
        push  de
        pop   hl
        add   hl,hl
        add   hl,hl               ; HL = 4 * index = the record start
        ld    bc,SLOTS
        add   hl,bc
        push  hl
        inc   hl
        ld    a,(hl)              ; the status byte
        pop   hl
        or    a
        jp    z,fs_next           ; dead: exempt
        ld    (fs_st),a           ; FREEZE-LEAK: the status, for the fr test
        ld    a,(fs_idx)
        ld    c,a                 ; C = the slot index; there is no Z80
        ld    a,(fs_ex)           ; 'ld c,(nn)' - that form silently
        cp    c                   ; assembled as 'ld c,0x1F', the label's
        jp    z,fs_next           ; low address BYTE, so only slot 31 was
                                  ; ever exempt and the EXECUTING slot
                                  ; froze (the [playE] element-95 fault)
        ld    hl,FRFLAGS
        ld    b,0                 ; C still holds the slot index; the old
        add    hl,bc              ; 'ld c,(fs_idx)' here froze every slot's
                                  ; flag into FRFLAGS+0x20 instead
        ld    a,(fs_st)           ; FREEZE-LEAK: only an object (room-local)
        and   WHERE_ROOM          ; slot can be freeze-resistant - a global
        ld    a,(hl)              ; script never is (ScummVM startScript:
        jr    z,fs_nofr           ; freezeResistant false)
        bit   1,a                 ; freezeResistant: exempt
        jp    nz,fs_next
fs_nofr:
        or    0x01                ; FRFLAGS bit 0 = frozen
        ld    (hl),a
        ld    a,(fs_idx)
        ld    e,a
        ld    d,0
        push  de
        pop   hl
        add   hl,hl
        add   hl,hl
        ld    bc,SLOTS
        add   hl,bc
        inc   hl                  ; &status
        ld    a,(hl)
        or    FROZEN
        ld    (hl),a              ; the status byte's bit 6
fs_next:
        ld    a,(fs_idx)
        inc   a
        cp    NUM_SLOTS
        jp    nz,fs_loop
        pop   ix
        ret
fs_ex:          defb 0
fs_idx:         defb 0
fs_st:          defb 0
; (unfreeze_scripts moved to src/sd_data.inc's tail - FREEZE-LEAK space)

; HL = the string's address in the bundle window.  actorTalk, then the first
; displayDialog (v<=3) inline, exactly like the reference's actor_talk.
actor_talk:
 if     RENDER_EN
        call  dk_queue         ; TEXT-KEEP: a kept segment not yet drawn
        xor   a                 ; TEXT-LOTTO: every print is new to the
        ld    (DLG_SEEN),a      ; drawer, the same string too (the lotto's
        ld    (DLG_SEEN+1),a    ; digits: one string, code 4); du_new sets it
 endif
        ld    a,(MSG_KEEP)      ; ACTOR-DRAW S3b: the event TALK (actor,
        ld    c,a               ; keep-text) - before the reset
        ld    a,(p2_act)
        ld    b,4
        call  ev_push
        call  stop_talk_t
        ld    a,0xFF
        ld    (MSG_HAVE),a
        ld    (VARS+6),a        ; var 3 = VAR_HAVE_MSG
        xor   a
        ld    (VARS+14),a       ; var 7 = VAR_CHARCOUNT = 0
        ld    (VARS+15),a
        ld    (MSG_PTR),hl
        ld    (MSG_SPACE),a     ; TEXT-TUM: MSG_COUNT / MSG_KEEP carry over a
 if     RENDER_EN               ; kept print (display_dialog: 60 + count * 6)
        ld    (DLG_START),hl    ; DIALOGUE: the segment start, the page
        ld    a,h               ; holding the string - TEXT-GARBAGE: a
        cp    0xC0              ; window string (0xC000+, room data) keeps
        ld    a,(SPAGE_CUR)     ; the window's page, read through it at the
        jr    c,at_spg          ; draw (dlg_map / dd_win, src/zak.asm)
        ld    a,(UROM_LIVE)
at_spg: ld    (DLG_SPG),a
 endif
        ; fall through
; displayDialog, version <= 3 timing path: the segment walk over the raw
; string bytes (lazy - the pending inserted space rides in MSG_SPACE).
display_dialog:
        ld    a,(MSG_HAVE)
        or    a
        ret   z
        ld    hl,(MSG_TALKDEL)
        ld    a,h
        or    l
        ret   nz                ; the timer still runs
        ld    a,(MSG_HAVE)
        cp    1
        jp    z,stop_talk       ; the message has ended: stopTalk
        ld    a,(MSG_KEEP)
        or    a
        jr    nz,dd_kp
        ld    (MSG_COUNT),a     ; not kept: the count starts at 0 (60 ticks)
dd_kp:  ; talk_delay = 60 + msg_count * 6 (TEXT-TUM: a kept print's count)
        ld    a,(MSG_COUNT)
        ld    l,a
        ld    h,0
        add   hl,hl             ; *2
        ld    b,h
        ld    c,l
        add   hl,hl             ; *4
        add   hl,bc             ; *6
        ld    bc,60
        add   hl,bc
        ld    (MSG_TALKDEL),hl
 if     RENDER_EN
        ld    hl,(MSG_PTR)      ; DIALOGUE: each new segment's start
        ld    (DLG_START),hl
 endif
dd_loop:
        ld    a,(MSG_SPACE)
        or    a
        jr    z,dd_fetch
        dec   a                 ; TEXT-GAP141: MSG_SPACE counts the pending
        ld    (MSG_SPACE),a     ; chars (an inserted space, an insert's text)
        jr    dd_char           ; - each one a printable char
dd_fetch:
        ld    hl,(MSG_PTR)
        ld    a,(hl)
        or    a
        jr    z,dd_end          ; NUL: end of string (the pointer stays put)
        inc   hl
        ld    (MSG_PTR),hl
        ld    c,a
        and   0x80
        jr    z,dd_ns
        ld    a,1
        ld    (MSG_SPACE),a
dd_ns:
        ld    a,c
        and   0x7F
        cp    8
        jr    nc,dd_char
dd_code:
        cp    4
        jr    c,dd_c123
        ; codes 4-7 carry one extra byte
        ld    hl,(MSG_PTR)
        inc   hl
        ld    (MSG_PTR),hl
 ifdef  PLAYABLE
        ; TEXT-GAP141: ScummVM counts the text a code inserts (its buffer
        ; holds it): code 6 the object's name, code 4 pr2_fmt's digits (with
        ; the space of a bit-7 code byte - MSG_SPACE's 1, overwritten; no
        ; code-6 byte has bit 7); 5 / 7 nothing (the drawer shows nothing)
        ld    hl,DLG_NUM
        cp    6
        jr    nz,dd_n4
        ld    bc,(DLG_OBJ)
        call  obj_name          ; HL = the name (DE, BC: pr2 keeps DE stacked)
        jr    dd_cnt
dd_n4:  cp    4
        jr    nz,dd_loop
dd_cnt: xor   a                 ; the length: cpir from BC = 0 to the NUL
        ld    b,a
        ld    c,a
        cpir
        ld    a,c
        cpl
        ld    (MSG_SPACE),a
 endif
        jr    dd_loop
dd_c123:
        cp    1
        jr    nz,dd_c23
        ld    a,64              ; newline: not a counted char - TEXT-TUM:
        ld    (MSG_COUNT),a     ; ScummVM's _msgCount = _screenWidth, a
        jr    dd_loop           ; byte: 320 -> 64
dd_c23:
        cp    2
        jr    z,dd_keep
        cp    3
        jr    nz,dd_loop        ; code 0 (from a 0x80 byte): ignored
dd_seg:
        ld    a,0xFF
        jr    dd_e2
dd_end:
        ld    a,1
dd_e2:  ld    (MSG_HAVE),a
        xor   a
        ld    (MSG_KEEP),a
        ld    (MSG_COUNT),a
        ret
dd_keep:
        xor   a
        ld    (MSG_HAVE),a
        ld    a,1
        ld    (MSG_KEEP),a
        ret
dd_char:
        ld    a,(MSG_COUNT)
        inc   a
        ld    (MSG_COUNT),a
        ld    hl,(MSG_TALKDEL)
        ld    bc,6
        add   hl,bc
        ld    (MSG_TALKDEL),hl
        ld    hl,(VARS+14)      ; var 7 = VAR_CHARCOUNT: +1 a char, 0 at
        inc   hl                ; the print (TEXT-TUM: no longer the count,
        ld    (VARS+14),hl      ; which a kept print carries over)
        jp    dd_loop

; --- object scripts ----------------------------------------------------------
; BC = object id (word), A = verb -> A = the verb entry byte (0 = none),
; HL = the OBCD's address in the bundle window (valid when A != 0).  Scans
; the current room's OBJDATA blob: [count][count x 6-byte dir][OBCD blobs],
; each dir entry [id_lo id_hi off_lo off_hi len_lo len_hi].
get_verb_entry:
        ld    (gve_verb),a
        ld    a,b
        ld    (gve_hi),a        ; the object id's high byte
        ld    hl,(OBJDATA_PTR)
        ld    a,(hl)
        or    a
        ret   z                 ; no object directory: no script
        ld    b,a               ; B = the directory entry count (djnz)
        inc   hl
gve_scan:
        ld    a,(hl)            ; id lo
        cp    c
        jr    nz,gve_next
        inc   hl
        ld    d,(hl)            ; id hi
        ld    a,(gve_hi)
        cp    d
        jr    z,gve_found
        dec   hl
gve_next:
        ld    de,6
        add   hl,de
        djnz  gve_scan
        ifdef PLAYABLE
        jp    gve_inv           ; TICKET-INV: not in this room - an inventory
        else                    ; object's verb entry from its home room
        ld    a,0               ; the object is not in this room
        ret
        endif
gve_found:
        inc   hl
        ld    e,(hl)
        inc   hl
        ld    d,(hl)            ; DE = the OBCD's offset within OBJDATA
        inc   hl
        inc   hl
        inc   hl                ; past the length word (unused here)
        ld    hl,(OBJDATA_PTR)
        add   hl,de
        push  hl                ; the OBCD base
        ld    bc,15
        add   hl,bc             ; the verb table sits at OBCD + 15
        ld    a,(gve_verb)
        ld    c,a               ; C = the wanted verb
        ld    b,0               ; B = the 0xFF fallback entry (0 = none)
gve_vt:
        ld    a,(hl)
        or    a
        jr    z,gve_vt_end      ; the zero-verb terminator
        inc   hl
        ld    d,(hl)            ; the entry byte
        inc   hl
        cp    c
        jr    z,gve_vt_hit      ; the exact verb wins immediately
        cp    0xFF
        jr    nz,gve_vt
        ld    b,d               ; remember the fallback
        jr    gve_vt
gve_vt_end:
        ld    a,b
        or    a
        jr    z,gve_none
        pop   hl
        ret
gve_vt_hit:
        ld    a,d
        pop   hl
        ret
gve_none:
        pop   hl
        ld    a,0
        ret

; BC = object id (word): every room-local slot carrying the id's low byte
; with a live status dies (ScummEngine::stopObjectScript).
stop_object_script:
        ld    hl,SLOTS
        ld    b,NUM_SLOTS
sos_loop:
        ld    d,(hl)            ; the slot's id byte
        ld    a,c
        cp    d
        jr    nz,sos_next
        inc   hl
        ld    a,(hl)
        and   WHERE_ROOM
        jr    z,sos_next2       ; not a room-local slot
        ld    (hl),0            ; kill it
        jr    sos_next2
sos_next:
        inc   hl
sos_next2:
        inc   hl
        inc   hl
        inc   hl
        djnz  sos_loop
        ret

; BC = object id, A = verb: runObjectScript - a live room-local slot for the
; same object is reused (the engine keeps it), else a slot is allocated
; (first dead from index 1), pc = OBCD + entry, and the script runs inline
; until its first yield.  Preserves the caller's IX and CURSLOT.
run_object_script:
        push  ix
        push  bc
        push  de
        push  hl
        push  af              ; A = the verb - stored BEFORE the b|c test
        ld    (ros_vb),a      ; below, whose or c overwrites A (the first
        ld    hl,(CURSLOT)    ; build looked the object up as verb 0x9F
        push  hl              ; and silently ran no object script)
        ld    a,b
        or    c
        jp    z,ros_exit
        ld    (ros_obj),bc
        ld    a,(ros_vb)        ; restore the verb: the b|c test above
        call  get_verb_entry    ; overwrote A (the entry byte came out 0)
        or    a
        jp    z,ros_exit
        ld    (ros_entry),a
        ld    (ros_obcd),hl
        ; reuse check: any live room-local slot with the same id byte
        ld    hl,SLOTS
        ld    b,NUM_SLOTS
        ld    a,(ros_obj)       ; the id's low byte
ros_reuse:
        cp    (hl)
        jr    z,ros_rchk
        ld    de,4              ; from the id byte to the next record's id
        add   hl,de
        djnz  ros_reuse
        jr    ros_alloc
ros_rchk:
        inc   hl                ; &status
        ld    a,(hl)
        and   WHERE_ROOM
        jr    nz,ros_rlive      ; room-local: check the status bits
        ld    de,3              ; not room-local: the next record's id
        add   hl,de
        djnz  ros_reuse
        jr    ros_alloc
ros_rlive:
        and   0x7F
 if     RENDER_EN
        call  nz,ros_hi         ; ROS-ID (zak.asm, fsrc): A = 0 when the live
 endif                          ; slot is another object (its id's high byte)
        or    a
        jr    nz,ros_exit       ; a live slot for this object: reuse it
        ld    de,3              ; a dead slot: the next record's id
        add   hl,de
        djnz  ros_reuse
ros_alloc:
        call  alloc_slot        ; HL = &status, A = the slot index,
        jp    c,ros_exit        ; carry set = none free
        ld    (hl),1|WHERE_ROOM ; running, room-local
        ; the engine abuses the slot's freezeResistant flag for verb 250's
        ; background object scripts - such slots survive freezeScripts
        ; (v1ref.run_object_script's is_background)
        ; FREEZE-LEAK (2026-11-28): set for a background script AND cleared
        ; for any other - ScummVM's runScript sets freezeResistant afresh on
        ; every start; the flag only ever set leaked to the slot's next
        ; script (the plane / Lima alien timer, script 97, ran on through a
        ; cutscene that should have frozen it)
        push  hl               ; save &status - the FRFLAGS walk below clobbers
        ; ROS-ID: A = the slot index from alloc_slot (16-bit; the old
        ; `ld a,l / sub / srl` wrapped from slot 64 - SLOTS+0x100)
        ld    e,a
        ld    d,0
        ld    hl,FRFLAGS
        add   hl,de
        ld    a,(ros_bg)
        or    a
        ld    a,(hl)
        res   1,a               ; not background: not freeze-resistant
        jr    z,ros_frset
        or    0x02              ; bit 1 = fr
ros_frset:
 if     RENDER_EN
        call  ros_frhi          ; ROS-ID: + the id's high byte in bits 2-3, stored
 else
        ld    (hl),a
 endif
        pop   hl               ; restore &status for the shared id/pc tail
ros_nofr:
        xor   a
        ld    (ros_bg),a          ; the flag is per-call
        dec   hl
        ld    a,(ros_obj)
        ld    (hl),a            ; the id byte (the object id's low byte)
        inc   hl
        inc   hl                ; &pc_lo
        push  hl
        ld    hl,(ros_obcd)
        ld    a,(ros_entry)
        ld    e,a
        ld    d,0
        add   hl,de             ; pc = OBCD + entry
        push  hl
        pop   ix                ; IX = the object script's pc
        ld    d,h
        ld    e,l
        pop   hl                ; &pc_lo
        ld    (hl),e
        inc   hl
        ld    (hl),d
        dec   hl                ; &status - TWO decs: HL sits on &pc_hi after
        dec   hl                ; the stores; one dec leaves CURSLOT = &pc_lo
        ld    (CURSLOT),hl      ; and every later inst_store writes one byte
                                  ; high (pc_lo into pc_hi, pc_hi into the next
                                  ; record's id) - the [playE] slot-5 fault
        call  ruy_b5            ; NESTED-B5: bank 5 back before the ret
ros_exit:
        pop   hl
        ld    (CURSLOT),hl
 if     RENDER_EN
        call  cur_page_in       ; GATE B step 4: the caller's script page
 endif
        pop   af
        pop   hl
        pop   de
        pop   bc
        pop   ix
        ret

; --- the intro opcode handlers ----------------------------------------------

; 0x43/0xC3 getActorX, 0x23/0xA3 getActorY: result var byte (direct), actor
; (var-or-direct 0x80).  getObjX/getObjY: actors are their own object ids;
; anything outside 1..12 reads 0.
h_getax:
        ld    a,1               ; the record's X offset
        jr    gaxy_go
h_getay:
        ld    a,2               ; the record's Y offset
gaxy_go:
        ld    (gaxy_off),a
        ld    a,(ix+2)
        call  resolve_byte_p1   ; BC = the actor number
        ld    a,c
        call  actor_rec
        jp    c,gaxy_zero
        ld    a,(gaxy_off)
        ld    e,a
        ld    d,0
        add   hl,de
        ld    c,(hl)
        ld    b,0
        jr    gaxy_st
gaxy_zero:
        ld    bc,0
gaxy_st:
        push  bc
        ld    a,(ix+1)          ; the result variable (direct byte)
        call  varaddr
        pop   bc
        ld    (hl),c
        inc   hl
        ld    (hl),b
        ld    de,3
        add   ix,de
        jp    inst_done
gaxy_off:       defb 0

; 0x01/0x21/0x41/0x61 putActor: actor (0x80), x (0x40), y (0x20), all
; var-or-direct bytes.  putActor keeps the actor's own room.
h_putactor:
        ld    a,(ix+1)
        call  resolve_byte_p1
        ld    a,c
        ld    (pt_act),a
        ld    a,(ix+2)
        call  resolve_byte_p2
        ld    a,c
        ld    (pt_x),a
        ld    a,(ix+3)
        call  resolve_byte_p3
        ld    a,c
        ld    (pt_y),a
        ld    a,(pt_act)
        call  actor_rec
        jp    c,pt_done         ; an invalid actor: consume only
        ld    a,(pt_y)
        ld    c,a
        ld    a,(pt_x)
        push  hl
        pop   de                ; DE = the record base
        call  actor_put
pt_done:
        ld    de,4
        add   ix,de
        jp    inst_done
pt_act:         defb 0
pt_x:           defb 0
pt_y:           defb 0
pt_room:        defb 0

; 0x2D/0x6D putActorInRoom: actor (0x80), room (0x40).  Room 0 also moves
; the actor to (0, 0).
h_putroom:
        ld    a,(ix+1)
        call  resolve_byte_p1
        ld    a,c
        ld    (pt_act),a
        ld    a,(ix+2)
        call  resolve_byte_p2
        ld    a,c
        ld    (pt_room),a
        ld    a,(pt_act)
        call  actor_rec
        push  hl
        jr    c,pr_done2        ; OPCODE-PARITY: an invalid actor - nothing,
        ld    a,(pt_room)       ; 3 bytes still (pt_done's 4 desynced)
        ld    (hl),a            ; the actor's room = the new room
 if     RENDER_EN
        call  cap_wa            ; CAPONIAN-WA (zak.asm, fsrc): keeps A / HL
 endif
        or    a
        jr    nz,pr_done2
        ; room 0: putActor(0, 0) as well
        push  hl
        pop   de
        xor   a
        ld    c,a
        call  actor_put
pr_done2:
        pop   hl
        ld    de,3               ; 0x2D is 3 bytes - it is NOT putActor's
        add   ix,de              ; 4-byte stride (the shared epilogue cost
        jp    inst_done          ; one byte per putActorInRoom and desynced
                               ; the whole stream - caught by the opctest)

; 0x1E/0x3E/0x5E walkActorTo: actor (0x80), x (0x40), y (0x20).
; startWalkActor(x, y, -1).
h_walkto:
        ld    a,(ix+1)
        call  resolve_byte_p1
        ld    a,c
        ld    (wka_act),a
        ld    a,(ix+2)
        call  resolve_byte_p2
        ld    a,c
        ld    (wka_x),a
        ld    a,(ix+3)
        call  resolve_byte_p3
        ld    a,c
        ld    (wka_y),a
        ld    a,(wka_act)
        call  actor_rec
        jp    c,wka_done
        push  hl
        pop   de                ; DE = the record base
        ld    a,(de)            ; the actor's room
        ld    hl,CURRENT_ROOM
        cp    (hl)
        jr    z,wka_inroom
        ; not in the current room: the position moves, no walk starts
        ; (destdir is -1, so the facing does not change either)
        inc   de
        ld    a,(wka_x)
        ld    (de),a
        inc   de
        ld    a,(wka_y)
        ld    (de),a
        jr    wka_done
wka_inroom:
        ld    a,0xFF
        ld    (wka_dir),a       ; -1: walkActorTo carries no direction
        call  start_walk        ; startWalkActor(wka_x, wka_y, -1)
wka_done:
        ld    de,4
        add   ix,de
        jp    inst_done
wka_act:        defb 0
wka_x:          defb 0
wka_y:          defb 0
wka_fx:         defb 0
wka_fy:         defb 0
wka_fb:         defb 0
wka_dir:        defb 0xFF       ; start_walk's direction code (0xFF = -1)

; DE = an in-room actor record, wka_x/wka_y = the destination ->
; Actor::startWalkActor(x, y, -1), the in-room branch (adjust_xy, the
; already-there check, dest/destbox/destdir/curbox, MF_NEW_LEG|MF_IN_LEG).
; Moved verbatim out of h_walkto (2026-11-20) so loadRoomWithEgo can call
; it; the already-there exit is `ret z`.  DE preserved.
start_walk:
        ld    a,(wka_y)
        ld    c,a
        ld    a,(wka_x)
        call  adjust_xy         ; DE preserved -> A = fx, C = fy, B = box
        ld    (wka_fx),a
        ld    a,c
        ld    (wka_fy),a
        ld    a,b
        ld    (wka_fb),a
        ; already there - and, with a direction, already facing it
        ; (startWalkActor: x/y equal and (dir == -1 or facing == dir))?
        ld    hl,1
        add   hl,de
        ld    c,(hl)            ; x
        ld    a,(wka_fx)
        cp    c
        jr    nz,wka_go
        ld    hl,2
        add   hl,de
        ld    c,(hl)            ; y
        ld    a,(wka_fy)
        cp    c
        jr    nz,wka_go
        ld    a,(wka_dir)
        inc   a
        ret   z                 ; dir -1: already there
        dec   a
        ld    hl,6
        add   hl,de
        cp    (hl)              ; facing == dir: already there
        ret   z
wka_go:
        ld    hl,8
        add   hl,de
        ld    a,(wka_fx)
        ld    (hl),a            ; dest_x
        inc   hl
        ld    a,(wka_fy)
        ld    (hl),a            ; dest_y
        ld    hl,10
        add   hl,de
        ld    a,(wka_fb)
        ld    (hl),a            ; destbox
        ld    hl,11
        add   hl,de
        ld    a,(wka_dir)
        ld    (hl),a            ; destdir = the walk's direction (0xFF = -1)
        ld    hl,5
        add   hl,de
        ld    a,(hl)            ; walkbox
        ld    hl,12
        add   hl,de
        ld    (hl),a            ; curbox = walkbox
        ld    hl,4
        add   hl,de
        ld    a,(hl)
        and   0xF7              ; clear MF_LAST_LEG
        or    0x03              ; MF_NEW_LEG | MF_IN_LEG
        ld    (hl),a
        ret

; 0x3B waitForActor: actor (var-or-direct 0x80).  While the actor is moving,
; rewind onto the opcode and yield.
h_waitactor:
        ld    a,(ix+1)
        call  resolve_byte_p1   ; BC = the actor number
        ld    a,c
        call  actor_rec
        jp    c,wfa_out         ; an invalid actor: nothing is moving
        ld    de,4
        add   hl,de
        ld    a,(hl)            ; moving
        or    a
        jr    z,wfa_out
        jp    yield_done        ; the pc stays on the opcode
wfa_out:
        ld    de,2
        add   ix,de
        jp    inst_done

; 0x14/0x94 print, 0xD8 printEgo.  0x14: actor (var-or-direct 0x80 - the
; byte is consumed, the message model does not use it), then the string.
; 0xD8 reads VAR_EGO (var 0) directly - no operand byte - then the string.
; The string: bytes until NUL; the high bit marks an inserted space; values
; below 8 are codes (4-7 carry one extra byte).  The string goes to
; actorTalk, and displayDialog prints it segment by segment across passes.
h_print2:
        ld    a,(ix+1)
        call  resolve_byte_p1   ; the actor byte (consumed)
        ld    a,c               ; (ACTOR-DRAW S3b: the talker)
        ld    de,2              ; the string starts after the actor byte
        jr    pr2_go
h_printego:
        ld    a,(VARS)          ; VAR_EGO low - read like the engine's VAR() macro
        ld    de,1              ; the string starts after the opcode
pr2_go:
        ld    (p2_act),a        ; ACTOR-DRAW S3b: the talker, for actor_talk
        push  ix
        pop   hl
        add   hl,de             ; HL = the string's address
        ld    (p2_str),hl
pr2_scan:
        ld    a,(hl)
        inc   hl
        or    a                 ; (carry clear for pr2_end's sbc)
        jr    z,pr2_end
        ld    e,a               ; the raw byte
        and   0x7F
        cp    8
        jr    nc,pr2_scan       ; printable (a pending space costs no bytes)
        ld    a,e
        and   0x7F
        cp    4
        jr    c,pr2_scan        ; codes 1-3: no extra byte
 ifdef  PLAYABLE
        call  pr2_fmt           ; codes 4 / 6: read the variable now (ScummVM:
 endif                          ; decodeParseString, at the print) - TEXT-WETSUIT
        inc   hl                ; codes 4-7: skip the extra byte
        jr    pr2_scan
pr2_end:
        ; the stride = HL (past the terminator) - IX: the operand bytes and
        ; the string (TEXT-FINALLY: was a byte count + p2_off - the room)
        push  ix
        pop   de
        sbc   hl,de             ; carry clear (pr2_scan's or a)
        ex    de,hl             ; DE = the stride
        ; TEXT-FINALLY (2026-12-05): a talker (an actor, 1-12) outside the
        ; current room - ScummVM's actorTalk sets oldact = 0xFF and returns:
        ; no stopTalk, no message, nothing shown
        push  de
        ld    a,(p2_act)
        call  actor_rec         ; HL = the record (+0 = the room); carry = none
        ld    a,(CURRENT_ROOM)  ; _currentRoom (VAR_ROOM is not set in
        jr    c,p2_in           ; every build)
        cp    (hl)
        jr    nz,p2_skip
p2_in:  ; hand the string to actorTalk (displayDialog runs inline), then
        ; advance the pc past the whole instruction
        ld    hl,(p2_str)
        call  actor_talk        ; (TEXT-GAP141: the stride stays stacked -
p2_skip:                        ; display_dialog's obj_name uses DE)
        pop   de
        add   ix,de
        jp    inst_done
p2_act:         defb 0
p2_str:         defw 0

; 0x19/0x39/0x59 doSentence: verb (0x80), objectA word (0x40), objectB word
; (0x20), sub-op byte.  Sub-op 1 executes (verbs 253/250 are special and
; become 253, 254 stops the object's script; verbs 8/9/10 = VAR_ACTIVE_VERB/
; OBJECT1/OBJECT2 for non-special verbs).  Sub-ops 0 and 2 queue/print -
; the sentence script never runs in the verified path, so they consume only.
; 0xFC resets the sentence queue and stops the sentence script; 0xFB resets
; it; both are 2-byte forms (the engine returns before the later operands).
h_dosent:
        ld    a,(ix+1)
        call  resolve_byte_p1   ; BC = the verb
        ld    a,c
        cp    0xFC
        jp    z,dsn_fc
        cp    0xFB
        jp    z,dsn_fb
        ld    (dsn_verb),a
        ; walk the operands; the instruction's size follows the opcode's bits
        push  ix
        pop   hl
        inc   hl                ; past the opcode
        inc   hl                ; past the verb byte -> &objectA
        ld    a,(ix+0)
        and   0x40
        jr    z,dsn_ad
        ld    a,(hl)            ; a variable byte: the RAW variable index
        inc   hl
        call  rb_var            ; BC = objectA
        jr    dsn_adone
dsn_ad:
        ld    e,(hl)
        inc   hl
        ld    d,(hl)
        inc   hl
        push  de
        pop   bc                ; the direct word
dsn_adone:
        ld    (dsn_obja),bc
        ld    a,(ix+0)
        and   0x20
        jr    z,dsn_bd
        ld    a,(hl)
        inc   hl
        call  rb_var
        jr    dsn_bdone
dsn_bd:
        ld    e,(hl)
        inc   hl
        ld    d,(hl)
        inc   hl
        push  de
        pop   bc
dsn_bdone:
        ld    (dsn_objb),bc
        ld    a,(hl)            ; the sub-op byte
        inc   hl
        ld    (dsn_sub),a
        ; the stride = HL - IX
        push  ix
        pop   de
        or    a
        sbc   hl,de
        ld    (dsn_stride),hl
        ; the sub-op semantics
        ld    a,(dsn_sub)
        or    a
        jp    z,dsn_queue        ; sub-op 0: append to the sentence queue
        dec   a
        jp    z,dsn_exec         ; sub-op 1: execute
        dec   a
        jp    nz,dsn_adv         ; other sub-ops: consume only
        ; sub-op 2 (print): vars 26/27/28 = verb/objA/objB (the engine's
        ; _sentenceNum++ then -- : net 0 - WAKE-WALK; display only)
        ld    a,(dsn_verb)
        ld    (VARS+52),a        ; var 26 = the sentence verb
        xor   a
        ld    (VARS+53),a
        ld    bc,(dsn_obja)
        ld    hl,VARS+54
        ld    (hl),c             ; var 27 = sentence objectA
        inc   hl
        ld    (hl),b
        ld    bc,(dsn_objb)
        ld    hl,VARS+56
        ld    (hl),c             ; var 28 = sentence objectB
        inc   hl
        ld    (hl),b
        jp    dsn_adv
dsn_exec:
        ; sub-op 1: execute (_sentenceNum++ then --: net 0 - WAKE-WALK)
        ld    a,(dsn_verb)
        cp    254
        jp    z,dsn_stop
        cp    253
        jr    z,dsn_spec
        cp    250
        jr    z,dsn_spec
        ; non-special: vars 8/9/10 = verb / objectA / objectB
        ld    (VARS+16),a       ; var 8 = VAR_ACTIVE_VERB
        xor   a
        ld    (VARS+17),a
        ld    bc,(dsn_obja)
        ld    hl,VARS+18
        ld    (hl),c            ; var 9 = VAR_ACTIVE_OBJECT1
        inc   hl
        ld    (hl),b
        ld    bc,(dsn_objb)
        ld    hl,VARS+20
        ld    (hl),c            ; var 10 = VAR_ACTIVE_OBJECT2
        inc   hl
        ld    (hl),b
        ld    a,(dsn_verb)
        jr    dsn_run
dsn_spec:
        ld    a,253
dsn_run:
        ; the background flag: verb 250's object scripts survive freezeScripts
        xor   a
        ld    (ros_bg),a
        ld    a,(dsn_verb)
        cp    250
        jr    nz,dsn_run2
        ld    a,1
        ld    (ros_bg),a
        ld    a,253
dsn_run2:
        ld    de,(dsn_stride)   ; past this instruction BEFORE the nested
        add   ix,de             ; run: a doSentence inside the chain (room
        ld    bc,(dsn_obja)     ; 2's ENCD) overwrote the static stride and
        call  run_object_script ; the caller resumed 2 bytes off (PLAYGAME-
 ifdef  PLAYABLE                ; DIV5); run_object_script keeps our IX.
        ld    hl,ivc_b1         ; IBUF-CACHE: a nested inventory script may
        call  snd_b1            ; have replaced the caller's IBUF code;
        call  cur_page_in       ; snd_b1's ROM mapping undid the caller's
 endif                          ; script page (run_object_script's ros_exit)
        jp    inst_done
dsn_stop:
        ld    bc,(dsn_obja)
        call  stop_object_script
        jr    dsn_adv
dsn_queue:
        ; the sentence queues: SENTQ[SENTQC] = [verb, objA(2), objB(2)],
        ; SENTQC++, SENTNUM++ (v1ops.do_sentence sub-op 0; the sentence
        ; script runner pops the LAST entry).  The port's queue holds 8
        ; entries - overflow drops the sentence (documented limitation).
        ld    a,(SENTQC)
        cp    8
        jp    nc,dsn_adv
        ld    e,a
        ld    d,0
        push  de
        pop   hl
        add   hl,hl
        add   hl,de              ; *3
        add   hl,hl              ; *6: the SENTQ entry stride
        ld    bc,SENTQ
        add   hl,bc
        ld    a,(dsn_verb)
        ld    (hl),a
        inc   hl
        ld    bc,(dsn_obja)
        ld    a,c
        ld    (hl),a
        inc   hl
        ld    a,b
        ld    (hl),a
        inc   hl
        ld    bc,(dsn_objb)
        ld    a,c
        ld    (hl),a
        inc   hl
        ld    a,b
        ld    (hl),a
        ld    a,(SENTQC)
        inc   a
        ld    (SENTQC),a
        ld    a,(SENTNUM)
        inc   a
        ld    (SENTNUM),a
        jp    dsn_adv
dsn_adv:
        ld    de,(dsn_stride)
        add   ix,de
        jp    inst_done
dsn_fc:
        xor   a
        ld    (SENTNUM),a
        ld    (SENTQC),a        ; WAKE-WALK: _sentenceNum = 0 empties it
        ld    c,2
        call  script_stop       ; the sentence script
        ld    de,2
        add   ix,de
        jp    inst_done
dsn_fb:
        call  reset_sentence     ; resetSentence KEEPS sentence_num - the
        ld    de,2               ; machine's old SENTNUM=0 zeroing diverged
        add   ix,de              ; from the reference (v1ops.do_sentence)
        jp    inst_done
dsn_verb:       defb 0
dsn_obja:       defw 0
dsn_objb:       defw 0
dsn_sub:        defb 0
dsn_stride:     defw 0


; 0x33/0x73 roomOps: a (0x80), b (0x40), sub-op byte (& 0x1F).  Sub-op 1 =
; room scroll: vars 23/24 = clamp(a*8, 160, room_w - 160).  Sub-op 2 = the
; V1 room colour: rendering only.  Anything else: consume.
h_roomops:
        ld    a,(ix+1)
        call  resolve_byte_p1
        ld    a,c
        ld    (ro_a),a
        ld    a,(ix+2)
        call  resolve_byte_p2
        ld    a,c
        ld    (ro_b),a
        ld    a,(ix+3)
        and   0x1F
        cp    1
        jr    z,ro_scroll
        ld    de,4
        jp    adv_ix
ro_scroll:
        ; CAM-LIMITS (2026-11-25): o2_roomOps sub-op 1 stores a * 8 and b * 8,
        ; each clamped to [160, room width - 160], into VAR_CAMERA_MIN / MAX
        ; (vars 23 / 24).  The old code stored the clamp's DIFFERENCE (a * 8 -
        ; 160): every limit 160 px low - room 11's 264 / 640 became 104 / 480,
        ; the camera stopped 20 cells short of the plane's right end.
        ld    a,(ro_a)
        call  ro_clamp
        ld    (VARS+46),hl      ; var 23 = VAR_CAMERA_MIN_X
        ld    a,(ro_b)
        call  ro_clamp
        ld    (VARS+48),hl      ; var 24 = VAR_CAMERA_MAX_X
        ld    de,4
        jp    adv_ix
; A = cells -> HL = clamp(A * 8, 160, RWID * 8 - 160)
ro_clamp:
        ld    l,a
        ld    h,0
        add   hl,hl
        add   hl,hl
        add   hl,hl             ; v = a * 8
        ld    de,160
        push  hl
        or    a
        sbc   hl,de
        pop   hl
        jr    nc,rc_lo
        ex    de,hl             ; v < 160: 160
rc_lo:  push  hl                ; v
        ld    a,(RWID)
        ld    l,a
        ld    h,0
        add   hl,hl
        add   hl,hl
        add   hl,hl
        ld    de,160
        or    a
        sbc   hl,de             ; lim = width - 160
        pop   de                ; DE = v
        push  hl
        or    a
        sbc   hl,de             ; carry: v > lim
        pop   hl
        ret   c                 ; -> lim
        ex    de,hl             ; -> v
        ret
ro_a:           defb 0
ro_b:           defb 0
ro_v:           defw 0

; 0x1C/0x9C startSound: sound (var-or-direct 0x80).  The sound stays running
; (nothing in the verified window stops one); VAR_MUSIC_TIMER (var 17) is
; zeroed.
h_startsound:
        ld    a,(ix+1)
        call  resolve_byte_p1
        ld    h,0
        ld    l,c
        ld    de,SOUNDS
        add   hl,de
        ld    (hl),1
        xor   a
        ld    (VARS+34),a       ; var 17 low
        ld    (VARS+35),a       ; var 17 high
        ld    de,2
        jp    adv_ix

; 0x7C/0xFC isSoundRunning: result var, sound (var-or-direct 0x80).  A zero
; sound id reports 0.
h_issound:
        ld    a,(ix+2)
        call  resolve_byte_p1
        ld    a,c
        or    a
        jr    z,iss_no
        ld    h,0
        ld    l,c
        ld    de,SOUNDS
        add   hl,de
        ld    a,(hl)
        or    a
        jr    z,iss_no
        ld    c,1
        jr    iss_st
iss_no:
        ld    c,0
iss_st:
        ld    b,0
        ld    a,(ix+1)
        call  varaddr
        ld    (hl),c
        inc   hl
        ld    (hl),b
        ld    de,3
        add   ix,de
        jp    inst_done

; 0xAE waitForMessage: no operands.  While VAR_HAVE_MSG (var 3) is non-zero,
; rewind onto the opcode and yield.
h_waitmsg:
        ld    a,(VARS+6)        ; var 3
        or    a
        jr    z,wm_out
        jp    yield_done        ; the pc stays on the opcode
wm_out:
        ld    de,1
        jp    adv_ix

; 0xA8 notEqualZero: var byte, jump word.  jumpRelative(var == 0): the block
; runs while the variable is non-zero (measured on script 111).
h_nezero:
        ld    a,(ix+1)
        call  rvaddr              ; readVar: vars 14..16 indirect
        ld    c,(hl)
        inc   hl
        ld    b,(hl)
        ld    a,b
        or    c
        jr    z,nez_jmp
        ld    de,4
        jp    adv_ix
nez_jmp:
        ld    e,(ix+2)
        ld    d,(ix+3)
        push  ix
        pop   hl
        ld    bc,4
        add   hl,bc
        add   hl,de
        push  hl
        pop   ix
        jp    inst_done

; 0x40 cutscene: VAR_CURSORSTATE (var 21) = 200, the sentence queue resets,
; the sentence script (2) stops.
h_cutscene:
        ld    hl,0
        ld    (cut_ptr),hl      ; o2_cutscene: cutScenePtr[0] = 0
 ifdef  PLAYABLE
        ld    hl,(VARS+42)      ; F5-ONCE: o2_cutscene keeps VAR_CURSORSTATE
        ld    (CUT_V21),hl      ; (cutSceneData[1]) for endCutscene
 endif
        ld    hl,200
        ld    (VARS+42),hl      ; var 21 = VAR_CURSORSTATE
        xor   a
        ld    (SENTNUM),a       ; sentence_num = 0
        ld    (SENTQC),a        ; WAKE-WALK: the queue IS the count's stack
        ld    c,2
        call  script_stop       ; stop the sentence script
        call  cutscene_f        ; resetSentence + userPut = 0 + the freeze
                                ; (both builds since 2026-11-20,
        ld    de,1              ;  FULLF-DIV10464; the body is in the
        jp    adv_ix            ;  IBANK block - bank 5 on the full cart)

; 0x60 cursorCommand: cmd word (var-or-direct 0x80).  A non-zero low byte
; sets VAR_CURSORSTATE (var 21); the high byte is the engine's
; setUserState: bit 0x02 SET_CURSOR with 0x10 CURSOR_ON -> userPut/cursor
; state 1/1 else 0/0 (checkExecVerbs gates on userPut); bit 0x01 SET_FREEZE
; with 0x08 freezes (the executing slot exempt) else unfreezes
; (v1ops.cursor_command).
h_cursor:
        ld    a,(ix+0)
        and   0x80
        jr    z,cc_dir
        ld    a,(ix+1)          ; a variable byte: the RAW variable index
        call  rb_var            ; BC = cmd
        jr    cc_have
cc_dir:
        ld    e,(ix+1)
        ld    d,(ix+2)
        push  de
        pop   bc
cc_have:
        ld    a,c               ; cmd & 0xFF
        or    a
        jr    z,cc_out
        ld    (VARS+42),a
        xor   a
        ld    (VARS+43),a
cc_out:
        ; the high byte: the engine's setUserState - the harness-only body
        ; lives in the Stage F block (cursor_f); the full cart's verified
        ; paths never set the user-state bits
        call  cursor_f          ; both builds since 2026-11-20 (FULLF-RESTART6)
cc_setstate_done:
        ld    a,(ix+0)
        and   0x80
        ld    e,2               ; the variable form consumes one operand byte
        jr    nz,cc_adv
        ld    e,3               ; the direct form consumes a word
cc_adv:
        ld    d,0
        jp    adv_ix

; 0x6E/0x5C/0x6B/0xEE o2_dummy: no operands, no effect - h_default's static
; length 1 already consumes it, so no handler is needed.

stage_d_end:
stage_d_len     equ   stage_d_end - stage_d_start
