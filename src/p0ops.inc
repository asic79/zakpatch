; SPDX-FileCopyrightText: 2026 asic79
; SPDX-License-Identifier: GPL-3.0-or-later
; P0-GATE (2026-11-25, OPCODE-AUDIT): opcodes handled in cart PAGE 0, reached
; from h_default through pgate (src/fx_code.inc) - the RAM code blocks are
; full.  Runs with page 0 mapped at 0x0000 (a global script's page hidden:
; the operands come from GATE_OP, the instruction's first 8 bytes), RAM
; config 5 (bank 5 at 0x4000: ACTORS, CURRENT_ROOM, god_dist), IX = the
; instruction.  p0_disp: HL = 0 not handled; else where to go on with the
; script page back - a RAM handler (an alias for a variable form; IX intact)
; or inst_done (a page-0 handler moved IX past the instruction).
p0_disp:
        push  bc
        ld    a,(GATE_OP)
        ld    c,a
        ld    hl,p0_tab
p0_l:   ld    a,(hl)
        or    a
        jr    z,p0_none
        inc   hl
        ld    e,(hl)
        inc   hl
        ld    d,(hl)
        inc   hl
        cp    c
        jr    nz,p0_l
        ex    de,hl               ; HL = the target
        ld    a,h
        cp    0x40
        jr    nc,p0_x             ; >= 0x4000: a RAM handler (the alias)
        call  p0_call             ; a page-0 handler: HL = inst_done
        jr    p0_x
p0_none:
        ld    hl,0
p0_x:   pop   bc
        ret
p0_call:
        jp    (hl)

; [opcode, handler]; 0 ends (0x00 never reaches h_default)
p0_tab: defb  0x66
        defw  p0_closest          ; getClosestObjActor (o5_getClosestObjActor)
        defb  0xE6
        defw  p0_closest
        defb  0x7B
        defw  p0_walkbox          ; getActorWalkBox (o2_getActorWalkBox)
        defb  0xFB
        defw  p0_walkbox
        defb  0xF8
        defw  h_gt                ; isGreater, the value a variable (cmp_common)
        defb  0x09                ; OPCODE-AUDIT 2026-11-27: faceActor with a
        defw  h_face              ; constant object (27 uses in the scripts) and
        defb  0x89                ; the actor a variable (16) - h_face reads every
        defw  h_face              ; form from the opcode's bits; only 0x49 / 0xC9
                                  ; were dispatched
        defb  0x15                ; actorFromPos (ACTOR-FROM-POS): x 0x80,
        defw  p0_afp              ; y 0x40 - script 4 (the click) asks it
        defb  0x55                ; when no object is under the pointer
        defw  p0_afp
        defb  0x95
        defw  p0_afp
        defb  0xD5
        defw  p0_afp
        defb  0x0B                ; setObjPreposition (OBJ-PREP): 0x0B a
        defw  p0_setprep          ; constant object, 0x8B a variable (0x4B /
        defb  0x4B                ; 0xCB the same forms: bit 6 is unused)
        defw  p0_setprep
        defb  0x8B
        defw  p0_setprep
        defb  0xCB
        defw  p0_setprep
        defb  0x3D                ; setActorElevation (ELEVATION)
        defw  p0_setelev
        defb  0x7D
        defw  p0_setelev
        defb  0xBD
        defw  p0_setelev
        defb  0xFD
        defw  p0_setelev
        defb  0x06                ; getActorElevation
        defw  p0_getelev
        defb  0x86
        defw  p0_getelev
        defb  0x35                ; findObject, the x / y forms h_findobj reads
        defw  h_findobj           ; from the opcode's bits (only 0xF5 routed)
        defb  0x75
        defw  h_findobj
        defb  0xB5
        defw  h_findobj
        defb  0xE0                ; cursorCommand, the command a variable
        defw  h_cursor            ; (h_cursor reads bit 7)
        defb  0x63                ; getActorFacing
        defw  p0_getface
        defb  0xE3
        defw  p0_getface
        defb  0x56                ; getActorMoving
        defw  p0_getmove
        defb  0xD6
        defw  p0_getmove
        defb  0

; A = an operand byte, B = its param bit (0x80 / 0x40 / 0x20) -> HL = the
; value: getVarOrDirectByte (a var read through rvaddr: vars 14-16 indirect)
p0_byte:
        ld    l,a
        ld    h,0
        ld    a,(GATE_OP)
        and   b
        ret   z
        ld    a,l
        call  rvaddr
        ld    a,(hl)
        inc   hl
        ld    h,(hl)
        ld    l,a
        ret

; A = the result var, HL = the value (varaddr: a direct write)
p0_store:
        ex    de,hl
        call  varaddr
        ld    (hl),e
        inc   hl
        ld    (hl),d
        ret

; 0x66 / 0xE6 getClosestObjActor (o5_getClosestObjActor): result byte, the
; actor / object word (0x80: a var byte).  obj runs from VAR_ACTOR_RANGE_MAX
; (20) down to _MIN (19) - v2's map (ScummEngine_v2::setupScummVars), read
; raw (VAR()); the closest by
; getObjActToObjActDist (god_dist, getDist's own), 0xFF when none is under
; 255.  4 bytes, 3 with a var.
p0_closest:
        ld    a,(GATE_OP)
        bit   7,a
        ld    hl,(GATE_OP+2)      ; the direct word
        jr    z,pc_a
        ld    a,(GATE_OP+2)
        ld    b,0x80
        call  p0_byte
pc_a:   ld    (god_a),hl
        ld    a,0xFF
        ld    (P0_TMP),a          ; the closest
        ld    (P0_TMP+1),a        ; its distance
        ; CLOSEST-ONCE (2026-12-10): an object's position cannot change in
        ; the loop - goa_xy(a) once, then god_pos2 (god_dist after its own
        ; goa_xy(a); the short circuit before it needs an actor a).  An
        ; unavailable a: every distance 0xFF, none beats 0xFF - no loop.
        ld    hl,god_dist
        ld    a,(god_a+1)
        or    a
        jr    nz,pc_obj
        ld    a,(god_a)
        cp    13
        jr    c,pc_go             ; an actor: god_dist as before
pc_obj: ld    bc,(god_a)
        call  goa_xy
        jr    c,pc_e
        ld    (gd_ax),hl
        ld    (gd_ay),de
        ld    hl,god_pos2
pc_go:  ld    (P0_TMP+2),hl       ; the loop's entry
        ld    hl,(VARS+2*20)      ; VAR_ACTOR_RANGE_MAX (v2: 20)
pc_l:   ld    (god_b),hl
        push  hl
        call  pc_dist             ; HL = the distance
        ld    a,h
        or    a
        jr    nz,pc_n             ; >= 256: never the closest
        ld    a,(P0_TMP+1)
        cp    l                   ; dist < closest: A > L
        jr    c,pc_n
        jr    z,pc_n
        ld    a,l
        ld    (P0_TMP+1),a
        pop   hl
        push  hl
        ld    a,l
        ld    (P0_TMP),a
pc_n:   pop   hl
        ld    a,h                 ; --obj >= VAR_ACTOR_RANGE_MIN
        or    l
        jr    z,pc_e              ; (0: the next would be negative)
        dec   hl
        ld    de,(VARS+2*19)      ; VAR_ACTOR_RANGE_MIN (v2: 19)
        push  hl
        or    a
        sbc   hl,de
        pop   hl
        jr    nc,pc_l
pc_e:   ld    a,(P0_TMP)
        ld    l,a
        ld    h,0
        ld    a,(GATE_OP+1)
        call  p0_store
        ld    de,4
        ld    a,(GATE_OP)
        bit   7,a
        jr    z,pc_s
        dec   e
pc_s:   add   ix,de
        ld    hl,inst_done
        ret
pc_dist:
        ld    hl,(P0_TMP+2)
        jp    (hl)

; ELEVATION (2026-11-27): 0x3D / 0x7D / 0xBD / 0xFD setActorElevation
; (o2_setActorElevation): actor byte (0x80), signed elevation byte (0x40) ->
; ELEV[actor]; the actor core draws the actor that much higher (ScummVM
; Actor_v2::prepareDrawActorCostume: _pos.y - _elevation).  Used for display
; in rooms 1, 10, 15, 16, 31, 38, 40, 41, 43, 44 (tools/v1scan.py) - the
; cart only consumed it.  3 bytes.
p0_setelev:
        ld    a,(GATE_OP+1)
        ld    b,0x80
        call  p0_byte             ; HL = the actor
        ld    a,l
        cp    13
        jr    nc,pse_s
        push  hl
        ld    a,(GATE_OP+2)
        ld    b,0x40
        call  p0_byte             ; L = the elevation
        pop   de
        ld    a,e
        add   a,ELEV & 0xFF
        ld    e,a
        ld    d,ELEV >> 8
        ld    a,l
        ld    (de),a
pse_s:  ld    de,3
        add   ix,de
        ld    hl,inst_done
        ret

; ACTOR-FROM-POS (2026-11-27): 0x15 / 0x55 / 0x95 / 0xD5 actorFromPos
; (o2_actorFromPos -> getActorFromPos, v1/v2 Zak): result byte, x byte
; (0x80; a strip: x * 8 px), y byte (0x40; v1 units).  The first actor i
; = 1..12, not VAR_EGO, in this room, whose drawn picture's strips hold x
; (ScummVM's usage bits: markRectAsDirty marks left / 8 .. right / 8 of
; the costume's rectangle) and with pos.y - 40 <= y <= pos.y (v1 units;
; a top below 0 becomes 1 - "really like this in the original code"); 0
; for none.  The picture: the actor core's last-drawn record (AC_LAST,
; base block 1 - read in config 0): left = x * 8 - 2 * anchor (+16 facing
; 270, FACE-270), right = left + 2 * width (pen units = 2 px).  The
; class check (untouchable) never fires in v1 (no class data).  4 bytes;
; GATE_OP+4..7 is scratch (the instruction is 4 bytes).
p0_afp:
        ld    a,(GATE_OP+2)
        ld    b,0x80
        call  p0_byte
        ld    a,l
        ld    (GATE_OP+5),a       ; the strip
        ld    a,(GATE_OP+3)
        ld    b,0x40
        call  p0_byte
        ld    a,l
        ld    (GATE_OP+6),a       ; y
        push  iy
        ld    c,1
afp_l:  ld    a,(VARS)            ; VAR_EGO: never the ego (v1 / v2)
        cp    c
        jp    z,afp_n
        ld    a,c
        call  actor_rec           ; HL = its record (bank 5)
        ld    a,(CURRENT_ROOM)
        cp    (hl)
        jp    nz,afp_n
        inc   hl
        inc   hl
        ld    a,(GATE_OP+6)       ; y <= pos.y
        cp    (hl)
        jr    z,afp_y
        jp    nc,afp_n
afp_y:  ld    d,(hl)
        ld    e,1                 ; the top: pos.y - 40, below 0 -> 1
        ld    a,d
        sub   40
        jr    c,afp_t
        ld    e,a
afp_t:  ld    a,(GATE_OP+6)
        cp    e
        jp    c,afp_n
        ld    de,4
        add   hl,de               ; +6: the facing code
        ld    a,(hl)
        ld    (GATE_OP+7),a
        ld    a,(CFG_LIVE)
        ld    (GATE_OP+4),a       ; the config in force (5), back after
        ld    a,0xC0              ; the last-drawn record, block 1
        call  cfg_set
        ld    a,c
        dec   a
        ld    l,a
        add   a,a
        add   a,l                 ; * 3
        add   a,a
        add   a,a                 ; * 12 (AL_SZ)
        ld    l,a
        ld    h,0
        ld    de,AC_LAST
        add   hl,de
        push  hl
        pop   iy                  ; (IY saved above)
        ld    a,(iy+AL_VALID)
        or    a
        jr    z,afp_b5
        ld    l,(iy+AL_X)
        ld    h,0
        add   hl,hl
        add   hl,hl
        add   hl,hl               ; x * 8
        ld    e,(iy+AL_AX)
        ld    d,0
        or    a
        sbc   hl,de
        sbc   hl,de               ; - 2 * anchor
        ld    a,(GATE_OP+7)
        cp    3
        jr    nz,afp_f
        ld    de,16               ; facing 270: 16 px right
        add   hl,de
afp_f:  ld    e,(iy+AL_W)
        ld    d,0
        ex    de,hl
        add   hl,hl
        add   hl,de               ; HL = right, DE = left
        call  afp_s8              ; A = right / 8
        ld    b,a
        ex    de,hl
        bit   7,h
        jr    z,afp_lp
        ld    hl,0                ; a left past the room's start: 0
afp_lp: call  afp_s8              ; A = left / 8
        ld    l,a
        ld    a,(GATE_OP+4)
        call  cfg_set
        ld    a,(GATE_OP+5)
        cp    l                   ; strip >= left / 8
        jr    c,afp_n
        ld    e,a
        ld    a,b
        cp    e                   ; right / 8 >= strip
        jr    c,afp_n
        ld    a,c                 ; found
        jr    afp_r
afp_b5: ld    a,(GATE_OP+4)
        call  cfg_set
afp_n:  inc   c
        ld    a,c
        cp    13
        jp    c,afp_l
        xor   a
afp_r:  pop   iy
        ld    l,a
        ld    h,0
        ld    a,(GATE_OP+1)
        call  p0_store
        ld    de,4                ; 4 bytes (p0_res3's are 3)
        add   ix,de
        ld    hl,inst_done
        ret
afp_s8: ld    a,l                 ; HL (>= 0) / 8 -> A
        srl   h
        rra
        srl   h
        rra
        srl   h
        rra
        ret

; OBJ-PREP (2026-11-27): 0x0B / 0x4B / 0x8B / 0xCB setObjPreposition
; (o2_setObjPreposition): object (word, a variable when bit 7), a byte ->
; when the object is found (in this room, or not owned by a room - carried:
; whereIsObject), its OBCD+12 top 3 bits = the byte << 5.  Our OBCDs are
; read from the cart (the room's page in the ROM window, a carried one's
; home page), so the value goes to PREPO (id, 0x80 | prep - one entry,
; saved, zeroed at boot), which h_getobjprep consults first.  The game: 5 uses,
; all on object 81 (room 25's object 429 and exit script; object 6 in
; scripts 152 / 153 does not exist - skipped, as ScummVM).
p0_setprep:
        ld    a,(GATE_OP)
        rla                       ; carry = bit 7: the object a variable
        jr    c,psp_v
        ld    hl,(GATE_OP+1)
        ld    a,(GATE_OP+3)
        ld    de,4
        jr    psp_go
psp_v:  ld    a,(GATE_OP+1)
        ld    b,0x80
        call  p0_byte             ; HL = the variable's value
        ld    a,(GATE_OP+2)
        ld    de,3
psp_go: add   ix,de
        and   7                   ; the byte << 5 kept in a byte
        ld    b,h
        ld    c,l                 ; BC = the object
        push  af
        push  bc
        call  obj_obcd            ; carry = not in this room
        pop   bc
        jr    nc,psp_set          ; in this room: found
        ld    hl,OBJTAB
        add   hl,bc
        ld    a,(hl)
        and   0x0F
        cp    0x0F                ; owned by a room, not here: not found
        jr    z,psp_no
psp_set:
        pop   af
        or    0x80
        ld    (PREPO+2),a
        ld    (PREPO),bc
        jr    psp_x
psp_no: pop   af
psp_x:  ld    hl,inst_done
        ret

; 0x06 / 0x86 getActorElevation (o2_getActorElevation): result byte, actor
; byte (0x80) -> the signed elevation.  28 uses (script 1 among them).
p0_getelev:
        ld    a,(GATE_OP+2)
        ld    b,0x80
        call  p0_byte             ; L = the actor
        ld    de,0
        ld    a,l
        cp    13
        jr    nc,pge_r
        add   a,ELEV & 0xFF
        ld    l,a
        ld    h,ELEV >> 8
        ld    e,(hl)
        bit   7,e
        jr    z,pge_r
        dec   d
pge_r:  ex    de,hl
        ld    a,(GATE_OP+1)
        call  p0_store
        ld    de,3
        add   ix,de
        ld    hl,inst_done
        ret

; OPCODE-AUDIT (2026-11-27): 0x63 / 0xE3 getActorFacing (o5_getActorFacing:
; newDirToOldDir(facing)) and 0x56 / 0xD6 getActorMoving (a->_moving: record
; +4, the same flag bits): result byte, actor byte (0x80).  3 bytes.
p0_getface:
        call  p0_actor            ; HL = &record, carry = invalid
        ld    a,0
        jr    c,pgf_r
        ld    de,6
        add   hl,de
        ld    a,(hl)              ; record +6: the facing code
        call  nd2o                ; -> the old direction
pgf_r:  jr    p0_res3
p0_getmove:
        call  p0_actor
        ld    a,0
        jr    c,p0_res3
        ld    de,4
        add   hl,de
        ld    a,(hl)              ; record +4: the moving flags
p0_res3:                          ; A -> the result var, 3 bytes
        ld    l,a
        ld    h,0
        ld    a,(GATE_OP+1)
        call  p0_store
        ld    de,3
        add   ix,de
        ld    hl,inst_done
        ret
p0_actor:                         ; the actor byte (P1) -> HL = &record
        ld    a,(GATE_OP+2)
        ld    b,0x80
        call  p0_byte
        ld    a,l
        jp    actor_rec

; 0x7B / 0xFB getActorWalkBox (o2_getActorWalkBox): result byte, actor byte
; (0x80).  The actor's walkbox (record +5) when it is in the current room,
; else 0xFF.  3 bytes.
p0_walkbox:
        ld    a,(GATE_OP+2)
        ld    b,0x80
        call  p0_byte
        ld    a,l
        call  actor_rec           ; HL = &record, carry = invalid
        ld    e,0xFF
        jr    c,pw_r
        ld    a,(CURRENT_ROOM)
        cp    (hl)                ; record +0: the actor's room
        jr    nz,pw_r
        ld    de,5
        add   hl,de
        ld    e,(hl)              ; record +5: the walkbox
pw_r:   ld    l,e
        ld    h,0
        ld    a,(GATE_OP+1)
        call  p0_store
        ld    de,3
        add   ix,de
        ld    hl,inst_done
        ret

; ==================== DREAM-ARM (2026-11-25): the draw queue (page 0; the
; object pass always runs with cart page 0 mapped).  ScummVM's o2_drawObject
; queues the object and processDrawQue paints the queued ones after the
; redraw, in call order - on top.  obj_pass's loop (slots n-1 .. 0) ends
; here; then each queued rank (dm_b1: n - slot) is drawn again through
; obj_slot (its usual checks: intrinsic, the window clip).
obj_next:
        ld    a,(OQ_PH)
        or    a
        jr    nz,on_q
        ld    a,(obj_i)            ; the loop: the next slot down
        or    a
        jr    z,on_q0
        dec   a
        ld    (obj_i),a
        jp    obj_slot
on_q0:  ld    a,(OQ_ROOM)          ; the queue: this room's only
        ld    hl,VARS+8            ; (VAR_ROOM)
        cp    (hl)
        jr    nz,on_end
        ld    a,1                  ; phase = 1 + the entry to draw
on_q:   ld    hl,OQ_N
        cp    (hl)
        jr    c,on_take            ; phase <= N: entry phase - 1
        jr    nz,on_end
on_take:
        ld    c,a
        inc   a
        ld    (OQ_PH),a
        ld    b,0
        ld    hl,OQ_Q-1
        add   hl,bc                ; &OQ_Q[phase - 1]
        ld    a,(obj_n)
        sub   (hl)                 ; slot = n - rank
        jr    c,obj_next           ; (not this room's staging: skip)
        ld    (obj_i),a
        jp    obj_slot
on_end: xor   a
        ld    (OQ_PH),a
        jp    obj_done
; the second redraw rectangle, then the queue emptied (one pass)
rro_rect2:
        call  rro_rect
        xor   a
        ld    (OQ_N),a
        jp    fw_pass               ; DARK-B: the flashlight window (zak.asm)

; PERF-DEC (2026-12-07): obj_pass's image, decoded once while the room is
; current.  HL = the staged image, BC = its size (3 x wc x hc); out:
; OC_BASE = its decoded copy.  Two slots in OBJ_TMP (zak.asm OC_*): A from
; OBJ_TMP up (OC_EA its end), B ending at OC_TOP (OC_BB its base), each
; tagged by the record's slot (obj_i; 0xFF empty) - not by the image's
; address: room 1 has records sharing one image at two sizes.  A miss
; decodes into A when A is empty, else into B when it fits above A, else
; into A when it fits below B, else into A alone (B dropped).  Runs in the
; staging state (bank 4 at 0x4000), as obj_pass.
obj_dec:
        ex    de,hl                ; DE = the image
        ld    a,(obj_i)
        ld    hl,OC_SA
        cp    (hl)
        ld    hl,OBJ_TMP
        jr    z,od_hit             ; slot A
        ld    hl,OC_SB
        cp    (hl)
        ld    hl,(OC_BB)
        jr    z,od_hit             ; slot B
        ld    a,(OC_SA)
        inc   a
        jr    z,od_a               ; A empty
        ld    hl,OC_TOP
        or    a
        sbc   hl,bc                ; HL = B's base for this size
        push  hl
        push  de
        ld    de,(OC_EA)
        or    a
        sbc   hl,de                ; C: below A's end - no room
        pop   de
        pop   hl
        jr    c,od_na
        ld    (OC_BB),hl           ; into B
        ld    a,(obj_i)
        ld    (OC_SB),a
        jr    od_dec
od_na:  ld    hl,OBJ_TMP
        add   hl,bc                ; A's end for this size
        push  de
        ld    de,(OC_BB)
        ex    de,hl
        or    a
        sbc   hl,de                ; C: B's base below it - B dropped
        pop   de
        jr    nc,od_a
        ld    a,0xFF
        ld    (OC_SB),a
        ld    hl,OC_TOP
        ld    (OC_BB),hl
od_a:   ld    hl,OBJ_TMP           ; into A
        add   hl,bc
        ld    (OC_EA),hl
        ld    a,(obj_i)
        ld    (OC_SA),a
        ld    hl,OBJ_TMP
od_dec: ld    (OC_BASE),hl
        ex    de,hl                ; HL = the image, DE = the slot
        jp    decode_v1
od_hit: ld    (OC_BASE),hl
        ret

; E2E-3 / ROOM-SWEEP v4 (2026-11-27, test carts: E2E_HOOKS): a command
; posted from outside in MBOX - konCePCja's writes reach the CPU's banked
; RAM only, so the test drivers (tools/emuharness/kc_e2e.py, kc_sweep.py)
; write MBOX (bank 2) and the cart acts here, in apply_schedule (bank 5 in; cart page 0 mapped by e2e_gate):
;   [1, verb, objA(2), objB(2)]  a sentence queued (o2_doSentence sub-op 0)
;   [3, var, value(2)]           var = value
; (A runScript kind was withdrawn: bundle_find reads the script directory
; through the normal cart mapping, which page 0 replaces here - the room
; sweep that used it ran on the schedule build of commit 5cfe64f.)
 ifdef  E2E_HOOKS
p0_e2e:
        ld    a,(MBOX)
        or    a
        ret   z
        ld    b,a
        xor   a
        ld    (MBOX),a
        ld    a,b
        dec   a
        jr    z,e2h_sent
        ld    a,(MBOX+1)            ; 2 / 3: var = value
        call  varaddr
        ld    a,(MBOX+2)
        ld    (hl),a
        inc   hl
        ld    a,(MBOX+3)
        ld    (hl),a
        ret
e2h_sent:
        ld    a,(SENTQC)
        cp    8
        ret   nc                    ; full: dropped, as dsn_queue
        ld    l,a
        ld    h,0
        ld    e,l
        ld    d,h
        add   hl,hl
        add   hl,de
        add   hl,hl                 ; * 6
        ld    de,SENTQ
        add   hl,de
        ex    de,hl
        ld    hl,MBOX+1
        ld    bc,5
        ldir
        ld    hl,SENTQC
        inc   (hl)
        ld    hl,SENTNUM
        inc   (hl)
        ret
 endif
