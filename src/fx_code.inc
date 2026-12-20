; SPDX-FileCopyrightText: 2026 asic79
; SPDX-License-Identifier: GPL-3.0-or-later
; fx_code.inc - the getDist / goa_xy / faceActor / putActorAtObject /
; walkActorToActor group, moved VERBATIM out of the fsrc block (2026-11-20
; space steps).  RENDER_EN=1: included at the end of the bank-5 routing block
; (route_src, run at SD_DISP+).  RENDER_EN=0: assembled to XMAIN (0x4000,
; base RAM with the ASIC page hidden), copied there by the boot.

; 0x74/0xF4 getDist: result byte (direct), then TWO var-or-direct words.
; vars[result] = getObjActToObjActDist(o1, o2) = max(|dy|, |dx|); 0xFF when
; either position is unavailable (v1ref.get_obj_act_dist, engine-verified by
; [v1playF]).  A var-form word operand consumes ONE byte, a direct one TWO,
; so the stride is computed from the opcode's own bits.
h_getdist:
        ld    a,(ix+1)            ; the result variable (always direct)
        ld    (gd_res),a
        ld    e,(ix+2)
        ld    d,(ix+3)
        call  resolve_word_p1     ; BC = o1
        ld    (god_a),bc
        ld    a,(ix+0)
        and   0x80                ; o1 var form is one byte, direct is a
        ld    c,3                 ; signed word - o2 at +3 (var) / +4 (direct)
        jr    nz,gd_o2
        ld    c,4
gd_o2:
        ld    b,0
        push  hl
        push  ix
        pop   hl
        add   hl,bc
        ld    e,(hl)
        inc   hl
        ld    d,(hl)
        pop   hl
        call  resolve_word_p2     ; BC = o2
        ld    (god_b),bc
        call  god_dist            ; HL = the distance
        ld    a,(gd_res)
        ld    b,h
        ld    c,l                 ; BC = the distance (varaddr clobbers HL)
        call  varaddr             ; HL = VARS + var*2
        ld    (hl),c              ; store the distance low byte
        inc   hl
        ld    (hl),b              ; store the distance high byte
        ; stride = 4 + (direct? 1) + (direct? 1): var operands are one
        ld    a,(ix+0)           ; byte, direct ones a signed word (two)
        ld    c,4
        and   0x80
        jr    nz,gd_s1
        inc   c
gd_s1:
        ld    a,(ix+0)
        and   0x40
        jr    nz,gd_s2
        inc   c
gd_s2:
        ld    b,0
        push  bc
        pop   de
        jp    adv_ix

; Reads god_a/god_b (set by h_getdist before the call) -> HL = the distance
; (v1ref.get_obj_act_dist).
god_dist:
        ; both actors sharing a room that is neither 0 nor the current one
        ; -> 0 (the engine's short circuit)
        ld    a,(god_a+1)
        or    a
        jr    nz,god_pos1
        ld    a,(god_a)
        cp    13
        jr    nc,god_pos1
        ld    a,(god_b+1)
        or    a
        jr    nz,god_pos1
        ld    a,(god_b)
        cp    13
        jr    nc,god_pos1
        ld    a,(god_a)
        call  actor_rec
        jr    c,god_pos1          ; an invalid actor number: acta is None
        ld    a,(hl)              ; acta's room
        or    a
        jr    z,god_pos1          ; the rule needs a nonzero room
        ld    (god_ra),a
        ld    a,(god_b)
        call  actor_rec
        jr    c,god_pos1
        ld    c,(hl)              ; actb's room
        ld    a,(god_ra)
        cp    c
        jr    nz,god_pos1         ; different rooms: no short circuit
        ld    a,(CURRENT_ROOM)
        cp    c
        jr    z,god_pos1          ; the shared room IS the current one
        ld    hl,0
        ret
god_pos1:
        ld    bc,(god_a)
        call  goa_xy
        jr    c,god_ff
        ld    (gd_ax),hl
        ld    (gd_ay),de
god_pos2:                         ; CLOSEST-ONCE: p0_closest, gd_ax / gd_ay set
        ld    bc,(god_b)
        call  goa_xy
        jr    c,god_ff
        ld    (gd_bx),hl
        ld    (gd_by),de
        ; object.cpp getObjActToObjActDist: adjustXYToBeInBox ONLY when the
        ; first item is an actor and the second is not (ScummVM bug #1320)
        ld    a,(god_b+1)
        or    a
        jr    nz,gd_bobj          ; a nonzero high byte: never an actor
        ld    a,(god_b)
        call  actor_rec           ; carry = b is not a valid actor
        jr    nc,gd_nosnap        ; actb exists: no snap
gd_bobj:
        ld    a,(god_a+1)
        or    a
        jr    nz,gd_nosnap
        ld    a,(god_a)
        call  actor_rec           ; HL = acta's record; carry = no acta
        jr    c,gd_nosnap
        ex    de,hl               ; DE = the record base
        ld    a,(gd_by)
        ld    c,a
        ld    a,(gd_bx)
        call  adjust_xy           ; A = x2, C = y2 snapped into a's box
        ld    l,a
        ld    h,0
        ld    (gd_bx),hl
        ld    l,c
        ld    (gd_by),hl
gd_nosnap:
        ld    hl,(gd_ay)
        ld    de,(gd_by)
        call  abs_hl_de           ; HL = |dy|
        push  hl
        ld    hl,(gd_ax)
        ld    de,(gd_bx)
        call  abs_hl_de           ; HL = |dx|
        pop   de
        jp    max_hl_de
god_ff:
        ld    hl,0xFF
        ret

; BC = object-or-actor id -> carry clear: HL = x, DE = y (16-bit; actor
; positions are the raw bytes zero-extended); carry set: unavailable
; (v1ref.get_object_or_actor_xy).  Owner 15 (OF_OWNER_ROOM) = a room object;
; any other owner is an inventory object only when INVTAB carries it
; (whereIsObject v<=2), else unavailable.
goa_xy:
        ld    a,b                 ; the id's high byte
        or    a
        jr    nz,goa_obj          ; nonzero high byte: never an actor
        ld    a,c
        cp    13
        jr    nc,goa_obj
        call  actor_rec           ; A = the actor number, preserved
        jr    c,goa_bad
        ld    a,(CURRENT_ROOM)
        cp    (hl)                ; rec+0 = the actor's room
        jr    nz,goa_bad
        inc   hl
        ld    e,(hl)              ; rec+1 = x
        ld    d,0
        inc   hl
        ld    a,(hl)              ; rec+2 = y
        push  de
        pop   hl
        ld    e,a
        ld    d,0
        or    a
        ret
goa_obj:
        call  obj_ent             ; HL = &OBJTAB[id] (OBJ-775)
        ld    a,(hl)
        and   0x0F                ; the owner (the low nibble)
        cp    15                  ; OF_OWNER_ROOM (v1/v2): a room object
        jr    z,goa_walk          ; (whereIsObject; 462e8d1 item 1)
        cp    13
        jr    nc,goa_bad          ; the owner is not an actor
        ; the reference's whereIsObject: owner != 0 is INVENTORY only when
        ; the object is in the inventory list - else NOT_FOUND
        push  bc
        call  inv_find            ; carry clear = in the inventory
        pop   bc
        jr    c,goa_bad
        ld    a,(hl)              ; the owner (HL = &OBJTAB[id] again)
        and   0x0F
        cp    13
        jr    nc,goa_bad
        call  actor_rec
        jr    c,goa_bad
        ld    a,(CURRENT_ROOM)
        cp    (hl)
        jr    nz,goa_bad
        inc   hl
        ld    e,(hl)
        ld    d,0
        inc   hl
        ld    a,(hl)
        push  de
        pop   hl
        ld    e,a
        ld    d,0
        or    a
        ret
goa_walk:
        call  obj_live            ; BC = the id -> slot + 1, or 0 = not in
        jr    z,goa_bad           ; this room (both id bytes, OBJ-775)
        dec   a
        ld    h,0
        ld    l,a
        add   hl,hl
        add   hl,hl
        add   hl,hl               ; *8: the OBJXY stride
        ld    de,OBJXY
        add   hl,de
        inc   hl
        inc   hl
        inc   hl
        inc   hl                  ; walk_x at slot+4 (x/y are the OBCD rect)
        ld    e,(hl)
        inc   hl
        ld    d,(hl)              ; DE = walk_x, 16-bit LE
        inc   hl
        ld    c,(hl)
        inc   hl
        ld    b,(hl)              ; BC = walk_y, 16-bit LE
        ; getObjectXYPos v<=2: x = walk_x >> 3, y = walk_y >> 1 - raw units
        ; like an actor (V12_X/Y_SHIFT; walk_x/y are int16: arithmetic)
        sra   d
        rr    e
        sra   d
        rr    e
        sra   d
        rr    e
        sra   b
        rr    c
        push  de
        pop   hl
        push  bc
        pop   de
        or    a
        ret
goa_bad:
        scf
        ret

; HL = |HL - DE| (16-bit)
abs_hl_de:
        or    a
        sbc   hl,de
        ret   nc
        ld    a,h
        cpl
        ld    h,a
        ld    a,l
        cpl
        ld    l,a
        inc   hl
        ret

; HL = max(HL, DE) (16-bit unsigned)
max_hl_de:
        push  hl
        or    a
        sbc   hl,de
        pop   hl
        ret   nc                  ; HL >= DE: HL is the max
        ex    de,hl               ; HL < DE: DE is the max
        ret

god_a:          defw 0                ; getDist's operand a
god_b:          defw 0                ; getDist's operand b
god_ra:         defb 0                ; the both-actors rule's room compare
gd_ax:          defw 0                ; p1.x
gd_ay:          defw 0                ; p1.y
gd_bx:          defw 0                ; p2.x
gd_by:          defw 0                ; p2.y
gd_res:         defb 0                ; the result variable number

; 0x49/0xC9 faceActor: actor (var-or-direct byte, P1), object (var-or-direct
; word, P2).  The v<=2 old-direction turn toward the object: d = 1 if the
; actor's x is left of the target, overwritten with 2/3 when they stand
; within 2 units on x (3 = the actor is BELOW the target, i.e. a.y > y2);
; old_dir_to_new_dir then turnToDirection (v1ops.face_actor, engine-verified
; by [v1playF]).  The reference's width lookup is dead code - the direction
; never reads it - so it is not transcribed.  ignore_turns is always False.
h_face:
        ld    a,(ix+1)
        call  resolve_byte_p1     ; BC = the actor number
        ld    a,c
        ld    (fa_act),a
        ld    e,(ix+2)
        ld    d,(ix+3)
        call  resolve_word_p2     ; BC = the object id (var form reads E)
        call  goa_xy              ; HL = x2, DE = y2
        jp    c,fa_out            ; unavailable: the engine returns
        ld    (fa_x2),hl          ; saved NOW: actor_rec clobbers HL and DE
        ld    (fa_y2),de          ; (until 2026-11-20 x2 was stored after it
                                  ; as the record address - Z80-FACE)
        ld    a,(fa_act)
        call  actor_rec
        jr    c,fa_out            ; an invalid actor: return
        ld    a,(CURRENT_ROOM)
        cp    (hl)                ; rec+0: the actor's room
        jr    nz,fa_out           ; not in the current room: return
        inc   hl
        ld    c,(hl)              ; C = a.x (rec+1)
        inc   hl
        ld    b,(hl)              ; B = a.y (rec+2)
        ld    a,c
        ld    (fa_ax),a
        ld    a,b
        ld    (fa_ay),a
        ; d = 1 if a.x < x2 else 0
        ld    a,(fa_ax)
        ld    e,a
        ld    d,0
        ld    hl,(fa_x2)
        or    a
        sbc   hl,de               ; HL = x2 - a.x
        ld    a,1
        jr    nz,fa_d1
        dec   a                   ; equal: d = 0
fa_d1:
        jr    c,fa_d0             ; borrow: x2 < a.x -> d = 0
        ld    (fa_d),a
        jr    fa_close
fa_d0:
        xor   a
        ld    (fa_d),a
fa_close:
        ; |a.x - x2| < 2 -> d = 3 if a.y > y2 else 2
        ld    a,(fa_ax)
        ld    e,a
        ld    d,0
        ld    hl,(fa_x2)
        call  abs_hl_de           ; HL = |x2 - a.x| (abs_hl_de subtracts
                                  ; itself; a prior sbc gave |x2 - 2*a.x|)
        ld    de,2
        or    a
        sbc   hl,de
        jr    nc,fa_apply         ; 2 or more apart: keep the x-based d
        ld    a,(fa_ay)
        ld    e,a
        ld    d,0
        ld    hl,(fa_y2)
        or    a
        sbc   hl,de               ; HL = y2 - a.y
        ld    a,2
        jr    nc,fa_d2
        ld    a,3                 ; a.y > y2: the actor is below the target
fa_d2:
        ld    (fa_d),a
fa_apply:
        ld    a,(fa_d)
        call  od2n                ; the old-direction index -> the new code
        ld    (fa_d),a            ; keep it: target_facing is the NEW code
        ld    a,(fa_act)
        call  actor_rec
        jr    c,fa_out            ; already validated - belt and braces
        push  hl
        pop   de                  ; DE = the record base
        ld    hl,7
        add   hl,de
        ld    a,(fa_d)
        ld    (hl),a              ; target_facing = d (rec+7)
        ld    hl,4
        add   hl,de
        ld    a,(hl)
        or    0x04
        ld    (hl),a              ; moving |= MF_TURN (rec+4)
fa_out:
        ld    a,(ix+0)            ; stride = 3 + o2's width (1 var / 2 direct)
        ld    c,3
        and   0x40
        jr    nz,fa_s
        inc   c
fa_s:
        ld    b,0
        push  bc
        pop   de
        jp    adv_ix
fa_act:         defb 0
fa_ax:          defb 0
fa_ay:          defb 0
fa_x2:          defw 0
fa_y2:          defw 0
fa_d:           defb 0

; 0x0E/0x4E/0x8E/0xCE putActorAtObject: actor (var-or-direct byte, P1),
; object (var-or-direct word, P2; bit 6 set = a var byte, 3 bytes, else a
; direct word, 4 bytes).  o2_putActorAtObject: whereIsObject != NOT_FOUND ->
; getObjectXYPos (walk_x >> 3, walk_y >> 1) snapped into the actor's box;
; else (30, 60); then putActor(x, y) in the actor's own room
; (v1ops.put_actor_at_object).  An invalid actor: consume only.
h_putatobj:
        ld    a,(ix+1)
        call  resolve_byte_p1     ; BC = the actor number
        ld    a,c
        ld    (fa_act),a
        ld    e,(ix+2)
        ld    d,(ix+3)
        call  resolve_word_p2     ; BC = the object id
        ld    a,(fa_act)
        call  actor_rec
        jr    c,pao_out           ; no such actor: the engine returns
        push  hl                  ; the record base
        ; whereIsObject v<=2: owner 15 -> in the room (OBJLOOK, goa_walk's
        ; own test); any other owner -> only when INVTAB carries it
        call  obj_ent             ; HL = &OBJTAB[id] (OBJ-775)
        ld    a,(hl)
        and   0x0F                ; the owner
        cp    15
        jr    z,pao_walk
        push  bc
        call  inv_find            ; carry = NOT_FOUND (clobbers C)
        pop   bc
        jr    c,pao_dflt
pao_walk:
        call  goa_walk            ; BC = the id -> HL = x, DE = y; carry = not
        jr    c,pao_dflt          ; in _objs (the reference asserts there)
        ld    a,e
        ld    c,a                 ; C = y
        ld    a,l                 ; A = x
        pop   de                  ; DE = the record base
        call  adjust_xy           ; A, C snapped into the actor's box
        jr    pao_put
pao_dflt:
        pop   de                  ; DE = the record base
        ld    a,30
        ld    c,60
pao_put:
        call  actor_put           ; putActor(x, y), own room
pao_out:
        ld    de,4
        bit   6,(ix+0)
        jr    z,pao_adv
        dec   e                   ; the var-object forms: 3 bytes
pao_adv:
        jp    adv_ix

; 0x0D/0x4D/0x8D/0xCD walkActorToActor: actor (var-or-direct byte, P1),
; to-actor (var-or-direct byte, P2), dist (direct byte); always 4 bytes.
; ScummEngine_v5::walkActorToActor, v<=2 (v1ops.walk_actor_to_actor): both
; actors valid and in the current room, else return.  In raw units the x8 /
; x2 getPos scaling cancels: x = to.x + dist when to.x < a.x, else
; to.x - dist; y = to.y.  adjustXYToBeInBox, then startWalkActor(x, y, -1)
; = h_walkto's in-room path (wka_inroom snaps again, as the engine's
; startWalkActor does).  Z80 limit: x is a byte - a result below 0 or above
; 255 (the reference keeps an int) is clamped to 0 / 255.
h_walkact:
        ld    a,(ix+1)
        call  resolve_byte_p1     ; BC = the walker
        ld    a,c
        ld    (wka_act),a
        ld    a,(ix+2)
        call  resolve_byte_p2     ; BC = the to-actor
        ld    a,c
        ld    (wta_to),a
        ld    a,(wka_act)
        call  actor_rec
        jp    c,wka_done          ; an invalid walker: return
        ld    a,(CURRENT_ROOM)
        cp    (hl)
        jp    nz,wka_done         ; not in the current room: return
        push  hl                  ; the walker's record
        ld    a,(wta_to)
        call  actor_rec
        jr    c,wta_out
        ld    a,(CURRENT_ROOM)
        cp    (hl)
        jr    nz,wta_out
        inc   hl
        ld    b,(hl)              ; B = to.x
        inc   hl
        ld    c,(hl)              ; C = to.y
        pop   de                  ; DE = the walker's record
        ld    hl,1
        add   hl,de
        ld    a,(hl)              ; A = a.x
        cp    b                   ; carry: a.x < to.x; zero: equal
        ld    a,(ix+3)            ; A = dist (ld keeps the flags)
        jr    c,wta_sub
        jr    z,wta_sub           ; to.x >= a.x: the else branch
        add   a,b                 ; to.x < a.x: x = to.x + dist
        jr    nc,wta_xy
        ld    a,255               ; clamp (the Z80 limit above)
        jr    wta_xy
wta_sub:
        ld    l,a                 ; L = dist
        ld    a,b
        sub   l                   ; x = to.x - dist
        jr    nc,wta_xy
        xor   a                   ; clamp (the Z80 limit above)
wta_xy:
        call  adjust_xy           ; A = x, C = y, DE = record -> snapped
        ld    (wka_x),a
        ld    a,c
        ld    (wka_y),a
        jp    wka_inroom          ; startWalkActor(x, y, -1); 4-byte stride
wta_out:
        pop   hl
        jp    wka_done
wta_to:         defb 0

; A = live slot -> D = w cells (OBCD+9), E = h pixels (OBCD+13 & 0xF8).
; DRAWOBJ-WH (2026-12-10): the slot is the room directory's index
; (load_objs fills the slots in its order), so the OBCD comes from entry
; `slot` - [count][id(2) off(2) len(2)] at OBJDATA_PTR, off from
; OBJDATA_PTR - not from obj_obcd's scan for the id (0.62 ms a call).
; This is ScummVM's _objs[i].width / height, the slot's own.  BC kept.
do_whs:
        ld    l,a
        add   a,a
        add   a,l
        add   a,a
        add   a,3                 ; 6 * slot + 3 (slot < OBJMAX: <= 207)
        ld    l,a
        ld    h,0
        ld    de,(OBJDATA_PTR)
        add   hl,de               ; &entry.off
        ld    a,(hl)
        inc   hl
        ld    h,(hl)
        ld    l,a
        add   hl,de               ; HL = the OBCD
        ld    de,9
        add   hl,de
        ld    d,(hl)
        inc   hl
        inc   hl
        inc   hl
        inc   hl
        ld    a,(hl)
        and   0xF8                ; (clears carry)
        ld    e,a
        ret

; DRAWOBJ-SCAN (2026-12-10): h_drawobj's scan, one slot whose x low byte
; matches.  HL = &OBJXY[slot], C = the slot: the same x, y (do_xy) and the
; same w / h (do_wh) -> its intrinsic bit (OBJTAB bit 7) cleared.  All
; registers clobbered.
; SAME-WH (2026-12-14): the object's own slot returns at once - it always
; matches (do_xy, do_wh are its own) and do_setbit sets the bit its res 7
; would clear (slot_id(do_slot) = do_obj).
do_same:
        ld    a,(do_slot)
        cp    c
        ret   z
        ld    de,do_xy
        ld    b,4
dsm_c:  ld    a,(de)
        cp    (hl)
        ret   nz
        inc   hl
        inc   de
        djnz  dsm_c
        ld    a,c
        call  do_whs              ; D = w, E = h (BC kept)
        ld    hl,(do_wh)
        or    a
        sbc   hl,de
        ret   nz
        ld    a,c
        call  slot_id             ; BC = its full id (OBJ-775)
        call  obj_ent             ; the same rectangle: state &= ~0x08
        res   7,(hl)
        ret

; 0x16/0x96 getRandomNr: result byte (direct), max (var-or-direct byte, P1);
; always 3 bytes.  The number: rng_next (src/rng.inc, RNG-FAST).  The seed
; is data in this block, so every boot (the copy from ROM) starts it at 1
; like the reference.
h_random:
        ld    a,(ix+2)
        call  resolve_byte_p1     ; C = max
        call  rng_next            ; A = the number
        ld    c,a
        ld    b,0
        ld    a,(ix+1)            ; the result var (always direct)
        call  varaddr
        ld    (hl),c
        inc   hl
        ld    (hl),b
        ld    de,3
        jp    adv_ix
        include "rng.inc"
; GFX-GLITCH step 2b (2026-11-21): BC = an object whose state a script just
; changed.  When it is live in the current room, union its OBCD cell
; rectangle (+7 col, +8 row & 0x7F, +9 wc, +13 height px >> 3) into
; DIRTY_* and ask for a redraw (OBJ_REDRAW).  Handlers only (bank 5
; mapped).  BC, DE, HL preserved; A, F clobbered.
 if     RENDER_EN
 ifdef  PLAYABLE
; DREAM-POS (2026-11-22): on the playable carts the window comes from the
; staged room record (dm_b1, the actor core) - a moved object's CURRENT
; place (the ROM OBCD holds its default one, so a moved object switched
; off stayed on screen: the dream's cross, women, machine)
obj_dirty:
        push  hl
        push  de
        push  bc
        ld    (DM_ID),bc
        ld    a,0xFF
        ld    (DM_X),a            ; no move
        ld    hl,dm_b1
        call  snd_b1
        pop   bc
        pop   de
        pop   hl
        ret
; ROOM-COLOR (2026-11-22): 0x33/0x73 roomOps - sub-op 2 (the V1 room
; colour, ScummVM o2_roomOps: colours 1 and 2 of the room) recolours the
; room's pens (rc_b1, the actor core); the rest is h_roomops
h_ro2:
        ld    a,(ix+3)
        and   0x1F
        cp    2
        jp    nz,h_roomops
        ld    a,(ix+1)
        call  resolve_byte_p1
        ld    a,c
        ld    (RC_1),a
        ld    a,(ix+2)
        call  resolve_byte_p2
        ld    a,c
        ld    (RC_2),a
        ld    a,1
        ld    (RC_ON),a
        ld    hl,rc_b1
        call  snd_b1
        ld    de,4
        jp    adv_ix
 else
obj_dirty:
        push  hl
        push  de
        push  bc
        call  obj_live            ; NZ = in this room
        jr    z,od_out
        call  obj_obcd            ; HL = its OBCD (BC kept); carry = absent
        jr    c,od_out
        ld    de,7
        add   hl,de
        ld    d,(hl)              ; D = col
        inc   hl
        ld    a,(hl)
        and   0x7F
        ld    e,a                 ; E = row
        inc   hl
        ld    a,(hl)
        add   a,d
        ld    c,a                 ; C = col + wc
        inc   hl
        inc   hl
        inc   hl
        inc   hl                  ; OBCD+13
        ld    a,(hl)
        and   0xF8
        rrca
        rrca
        rrca
        add   a,e
        ld    b,a                 ; B = row + hc
        ld    hl,DIRTY2_X0        ; CLOCK-REDRAW (2026-11-21): a later change
        ld    a,(OBJ_REDRAW)      ; of the pass grows the SECOND rectangle -
        or    a                   ; one union of two far-apart objects (the
        jr    nz,od_union         ; fish and the clock) spanned, erased and
        call  od_emptyhl          ; redrew everything between them; the
        call  od_empty            ; first change: both empty, the first
        ld    hl,DIRTY_X0
od_union:
        ld    a,d
        call  od_min              ; X0 = min
        ld    a,c
        call  od_max              ; X1 = max
        ld    a,e
        call  od_min              ; Y0 = min
        ld    a,b
        call  od_max              ; Y1 = max
        ld    a,1
        ld    (OBJ_REDRAW),a
od_out:
        pop   bc
        pop   de
        pop   hl
        ret
 endif
 endif


; 0x07/0x87 setStateIntrinsicOn, 0x47/0xC7 setStateIntrinsicOff: object
; (var-or-direct word, P1: bit 7 = a var byte, 2 bytes; else a direct word,
; 3 bytes).  OBJSTATE[obj low] |= / &= ~ kObjectStateIntrinsic (0x08) -
; bit 6 of the opcode selects Off (o2_setStateIntrinsicOn/Off; the dirty
; rect / draw queue parts are display only; v1ops.set_state_intrinsic_*).
; USE-WITH (2026-11-24): the whole object-state family (ScummVM
; script_v2.cpp setStateCommon / clearStateCommon / ifStateZeroCommon /
; ifStateNotZeroCommon; tools/v1ops.py set_state_family / if_state_family).
; Opcode bits 5-4: the bit (intrinsic 0x80, untouchable 0x20, locked 0x40,
; pickupable 0x10 - OBJTAB's high nibble); bit 6 clear = set / jump while
; set, inverted for the touchable pair (0x17 clears untouchable, 0x1F jumps
; while it is clear); bit 7 = the object is a variable; bit 3 = the test
; (0x?F: + a jump word).  Before, 0x27/0x37/0x67/0x77/0x97/0xA7/0xB7/0xD7/
; 0xE7/0xF7 and 0x1F/0x3F/0x7F/0x9F/0xBF/0xDF did nothing and 0x5F jumped
; while clear - a script making the power cord pickupable was lost.
h_stfam:
        rrca
        rrca
        rrca
        rrca
        and   3
        ld    e,a
        ld    d,0
        ld    hl,stf_tab
        add   hl,de
        ld    a,(hl)
        ld    (ifi_m),a
        ld    a,e
        cp    1                   ; the touchable pair: the sense inverted
        ld    a,(ix+0)
        jr    nz,stf_1
        xor   0x40
stf_1:
        and   0x40
        ld    (stf_x),a           ; 0 = set / jump while set
        ld    e,(ix+1)
        ld    d,(ix+2)
        call  resolve_word_p1     ; BC = the object id
        call  obj_ent             ; HL = &OBJTAB[id] (OBJ-775)
        bit   3,(ix+0)
        jr    nz,stf_if
        ld    a,(ifi_m)
        ld    e,a
        ld    a,(stf_x)
        or    a
        ld    a,(hl)
        jr    nz,stf_clr
        or    e
        jr    stf_put
stf_clr:
        ld    d,a
        ld    a,e
        cpl
        and   d
stf_put:
        ld    (hl),a
 if     RENDER_EN
        ld    a,e
        cp    0x80                ; the intrinsic bit: the object's drawing
        call  z,obj_dirty         ; changes (GFX-GLITCH step 2)
 endif
        ld    de,3
        bit   7,(ix+0)
        jr    z,stf_a
        dec   e                   ; the var forms: 2 bytes
stf_a:
        jp    adv_ix
stf_if:
        ld    a,(ifi_m)
        and   (hl)
        jr    z,stf_c
        ld    a,1
stf_c:
        ld    b,a                 ; B = 1: the bit is set
        ld    a,(stf_x)
        or    a
        jr    z,ifi_on            ; jump while set: B as it is
        ld    a,b
        xor   1
        ld    b,a
        jr    ifi_on
stf_tab:        defb 0x80, 0x20, 0x40, 0x10
stf_x:          defb 0

; 0x0F/0x8F ifStateIntrinsicOn (ifStateNotZeroCommon: the jump is taken
; while the bit is SET), 0x4F/0xCF ifStateIntrinsicOff (ifStateZeroCommon:
; taken while it is CLEAR).  Object (P1 as above), then a signed jump word
; relative to the next instruction: 5 bytes direct, 4 bytes var form
; (v1ops.if_not_state / if_state with bit 8).
; 0x2F/0xAF ifStateLocked (2026-11-20) shares it with mask 4: the engine's
; o2_ifStateLocked is ifStateNotZeroCommon(kObjectStateLocked) - the jump is
; taken while the bit is SET, the "On" path (bit 6 of 0x2F/0xAF is clear)
; - v1ops.if_state_locked_on.  (The length table had 0x2F as 1 byte.)
; (h_iflk / h_ifint were here: h_stfam sets ifi_m and B, then ifi_on)
ifi_on:                           ; B = 1: take the jump
        push  ix
        pop   hl
        ld    de,5
        bit   7,(ix+0)
        jr    z,ifi_len
        dec   e                   ; the var forms: 4 bytes
ifi_len:
        add   hl,de               ; HL = the next instruction
        ld    a,b
        or    a
        jr    z,ifi_go
        dec   hl
        ld    d,(hl)
        dec   hl
        ld    e,(hl)              ; DE = the signed offset (the last word)
        inc   hl
        inc   hl
        add   hl,de
ifi_go:
        push  hl
        pop   ix
        jp    inst_done
ifi_m:          defb 0

; 0x54/0xD4 setObjectName: object (var-or-direct word, P1: bit 7 = a var
; byte), then a NUL-terminated name.  The name is display-only and the
; reference consumes it (v1ops.set_object_name); so does this.  (The length
; table had it as 1 byte and ran the name's bytes as opcodes.)
h_setoname:
        ld    de,3
        bit   7,(ix+0)
        jr    z,son_s
        dec   e                   ; a var object: one byte
son_s:  add   ix,de               ; IX = the name's first byte
son_l:  ld    a,(ix+0)
        inc   ix
        or    a
        jr    nz,son_l            ; past the NUL
 if     RENDER_EN
        ld    a,(RD_DIRTY)        ; REDRAW-ON-CHANGE: a shown name may have
        or    5                   ; changed (the sentence / inventory)
        ld    (RD_DIRTY),a
 endif
        jp    inst_done

; loadRoomWithEgo, part 1 (called by h_loadego, main block): object
; (var-or-direct word, P1: bit 7 = a var byte), room (var-or-direct byte,
; P2), then signed bytes x, y; 6 bytes direct / 5 with a var object.
; putActor(ego, 0, 0, room) - the room byte first, then actor_put (own room)
; like h_putroom; _egoPositioned is never read, so it is not kept.
; Out: IX = the next instruction, ld_room = the room.
le_pre:
        ld    e,(ix+1)
        ld    d,(ix+2)
        call  resolve_word_p1     ; BC = the object id
        ld    (le_obj),bc
        push  ix
        pop   hl
        ld    de,3
        bit   7,(ix+0)
        jr    z,lep_r
        dec   e                   ; a var object: one byte
lep_r:  add   hl,de               ; HL = the room operand
        ld    a,(hl)
        call  resolve_byte_p2     ; C = the room (HL preserved)
        ld    a,c
        ld    (le_room),a
        ld    (ld_room),a         ; startScene(a->_room): the same room
        inc   hl
        ld    a,(hl)
        ld    (le_x),a            ; signed
        inc   hl
        ld    a,(hl)
        ld    (le_y),a            ; signed
        inc   hl
        push  hl
        pop   ix                  ; the next instruction
        ld    a,(VARS)            ; VAR_EGO (var 0)
        call  actor_rec
        ret   c                   ; no such ego: nothing to put
        ld    a,(le_room)
        ld    (hl),a              ; the ego's room = the new room
        push  hl
        pop   de
        xor   a
        ld    c,a
        jp    actor_put           ; putActor(0, 0) in that room

; loadRoomWithEgo, part 2 (after startScene, bank 5 paged): the ego at the
; object's getObjectXYPos (walk_x >> 3, walk_y >> 1 - goa_walk) snapped
; into its box, facing oldDirToNewDir(actordir & 3) + 180 (OBCD +13 & 7,
; v1ref.parse_room; the record keeps facing / 90), resetSentence, then
; startWalkActor(x, y, -1) when both are >= 0.  The reference asserts the
; object is in the new room; absent here, the ego just stays put.
le_post:
        ld    a,(VARS)
        call  actor_rec
        ret   c
        push  hl                  ; the ego's record
        ld    bc,(le_obj)
        call  obj_obcd            ; HL = the OBCD; carry = absent
        jr    c,lpo_out
        ld    de,13
        add   hl,de
        ld    a,(hl)
        and   3                   ; actordir & 3: the old-direction index
        call  od2n                ; -> the new code (0-3 = 0/90/180/270)
        add   a,2                 ; + 180
        and   3
        ld    (le_dir),a
        ld    bc,(le_obj)         ; BC = the id (OBJ-775: both bytes)
        call  goa_walk            ; HL = x, DE = y (raw); carry = not here
        jr    c,lpo_out
        ld    a,e
        ld    c,a                 ; C = y
        ld    a,l                 ; A = x
        pop   de                  ; DE = the ego's record
        push  de
        call  adjust_xy           ; snapped into the ego's box
        call  actor_put           ; putActor(x2, y2, _currentRoom)
        ld    hl,6
        add   hl,de
        ld    a,(le_dir)
        ld    (hl),a              ; setDirection(dir + 180): facing
        call  reset_sentence
        ld    a,(le_x)
        bit   7,a
        jr    nz,lpo_out          ; x < 0: no walk
        ld    (wka_x),a
        ld    a,(le_y)
        bit   7,a
        jr    nz,lpo_out          ; y < 0: no walk
        ld    (wka_y),a
        ld    a,0xFF
        ld    (wka_dir),a         ; -1
        pop   de
        jp    start_walk          ; startWalkActor(x, y, -1)
lpo_out:
        pop   hl
        ret
le_obj:         defw 0
le_room:        defb 0
le_x:           defb 0
le_y:           defb 0
le_dir:         defb 0

; 0x58 beginOverride (ScummEngine::beginOverride, v1ops.begin_override):
; record the override point - the jumpRelative that follows (IX+1) - and the
; executing script's number, then skip that jump (4 bytes in all).
; abortCutscene (ESC) resumes the script at the recorded jump, which then
; skips to the cutscene's end handler.
h_override:
        push  ix
        pop   hl
        inc   hl                  ; the jump instruction after the opcode
        ld    (cut_ptr),hl
        ld    hl,(CURSLOT)        ; &status
        dec   hl                  ; &id: the script number
        ld    a,(hl)
        ld    (cut_scr),a
        ld    de,4
        jp    adv_ix

; 0xC0 endCutscene (v1ops.end_cutscene): the override state clears,
; VAR_OVERRIDE (var 5) = 0, every slot unfreezes, userPut / the cursor
; state = 1.  (The engine also restores VAR_CURSORSTATE from the state the
; cutscene saved; the reference does not model it - followed here.)
h_endcut:
        ld    hl,0
        ld    (cut_ptr),hl
        ld    (VARS+10),hl        ; var 5 = VAR_OVERRIDE = 0
        xor   a
        ld    (cut_scr),a
 if     RENDER_EN
        call  ust_end             ; USERSTATE: the same, then the interface
 else                             ; the cutscene hid is restored (cam block)
        call  unfreeze_scripts
        ld    a,1
        ld    (USERPUT),a
        ld    (CURST),a
 endif
 ifdef  PLAYABLE
        ld    hl,(CUT_V21)        ; F5-ONCE: VAR_CURSORSTATE as the cutscene
        ld    (VARS+42),hl        ; found it (o2_endCutscene) - script 4's F5
        ; CUTSCENE-RETURN (2026-11-23): ScummVM's o2_endCutscene (Zak) ends
        ; with actorFollowCamera(VAR_EGO) - the ego's room is started when
        ; the cutscene took place elsewhere (the kitchen cutscene left the
        ; game in its room).  h_follow's tail, stride 2 from opcode - 1.
        dec   ix
        ld    a,(VARS)            ; VAR_EGO
        jp    h_follow_a
 else
        ld    de,1
        jp    adv_ix
 endif

; ScummEngine::abortCutscene (ESC with var 40 set; v1ref.abort_cutscene):
; when an override point is recorded, the first live slot running the
; recorded script resumes there - running, unfrozen (status = where bit |
; 1, FRFLAGS bit 0 clear) - then VAR_OVERRIDE = 1 and the point clears.
; Called from process_input (bank 5 paged in under RENDER_EN=1).
; Destroys A, B, C, D, E, H, L.
cut_abort:
        ld    hl,(cut_ptr)
        ld    a,h
        or    l
        ret   z                   ; no override recorded
        ld    a,(cut_scr)
        ld    c,a
        ld    hl,SLOTS
        ld    b,0                 ; B = the slot index
ca_loop:
        ld    a,(hl)              ; the record's id
        cp    c
        jr    nz,ca_next
        inc   hl
        ld    a,(hl)              ; the status
        dec   hl
        and   0x3F                ; running / paused (not dead)
        jr    z,ca_next
        inc   hl
        ld    a,(hl)
        and   0x80                ; keep the where bit
        or    1                   ; running, and the frozen bit 6 clears
        ld    (hl),a
        inc   hl
        ld    de,(cut_ptr)
        ld    (hl),e              ; pc = the override point
        inc   hl
        ld    (hl),d
        ld    hl,FRFLAGS
        ld    e,b
        ld    d,0
        add   hl,de
        ld    a,(hl)
        and   0xFE                ; FRFLAGS bit 0 (frozen) clears
        ld    (hl),a
        jr    ca_done
ca_next:
        inc   hl
        inc   hl
        inc   hl
        inc   hl                  ; the next 4-byte record
        inc   b
        ld    a,b
        cp    NUM_SLOTS
        jr    nz,ca_loop
ca_done:
        ld    hl,1
        ld    (VARS+10),hl        ; var 5 = VAR_OVERRIDE = 1
        ld    hl,0
        ld    (cut_ptr),hl
        ret
cut_ptr:        defw 0             ; the override point (0 = none)
cut_scr:        defb 0             ; the script that recorded it

; 0xC6 decrement (o5_decrement, v1ops.decrement): var byte, var -= 1 (16-bit,
; wraps) - the mirror of h_incr.  2 bytes.
h_decr:
        ld    a,(ix+1)
        call  varaddr
        ld    c,(hl)
        inc   hl
        ld    b,(hl)
        dec   bc
        ld    (hl),b
        dec   hl
        ld    (hl),c
        ld    de,2
        jp    adv_ix

; 0x03/0x83 getActorRoom (o5_getActorRoom, v1ops.get_actor_room): result
; byte (direct), actor (var-or-direct byte, P1).  vars[result] = the
; actor's room (record +0), 0 for an invalid actor.  3 bytes.
h_actroom:
        ld    a,(ix+2)
        call  resolve_byte_p1     ; C = the actor
        ld    a,c
        call  actor_rec           ; HL = &record; carry = invalid
        ld    c,0
        jr    c,gar_st
        ld    c,(hl)              ; rec+0 = the room
gar_st: ld    b,0
        ld    a,(ix+1)
        call  varaddr
        ld    (hl),c
        inc   hl
        ld    (hl),b
        ld    de,3
        jp    adv_ix

 if     !RENDER_EN
; The harness's variable-read record (2026-11-20, the value-aware replays):
; two trace entries, 0x8000 | var then the value.  Harness pcs lie in the
; bundle window 0x0000-0x3FFF, so bit 15 marks the record unambiguously;
; tools/compare_play.py attaches it to the preceding dispatch and checks it
; against the engine trace's readvar lines.  A = the var, BC = the value;
; preserves all registers.
trace_var:
        push  de
        ld    e,a
        ld    d,0x80
        call  trace_de
        ld    e,c
        ld    d,b
        call  trace_de
        pop   de
        ret
 endif

; 0x3C/0xBC stopSound (o5_stopSound, v1ops.stop_sound): sound (var-or-direct
; byte, P1) -> SOUNDS[id] = 0, so isSoundRunning reports it stopped.  2 bytes.
h_stopsound:
        ld    a,(ix+1)
        call  resolve_byte_p1
        ld    h,0
        ld    l,c
        ld    de,SOUNDS
        add   hl,de
        ld    (hl),0
        ld    de,2
        jp    adv_ix

; 0x36/0x76/0xB6/0xF6 walkActorToObject (o2_walkActorToObject,
; v1ops.walk_actor_to_object): actor (var-or-direct byte, P1), object
; (var-or-direct word, P2: bit 6 = a var byte, 3 bytes; else 4).  When the
; object is found (goa_xy: a room object here, or a carried one whose owner
; is here) the actor walks to its getObjectXYPos, with the object's
; direction oldDirToNewDir(OBCD+13 & 3) as destdir when the object is in
; the room (else -1).  startWalkActor: an actor outside the current room
; just moves there (and turns, with a direction).
h_walkobj:
        ld    a,(ix+1)
        call  resolve_byte_p1     ; C = the actor
        ld    a,c
        ld    (wao_act),a
        ld    e,(ix+2)
        ld    d,(ix+3)
        call  resolve_word_p2     ; BC = the object
        ld    (wao_obj),bc
        call  goa_xy              ; HL = x, DE = y; carry = not found
        jr    c,wao_out
        ld    a,l
        ld    (wka_x),a
        ld    a,e
        ld    (wka_y),a
        ld    bc,(wao_obj)
        call  obj_obcd            ; HL = the OBCD; carry = not in the room
        ld    a,0xFF
        jr    c,wao_dir
        ld    de,13
        add   hl,de
        ld    a,(hl)
        and   3                   ; actordir & 3
        call  od2n                ; -> the direction code
wao_dir:
        ld    (wka_dir),a
        ld    a,(wao_act)
        call  actor_rec
        jr    c,wao_out
        push  hl
        pop   de                  ; DE = the record
        ld    a,(CURRENT_ROOM)
        ld    b,a
        ld    a,(de)              ; the actor's room
        cp    b
        jr    nz,wao_away
        call  start_walk
        jr    wao_out
wao_away:                         ; not in the current room: x/y, + turn
        inc   de
        ld    a,(wka_x)
        ld    (de),a
        inc   de
        ld    a,(wka_y)
        ld    (de),a
        ld    a,(wka_dir)
        cp    0xFF
        jr    z,wao_out
        ld    hl,4
        add   hl,de               ; rec+2 + 4 = rec+6: facing
        ld    (hl),a
wao_out:
        ld    de,4
        bit   6,(ix+0)
        jr    z,wao_adv
        dec   e                   ; a var object: 3 bytes
wao_adv:
        jp    adv_ix
wao_act:        defb 0
wao_obj:        defw 0

; the signed 32-bit arithmetic for the cross-box walk (WALK-MULTIBOX gate 1,
; 2026-11-20; unit-tested on its own by tools/test_math32.py - [math32])
        include "math32.inc"

; ===================== WALK-MULTIBOX gate 2 (2026-11-20) =====================
; The cross-box walk step - v1model.walk_actor's branch for a leg that ends
; with walkbox != destbox (sd_code.inc's wk_cross jumps here; it used to
; stop loudly with 0xEC).  DE = the actor record base on entry.
;   next = getNextBox(walkbox, destbox); next < 0 -> MF_LAST_LEG, return;
;   a locked next box (unless player-only and not the player) -> MF_LAST_LEG
;   and destdir = -1; curbox = next; t = getClosestPtOnBox(next, x, y);
;   found = getClosestPtOnBox(walkbox, t); calc_movement_factor(found).
walk_cross:
        ld    (wc_rec),de
        ld    hl,5
        add   hl,de
        ld    a,(hl)              ; walkbox
        ld    hl,10
        add   hl,de
        ld    c,(hl)              ; destbox
        call  gnb                 ; A = next (bit 7 set = negative)
        ld    de,(wc_rec)
        bit   7,a
        jr    z,wc_have
        ld    hl,4                ; no route: this is the last leg
        add   hl,de
        ld    a,(hl)
        or    0x08                ; MF_LAST_LEG
        ld    (hl),a
        ret
wc_have:
        ld    (wc_next),a
        ld    c,a
        call  box_flags_a         ; A = the next box's flags (clobbers DE, HL)
        ld    de,(wc_rec)
        ld    (wc_fl),a
        and   0x40                ; kBoxLocked
        jr    z,wc_unl
        ld    a,(wc_fl)
        and   0x20                ; kBoxPlayerOnly
        jr    z,wc_lock           ; locked, not player-only: locked
        call  is_player           ; A != 0: the player (clobbers C, HL)
        ld    de,(wc_rec)
        or    a
        jr    z,wc_unl            ; player-only and not the player: open
wc_lock:
        ld    hl,4
        add   hl,de
        ld    a,(hl)
        or    0x08                ; MF_LAST_LEG
        ld    (hl),a
        ld    hl,11
        add   hl,de
        ld    (hl),0xFF           ; destdir = -1
wc_unl:
        ld    a,(wc_next)
        ld    hl,12
        add   hl,de
        ld    (hl),a              ; curbox = next
        ld    hl,1
        add   hl,de
        ld    a,(hl)              ; x
        inc   hl
        ld    b,(hl)              ; y
        ld    l,a
        ld    h,0
        ld    e,b
        ld    d,0                 ; HL = x, DE = y
        ld    a,(wc_next)
        ld    c,a
        call  gcpb                ; HL = tx, DE = ty: closest on the next box
        push  hl
        push  de
        ld    de,(wc_rec)
        ld    hl,5
        add   hl,de
        ld    c,(hl)              ; walkbox
        pop   de
        pop   hl
        call  gcpb                ; HL = fx, DE = fy: back onto the walkbox
        ld    a,l
        ld    (cmc_nx),a          ; found
        ld    a,e
        ld    (cmc_ny),a
        ld    de,(wc_rec)
        ld    hl,1
        add   hl,de
        ld    a,(hl)
        ld    (cmc_px),a
        inc   hl
        ld    a,(hl)
        ld    (cmc_py),a
        jp    wk_calc_f           ; calc_movement_factor(found), DE = record
wc_rec:         defw 0
wc_next:        defb 0
wc_fl:          defb 0

; getNextBox (v1ref.get_next_box, v<=2): A = src, C = dst -> A = the next box
; (a SIGNED byte; 0xFF = -1).  The matrix follows the box records:
; M = BOXDATA_PTR + 2 + 8 * num; the entry is M[num + M[src] + dst], an
; index past num * (num + 1) reads 0xFF.
gnb:
        cp    c
        ret   z                   ; src == dst -> dst
        ld    b,a                 ; B = src
        ld    a,c
        inc   a
        jr    nz,gnb1
        dec   a                   ; dst invalid (0xFF) -> -1
        ret
gnb1:
        ld    a,b
        inc   a
        jr    nz,gnb2
        ld    a,c                 ; src invalid -> dst
        ret
gnb2:
        ld    a,(NBCOUNT)
        ld    (gnb_n),a
        ld    e,a
        ld    a,b
        cp    e
        jr    nc,gnb_neg          ; src >= num
        ld    a,c
        cp    e
        jr    nc,gnb_neg          ; dst >= num
        ld    l,e
        ld    h,0
        add   hl,hl
        add   hl,hl
        add   hl,hl
        inc   hl
        inc   hl
        ld    de,(BOXDATA_PTR)
        add   hl,de
        ld    (gnb_m),hl          ; M
        ld    e,b
        ld    d,0
        add   hl,de
        ld    a,(hl)              ; M[src]
        ld    l,a
        ld    h,0
        ld    a,(gnb_n)
        ld    e,a
        add   hl,de
        ld    e,c
        add   hl,de               ; HL = idx = num + M[src] + dst
        ld    (gnb_i),hl
        ld    a,(gnb_n)
        ld    l,a
        ld    h,0
        ld    e,a
        ld    d,0
        inc   de
        call  m32_mul             ; HL = num * (num + 1) (the matrix size)
        ex    de,hl
        ld    hl,(gnb_i)
        or    a
        sbc   hl,de
        jr    nc,gnb_neg          ; idx past the matrix -> 0xFF
        ld    hl,(gnb_i)
        ld    de,(gnb_m)
        add   hl,de
        ld    a,(hl)
        ret
gnb_neg:
        ld    a,0xFF
        ret
gnb_n:          defb 0
gnb_m:          defw 0
gnb_i:          defw 0

; getClosestPtOnBox (v1model.get_closest_pt_on_box): C = box, HL = x,
; DE = y -> HL = cx, DE = cy: closestPtOnLine on the four edges
; (ul-ur, ur-lr, lr-ll, ll-ul), the smallest squared distance (32-bit,
; strictly smaller wins; the start is 0xFFFFFF and (x, y)).
gcpb:
        ld    (cb_x),hl
        ld    (cb_y),de
        ld    (cb_rx),hl
        ld    (cb_ry),de
        ld    hl,0xFFFF
        ld    (cb_best),hl
        ld    hl,0x00FF
        ld    (cb_best+2),hl
        call  bfa_rec             ; HL = &[uy ly ulx urx llx lrx]
        ld    de,cb_uy
        ld    bc,6
        ldir
        ld    a,(cb_ulx)
        ld    b,a
        ld    a,(cb_uy)
        ld    c,a
        ld    a,(cb_urx)
        ld    d,a
        ld    a,(cb_uy)
        ld    e,a
        call  cb_edge             ; (ulx, uy) - (urx, uy)
        ld    a,(cb_urx)
        ld    b,a
        ld    a,(cb_uy)
        ld    c,a
        ld    a,(cb_lrx)
        ld    d,a
        ld    a,(cb_ly)
        ld    e,a
        call  cb_edge             ; (urx, uy) - (lrx, ly)
        ld    a,(cb_lrx)
        ld    b,a
        ld    a,(cb_ly)
        ld    c,a
        ld    a,(cb_llx)
        ld    d,a
        ld    a,(cb_ly)
        ld    e,a
        call  cb_edge             ; (lrx, ly) - (llx, ly)
        ld    a,(cb_llx)
        ld    b,a
        ld    a,(cb_ly)
        ld    c,a
        ld    a,(cb_ulx)
        ld    d,a
        ld    a,(cb_uy)
        ld    e,a
        call  cb_edge             ; (llx, ly) - (ulx, uy)
        ld    hl,(cb_rx)
        ld    de,(cb_ry)
        ret
; one edge: B = sx, C = sy, D = ex, E = ey (unsigned bytes)
cb_edge:
        ld    l,b
        ld    h,0
        ld    (cl_sx),hl
        ld    l,c
        ld    (cl_sy),hl
        ld    l,d
        ld    (cl_ex),hl
        ld    l,e
        ld    (cl_ey),hl
        ld    hl,(cb_x)
        ld    (cl_px),hl
        ld    hl,(cb_y)
        ld    (cl_py),hl
        call  clp                 ; cl_rx, cl_ry
        ld    hl,(cb_x)
        ld    de,(cl_rx)
        or    a
        sbc   hl,de
        ld    d,h
        ld    e,l
        call  m32_mul             ; dx * dx
        ld    (cb_t),hl
        ld    (cb_t+2),de
        ld    hl,(cb_y)
        ld    de,(cl_ry)
        or    a
        sbc   hl,de
        ld    d,h
        ld    e,l
        call  m32_mul             ; dy * dy
        ld    bc,(cb_t)
        add   hl,bc
        ex    de,hl
        ld    bc,(cb_t+2)
        adc   hl,bc
        ex    de,hl               ; DE:HL = d
        ld    (cb_d),hl
        ld    (cb_d+2),de
        ld    hl,(cb_best+2)
        or    a
        sbc   hl,de               ; best_hi - d_hi
        ret   c                   ; d larger
        jr    nz,cb_take          ; d smaller
        ld    hl,(cb_best)
        ld    de,(cb_d)
        or    a
        sbc   hl,de               ; best_lo - d_lo
        ret   c
        ret   z                   ; a tie keeps the earlier edge
cb_take:
        ld    hl,(cb_d)
        ld    (cb_best),hl
        ld    hl,(cb_d+2)
        ld    (cb_best+2),hl
        ld    hl,(cl_rx)
        ld    (cb_rx),hl
        ld    hl,(cl_ry)
        ld    (cb_ry),hl
        ret
cb_x:           defw 0
cb_y:           defw 0
cb_rx:          defw 0
cb_ry:          defw 0
cb_best:        defs 4
cb_d:           defs 4
cb_t:           defs 4
cb_uy:          defb 0              ; the six coordinate bytes, record order
cb_ly:          defb 0
cb_ulx:         defb 0
cb_urx:         defb 0
cb_llx:         defb 0
cb_lrx:         defb 0

; closestPtOnLine (boxes.cpp; v1model.closest_pt_on_line, transcribed): the
; segment (cl_sx, cl_sy)-(cl_ex, cl_ey), the point (cl_px, cl_py) -> (cl_rx,
; cl_ry); all signed 16-bit, products through m32_mul, C-truncating
; divisions through m32_div (the sums stay in 16 bits for coordinates
; <= 255; the products need 32).
clp:
        ld    hl,(cl_ex)
        ld    de,(cl_sx)
        or    a
        sbc   hl,de
        ld    (cl_lx),hl          ; lxdiff
        ld    hl,(cl_ey)
        ld    de,(cl_sy)
        or    a
        sbc   hl,de
        ld    (cl_ly),hl          ; lydiff
        ld    hl,(cl_lx)
        ld    a,h
        or    l
        jr    nz,clp_nv
        ld    hl,(cl_sx)          ; vertical: (sx, py)
        ld    (cl_rx),hl
        ld    hl,(cl_py)
        ld    (cl_ry),hl
        jp    clp_clamp
clp_nv:
        ld    hl,(cl_ly)
        ld    a,h
        or    l
        jr    nz,clp_gen
        ld    hl,(cl_px)          ; horizontal: (px, sy)
        ld    (cl_rx),hl
        ld    hl,(cl_sy)
        ld    (cl_ry),hl
        jp    clp_clamp
clp_gen:
        ld    hl,(cl_lx)
        ld    d,h
        ld    e,l
        call  m32_mul
        ld    (cl_d),hl           ; lx * lx (fits 16 bits)
        ld    hl,(cl_ly)
        ld    d,h
        ld    e,l
        call  m32_mul
        ld    de,(cl_d)
        add   hl,de
        ld    (cl_d),hl           ; dist = lx^2 + ly^2
        ld    hl,(cl_lx)
        call  abs16
        push  hl
        ld    hl,(cl_ly)
        call  abs16
        ex    de,hl               ; DE = |ly|
        pop   hl                  ; HL = |lx|
        or    a
        sbc   hl,de
        jr    z,clp_y             ; |lx| == |ly|: the else branch
        jr    c,clp_y             ; |lx| < |ly|
        ; |lx| > |ly|: a = sx*ly/lx, b = px*lx/ly, c = (a+b-sy+py)*ly*lx/dist
        ld    hl,(cl_sx)
        ld    de,(cl_ly)
        ld    bc,(cl_lx)
        call  muldiv
        ld    (cl_a),hl
        ld    hl,(cl_px)
        ld    de,(cl_lx)
        ld    bc,(cl_ly)
        call  muldiv
        ld    de,(cl_a)
        add   hl,de               ; a + b
        ld    de,(cl_sy)
        or    a
        sbc   hl,de
        ld    de,(cl_py)
        add   hl,de               ; a + b - sy + py
        call  clp_c               ; HL = c
        ld    (cl_rx),hl          ; rx = c
        ld    de,(cl_ly)
        ld    bc,(cl_lx)
        call  muldiv              ; c * ly / lx
        ld    de,(cl_a)
        or    a
        sbc   hl,de
        ld    de,(cl_sy)
        add   hl,de
        ld    (cl_ry),hl          ; ry = c*ly/lx - a + sy
        jr    clp_clamp
clp_y:  ; a = sy*lx/ly, b = py*ly/lx, c = (a+b-sx+px)*ly*lx/dist
        ld    hl,(cl_sy)
        ld    de,(cl_lx)
        ld    bc,(cl_ly)
        call  muldiv
        ld    (cl_a),hl
        ld    hl,(cl_py)
        ld    de,(cl_ly)
        ld    bc,(cl_lx)
        call  muldiv
        ld    de,(cl_a)
        add   hl,de
        ld    de,(cl_sx)
        or    a
        sbc   hl,de
        ld    de,(cl_px)
        add   hl,de               ; a + b - sx + px
        call  clp_c
        ld    (cl_ry),hl          ; ry = c
        ld    de,(cl_lx)
        ld    bc,(cl_ly)
        call  muldiv              ; c * lx / ly
        ld    de,(cl_a)
        or    a
        sbc   hl,de
        ld    de,(cl_sx)
        add   hl,de
        ld    (cl_rx),hl          ; rx = c*lx/ly - a + sx
clp_clamp:
        ; clamp to the segment's ends (the engine's own end tests)
        ld    hl,(cl_ly)
        call  abs16
        push  hl
        ld    hl,(cl_lx)
        call  abs16
        ex    de,hl               ; DE = |lx|
        pop   hl                  ; HL = |ly|
        or    a
        sbc   hl,de
        jr    nc,clp_cy           ; |ly| >= |lx|: clamp on y
        ld    hl,(cl_lx)
        bit   7,h
        jr    nz,clp_xn
        ld    hl,(cl_rx)          ; lx > 0: rx < sx -> s; rx > ex -> e
        ld    de,(cl_sx)
        call  slt
        jr    c,clp_s
        ld    hl,(cl_ex)
        ld    de,(cl_rx)
        call  slt
        jr    c,clp_e
        ret
clp_xn:
        ld    hl,(cl_sx)          ; lx < 0: rx > sx -> s; rx < ex -> e
        ld    de,(cl_rx)
        call  slt
        jr    c,clp_s
        ld    hl,(cl_rx)
        ld    de,(cl_ex)
        call  slt
        jr    c,clp_e
        ret
clp_cy:
        ld    hl,(cl_ly)
        bit   7,h
        jr    nz,clp_yn
        ld    a,h
        or    l
        jr    z,clp_yn            ; ly == 0 is not > 0
        ld    hl,(cl_ry)          ; ly > 0: ry < sy -> s; ry > ey -> e
        ld    de,(cl_sy)
        call  slt
        jr    c,clp_s
        ld    hl,(cl_ey)
        ld    de,(cl_ry)
        call  slt
        jr    c,clp_e
        ret
clp_yn:
        ld    hl,(cl_sy)          ; ly <= 0: ry > sy -> s; ry < ey -> e
        ld    de,(cl_ry)
        call  slt
        jr    c,clp_s
        ld    hl,(cl_ry)
        ld    de,(cl_ey)
        call  slt
        jr    c,clp_e
        ret
clp_s:
        ld    hl,(cl_sx)
        ld    (cl_rx),hl
        ld    hl,(cl_sy)
        ld    (cl_ry),hl
        ret
clp_e:
        ld    hl,(cl_ex)
        ld    (cl_rx),hl
        ld    hl,(cl_ey)
        ld    (cl_ry),hl
        ret
; HL = the sum -> HL = c = (sum * (ly * lx)) / dist (|ly * lx| <= 63 * 255)
clp_c:
        push  hl
        ld    hl,(cl_ly)
        ld    de,(cl_lx)
        call  m32_mul             ; HL = ly * lx (fits 16 bits)
        ex    de,hl
        pop   hl
        call  m32_mul             ; DE:HL = sum * ly * lx
        ld    bc,(cl_d)
        jp    m32_div             ; HL = c (the quotient's low word)
; HL = tdiv(HL * DE, BC) - the quotient's low word (fits 16 bits here)
muldiv:
        push  bc
        call  m32_mul             ; destroys A, BC
        pop   bc
        jp    m32_div
; HL = |HL|
abs16:
        bit   7,h
        ret   z
        jp    m32_neghl
; carry = HL < DE (signed 16); HL, DE preserved; destroys A
slt:
        push  hl
        ld    a,h
        xor   d
        jp    m,slt_d             ; different signs
        or    a
        sbc   hl,de
        pop   hl
        ret
slt_d:
        pop   hl
        ld    a,h
        rla                       ; carry = HL negative (then HL < DE)
        ret
cl_sx:          defw 0
cl_sy:          defw 0
cl_ex:          defw 0
cl_ey:          defw 0
cl_px:          defw 0
cl_py:          defw 0
cl_lx:          defw 0
cl_ly:          defw 0
cl_a:           defw 0
cl_d:           defw 0
cl_rx:          defw 0
cl_ry:          defw 0

; The per-actor LEG target (v1model.calc_movement_factor's self.next): a
; cross-box leg ends at the crossing point, not at the walk's dest, so
; actor_walk_step (sd_code.inc) steps toward and ends the leg at this point
; (it compared with rec+8/+9 = dest - right only for one-box walks).
; WALK-MULTIBOX gate 2, 2026-11-20.
; DE = the actor record -> HL = &aws_next[actor].x; A, BC, DE preserved.
nxp:
        push  af
        ld    hl,23
        add   hl,de
        ld    a,(hl)              ; the actor's number (0..12)
        add   a,a
        ld    l,a
        ld    h,0
        push  de
        ld    de,aws_next
        add   hl,de
        pop   de
        pop   af
        ret
; DE = the actor record -> HL = &aws_next[actor].y; A, BC, DE preserved.
nyp:
        call  nxp
        inc   hl
        ret
; DE = the actor record: aws_next[actor] = (cmc_nx, cmc_ny) - the leg
; calc_movement_factor starts.  DE preserved; destroys A, HL.
setnxt:
        call  nxp
        ld    a,(cmc_nx)
        ld    (hl),a
        inc   hl
        ld    a,(cmc_ny)
        ld    (hl),a
        ret
aws_next:       defs 26

; ---- moved verbatim from src/zak.asm's main block (2026-11-20 main-block
; space step): setBitVar 0x1B/0x5B/0x9B/0xDB, getBitVar 0x31/0xB1 and their
; bitmask helper - reached only by dispatch (bank 5 / XMAIN mapped).
; in A = bit index 0..15; out DE = 1 << index.  HL is preserved, BC is not.
bitmask:
        push  hl
        ld    b,a                 ; B = the bit index (0..15)
        ld    hl,1                ; 1 << index - the old body loaded the
                                  ; INDEX here and returned index << index
                                  ; (HYPOTHESES 2026-11-20, setBitVar)
        inc   b
        dec   b
        jr    z,bm_done
bm_shift:
        add   hl,hl
        dec   b
        jr    nz,bm_shift
bm_done:
        ex    de,hl
        pop   hl
        ret

; --- 0x1B setBitVar: base word, offset, on or off
h_setbit:
        ld    e,(ix+1)
        ld    d,(ix+2)
        ld    a,(ix+3)
        call  resolve_byte_p1
        push  de
        pop   hl
        add   hl,bc
        ld    a,l
        and   0x0F
        call  bitmask
        srl   h
        rr    l
        srl   h
        rr    l
        srl   h
        rr    l
        srl   h
        rr    l
        ld    a,l
        call  varaddr
        ld    a,(ix+4)
        call  resolve_byte_p2
        ld    a,b
        or    c
        jr    z,sb_clear
        ld    a,(hl)
        or    e
        ld    (hl),a
        inc   hl
        ld    a,(hl)
        or    d
        ld    (hl),a
        jr    sb_done
sb_clear:
        ld    a,e
        cpl
        ld    e,a
        ld    a,d
        cpl
        ld    d,a
        ld    a,(hl)
        and   e
        ld    (hl),a
        inc   hl
        ld    a,(hl)
        and   d
        ld    (hl),a
sb_done:
        ld    de,5
        add   ix,de
        jp    inst_done

; --- 0x31 getBitVar: result, base word, offset
h_getbit:
        ld    e,(ix+2)
        ld    d,(ix+3)
        ld    a,(ix+4)
        call  resolve_byte_p1
        push  de
        pop   hl
        add   hl,bc
        ld    a,l
        and   0x0F
        call  bitmask
        srl   h
        rr    l
        srl   h
        rr    l
        srl   h
        rr    l
        srl   h
        rr    l
        ld    a,l
        call  varaddr
        ld    c,(hl)
        inc   hl
        ld    b,(hl)
        ld    a,c
        and   e
        ld    c,a
        ld    a,b
        and   d
        or    c
        ld    c,0
        jr    z,gb_store
        ld    c,1
gb_store:
        ld    a,(ix+1)
        call  varaddr
        ld    (hl),c
        inc   hl
        ld    (hl),0
        ld    de,5
        add   ix,de
        jp    inst_done

; --- 0x51/0x11 animateActor: actor (var-or-direct 0x80), anim (var-or-
; direct 0x40 - the 0x51 form's anim operand is a VARIABLE byte, measured;
; 0x11's is direct).  Actor::animateActor for version <= 2: chore =
; 0x3F - (anim >> 2) + 2; chore 2 stops the walk, 3 sets the direction
; immediately, 4 starts a turn, anything else is a costume animation
; (rendering only).  Invalid actor numbers return.  One routine for both
; builds since 2026-11-20 (FULLE-DIV642: the full cart's consume-only
; version left the facing unset, so its walks turned first).
h_animate:
        ld    a,(ix+1)
        call  resolve_byte_p1
        ld    a,c
        ld    (an_act),a
        ld    a,(ix+2)
        call  resolve_byte_p2
        ld    a,c
        ld    (an_anim),a
        ld    a,(an_act)
        call  actor_rec
        jr    c,an_done
        push  hl
        pop   de                ; DE = the record base
        ld    a,(an_anim)
        and   0x03
        ld    (an_dir),a        ; the old-direction index
        ld    a,(an_anim)
        srl   a
        srl   a                 ; anim >> 2
        ld    c,a
        ld    a,0x41            ; 0x3F + 2 - the chore base
        sub   c                 ; chore
        cp    2
        jr    z,an_stop
        cp    3
        jr    z,an_setdir
        cp    4
        jr    z,an_turn
        call  ev_chore          ; a costume animation: ACTOR-DRAW S3b's
        jr    an_done           ; event (C = anim >> 2, the frame)
an_stop:
        ld    c,1               ; ACTOR-DRAW S3b: the stand frame (event)
        call  ev_chore
        ld    hl,4
        add   hl,de
        ld    (hl),0            ; stop_actor_moving
        jr    an_done
an_setdir:
        ld    hl,4
        add   hl,de
        ld    a,(hl)
        and   0xFB              ; moving &= ~MF_TURN
        ld    (hl),a
        ld    a,(an_dir)
        call  od2n
        ld    hl,6
        add   hl,de
        cp    (hl)              ; set_direction: facing == dir -> done
        jr    z,an_done
        ld    (hl),a            ; facing = the new direction
        jr    an_done
an_turn:
        ; turn_to_direction: ignore_turns is always false and d is a real dir
        ld    a,(an_dir)
        call  od2n
        ld    hl,7
        add   hl,de
        ld    (hl),a            ; target_facing
        ld    hl,4
        add   hl,de
        ld    a,(hl)
        or    0x04              ; MF_TURN
        ld    (hl),a
an_done:
        ld    de,3
        add   ix,de
        jp    inst_done
an_act:         defb 0
an_anim:        defb 0
an_dir:         defb 0

; --- 0x13/0x53/0x93/0xD3 actorOps: actor (var-or-direct 0x80), arg
; (var-or-direct 0x40), sub-opcode byte.  Sub-opcodes: 1 = actor sound,
; 2 = palette (V1: rendering only), 3 = actor name (unmodelled - the
; reference raises Stop, so the slot dies loudly here), 4 = costume, 5 =
; talk colour (actor 0 sets the default talk colour instead).  One routine
; for both builds since 2026-11-20 (FULLF-DIV10202: the full cart's
; sub-op-4-only version never skipped sub-op 3's name string).
h_actorops:
        ld    a,(ix+1)
        call  resolve_byte_p1
        ld    a,c
        ld    (ao_act),a
        ld    a,(ix+2)
        call  resolve_byte_p2
        ld    a,c
        ld    (ao_arg),a
        ld    a,(ix+3)              ; sub-opcode
        cp    1
        jr    z,ao_sound
        cp    2
        jr    z,ao_col              ; palette: the slot's (ACTOR-DRAW S3b)
        cp    3
        jr    z,ao_name             ; setActorName: consume the name
        cp    4
        jr    z,ao_costume
        cp    5
        jr    z,ao_talk
ao_bad:                             ; an unknown sub-opcode
        ld    a,0xEA
        ld    (DONE_FLAG),a
        jp    stop_current
ao_col:                             ; ACTOR-DRAW S3b: the actor's colour
        ld    bc,(ao_act)           ; C = actor, B = the EGA colour
        call  ev_col
ao_done:
        ld    de,4
        add   ix,de
        jp    inst_done
ao_name:
        ; setActorName (actorOps sub-op 3): the NUL-terminated name follows
        ; the sub-op byte; consume it and stride 4 + len + 1.  The reference
        ; stores the name on the actor but NOTHING in the verified window
        ; reads it (v1ops.actor_ops's own note) - the dispatch stream, the
        ; comparison, is identical stored or not, so the machine consumes
        ; without storing.  An invalid actor consumes too (the reference's
        ; 'if a is not None').
        push  ix
        pop   hl
        ld    de,4
        add   hl,de               ; HL = the first name byte
        ld    bc,0
        xor   a
aon_scan:
        cp    (hl)                ; A = 0: NUL?
        jr    z,aon_end
        inc   hl
        inc   bc
        jr    aon_scan
aon_end:
        inc   bc                  ; past the NUL: BC = name len + 1
        push  ix
        pop   hl
        add   hl,bc
        ld    de,4
        add   hl,de               ; pc + 4 + len + 1
        push  hl
        pop   ix
        jp    inst_done
ao_sound:
        ld    a,(ao_act)
        call  actor_rec
        jr    c,ao_done             ; an invalid actor: consume only
        ld    bc,21
        add   hl,bc
        ld    a,(ao_arg)
        ld    (hl),a                ; rec.sound = arg
        jr    ao_done
ao_costume:
        ; setActorCostume: a visible actor is hidden and re-shown, which
        ; re-snaps it to the box and stops the walk
        ld    a,(ao_act)
        call  actor_rec
        jr    c,ao_done
        push  hl
        pop   de                    ; DE = the record base
        ld    hl,3
        add   hl,de
        ld    a,(hl)
        ld    (ao_was),a
        or    a
        jr    z,ao_cw
        call  actor_hide
ao_cw:
        push  de                    ; LIMA-ZAK-GONE: keep the record base
        ld    a,(ao_arg)            ; (DE was left = the actor number, so
        ld    c,a                   ; the re-show ran on "record" 0x0001)
        ld    a,(ao_act)
        ld    e,a
        ld    d,0
        ld    hl,COSTUMES
        add   hl,de
        ld    (hl),c                ; COSTUMES[actor] = arg
        pop   de                    ; DE = the record base again
        ld    a,(ao_was)
        or    a
        call  nz,actor_show
        jr    ao_done
ao_talk:
        ld    a,(ao_act)
        or    a
        jr    z,ao_str0             ; actor 0: the default talk colour
        call  actor_rec
        jr    c,ao_done
        ld    bc,22
        add   hl,bc
        ld    a,(ao_arg)
        ld    (hl),a                ; rec.talk_color = arg
        jp    ao_done               ; jp: ao_name's insertion pushed the
ao_str0:                            ; short jumps out of range
        ld    a,(ao_arg)
        ld    (STR0COL),a
        jp    ao_done
ao_act:         defb 0
ao_arg:         defb 0
ao_was:         defb 0
 ifdef  PLAYABLE
; P0-GATE (2026-11-25; OPCODE-AUDIT): an opcode the RAM chains skip may be
; handled in cart page 0 (src/p0ops.inc - the RAM code blocks are full).
; The instruction's bytes are copied first (page 0 hides a global script's
; page), page 0 is mapped through rm_set (RMR2_LIVE follows - an interrupt
; puts back what is in force), p0_disp runs; HL = 0: not handled (back to
; h_default's length skip), else the address to go on at with the script
; page back: a RAM handler (an alias, IX intact) or inst_done.
pgate:  push  ix
        pop   hl
        ld    de,GATE_OP
        ld    bc,8
        ldir
        ld    a,(RMR2_LIVE)
        push  af
        and   0xF8                ; cart page 0, the same slot / ASIC bits
        call  rm_set
        call  p0_disp
        pop   af
        call  rm_set              ; the script page back (HL kept)
        ld    a,h
        or    l
        ret   z
        pop   af                  ; (h_default's return)
        jp    (hl)
 endif
