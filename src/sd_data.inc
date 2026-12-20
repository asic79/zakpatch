; SPDX-FileCopyrightText: 2026 asic79
; SPDX-License-Identifier: GPL-3.0-or-later
stage_d_data_start:
; --- Stage D state, scratch and direction tables (the harness layout) ------
ld_i:           defb 0                  ; the actor loop counter
CURRENT_ROOM:   defb 0
SENTNUM:        defb 0                  ; the engine's _sentenceNum
STR0COL:        defb 0                  ; actorOps sub-op 5 on actor 0
MSG_PTR:        defw 0                  ; the message walk pointer (bundle window)
MSG_SPACE:      defb 0                  ; a pending inserted-space item
MSG_HAVE:       defb 0                  ; 0 none, 1 ended, 0xFF printing
MSG_TALKDEL:    defw 0                  ; the message timer (jiffies)
MSG_COUNT:      defb 0                  ; chars printed in the current segment
MSG_KEEP:       defb 0                  ; the keep-text flag
OBJDATA_PTR:    defw 0                  ; the current room's object directory
BOXDATA_PTR:    defw 0                  ; the current room's box data
NBCOUNT:        defb 0                  ; the box count (cached at loadRoom)
RWID:           defb 0                  ; the room's width in cells
SOUNDS:         ds    256, 0            ; the running-sound table
ACTORS_LEN      equ   13*24
ACTORS:         ds    ACTORS_LEN, 0     ; the actor records (see the header)

; scratch
 ifdef  PLAYABLE
gve_verb        equ   IV_VERB             ; TICKET-INV: in base RAM, where the
gve_hi          equ   IV_ID + 1           ; block-1 lookup reads them
 else
gve_verb:       defb 0
gve_hi:         defb 0
 endif
ros_obj:        defw 0
ros_vb:         defb 0
ros_entry:      defb 0
ros_obcd:       defw 0
ros_bg:         defb 0                ; the caller's verb-250 background flag
ax_de:          defw 0
ax_x:           defb 0
ax_y:           defb 0
ax_fx:          defb 0
ax_fy:          defb 0
ax_bx:          defb 0
ax_best:        defb 0
ax_i:           defb 0
ax_t1:          defb 0
ax_t2:          defb 0
c5_x:           defb 0
c5_y:           defb 0
c5_uy:          defb 0
c5_ly:          defb 0
c5_ulx:         defb 0
c5_urx:         defb 0
c5_llx:         defb 0
c5_lrx:         defb 0
c5_dy:          defb 0
c5_xmin:        defb 0
c5_xmax:        defb 0
c5_dx:          defb 0
c5_ul:          defb 0
c5_ll:          defb 0
c5_ur:          defb 0
c5_lr:          defb 0
c5_top:         defb 0
c5_bot:         defb 0
c5_cury:        defb 0
c5_cnt:         defb 0
cmc_px:         defb 0
cmc_py:         defb 0
cmc_nx:         defb 0
cmc_ny:         defb 0
cmc_dx:         defb 0
cmc_dy:         defb 0
cmc_ax:         defb 0
cmc_ay:         defb 0
cmc_thr:        defb 0
cmc_delx:       defb 0
cmc_dely:       defb 0
cmc_wf:         defb 0
cmc_tgt:        defb 0
cmc_ntgt:       defb 0
upd_ndo:        defb 0
upd_ti:         defb 0

; direction tables (actor.cpp, transcribed).  OD2N: the old-direction index
; -> the new-direction CODE (0 = 0 deg, 1 = 90, 2 = 180, 3 = 270).
OD2N:           defb 3, 1, 2, 0
REMAP_TABLE1:
                defb 0x04,0x01,0x02,0x00,0x01,0x02,0x03,0x00
                defb 0x06,0x01,0x03,0x00,0x01,0x02,0x03,0x00
                defb 0x07,0x00,0x03,0x00,0x01,0x02,0x03,0x00
                defb 0x05,0x00,0x02,0x00,0x01,0x02,0x03,0x00
REMAP_TABLE2:
                defb 0x00,0x01,0x03,0x02,0x03,0x00,0x02,0x00
                defb 0x00,0x01,0x03,0x02,0x01,0x03,0x01,0x02
                defb 0x00,0x01,0x03,0x02,0x01,0x00,0x02,0x02
                defb 0x00,0x01,0x03,0x02,0x03,0x03,0x01,0x01
REMAP_TABLE3:
                defb 0x00,0x00,0x02,0x00,0x01,0x03,0x02,0x00
                defb 0x01,0x01,0x02,0x00,0x01,0x03,0x02,0x00
                defb 0x02,0x01,0x02,0x00,0x01,0x03,0x02,0x00
                defb 0x03,0x00,0x03,0x00,0x01,0x03,0x02,0x00
TURN_INTERP:
                defb 0,2,2,3,2,1,2,3,0,1,2,1,0,1,0,3
stage_d_data_end:

lengths:
        incbin "build/v1_lengths.bin"   ; the V1 table (tools/mk1lengths.py):
                                        ; derived from the engine's handlers,
                                        ; checked against the trace and the

stage_d_data_len equ stage_d_data_end - stage_d_data_start

; ===================== the save UI (bank 5, after the lengths table) ========
; SAVE-PLAN (owner 2026-11-26; the password UI until then): the fsrc block
; is full, so this lives in the SD_DATA tail - still bank 5, reachable from
; the fsrc block under config 5.  extract_bank5.py ships it as the sd_data
; blob's tail (sv_ui_len).
 if     RENDER_EN
; sv_none: no save device - say so on row 20 for 2 s (SPR_FRM: 50 a second);
; the caller returns the original's failure result.  Clobbers AF BC DE HL.
sv_none:
        ld    hl,sv_msg
        ld    d,20
        ld    e,2
        ld    c,3                  ; magenta
        call  draw_text
        ld    a,(SPR_FRM)
        ld    b,a
svn_w:  ld    a,(SPR_FRM)
        sub   b
        cp    100
        jr    c,svn_w
        ret
sv_msg: defb  "Saves need a PicoGX or a disk drive", 0
 ifdef  PLAYABLE
; dsk_go: the disk drive's save (src/dsksave.inc, cart page 0): C = the
; action, IX = the opcode's pc -> as pgx_go: A = 0xFF NC (no controller), A
; = the result NC, or C = restored - then, as pg_load's tail: the result var
; = 3, the saved music (h_saveload then restarts the pass: sl_rst)
dsk_go:
        ld    a,(ix+1)
        ld    (DK_RV),a
        ld    a,(RMR2_LIVE)
        ld    (DK_RMR),a
        ld    a,0xA0              ; cart page 0 at 0x0000 (the driver)
        call  rm_set
        call  dsk_run
        push  af
        ld    a,(DK_RMR)
        call  rm_set
        pop   af
        ret   nc
        ld    a,(DK_RV)           ; the result (3) in the restored vars
        call  varaddr
        ld    (hl),3
        inc   hl
        ld    (hl),0
        ld    a,(DK_MUS)
        ld    c,a
        call  gms_have            ; the saved music
        ld    a,7
        ld    (RD_DIRTY),a        ; every band redrawn
        ld    (RD_SHOWN),a
        scf
        ret
; SAVELOAD-FRESH (2026-12-03): after a PicoGX or disk restore, h_saveload
; (bank 5) comes here: the rest of this pass is dropped and a new one starts
; with an empty stack, as ScummVM applies a load at the next pass.  The
; restored save screen's script, in whichever slot it was saved (SL_SLOT,
; the header's CURSLOT), goes on from the LOADER's pc past this load opcode
; (IX + 3) - its own saved pc is past its save opcode, which leads back into
; the menu (H3); the load's path (result 3) returns to the game.  A load no
; longer needs the saver's slot.  sched is ibank_out's return (bank 5 is
; unmapped there, so no return into this code).
sl_rst: ld    a,1                 ; SAVELOAD-RESYNC: the actor system's
        ld    (AC_RESYNC),a       ; screen state is the saver's - redrawn
        ld    hl,(SL_SLOT)        ; &its status
        inc   hl
        push  ix
        pop   de
        inc   de
        inc   de
        inc   de
        ld    (hl),e
        inc   hl
        ld    (hl),d
        ld    sp,STACK
        ld    hl,sched
        push  hl
        jp    ibank_out
 endif
sv_ui_end:
sv_ui_len       equ   sv_ui_end - sv_none
 endif


; ===================== TICKET-INV (2026-11-23): the bank-5 bridges to the
; inventory OBCD lookup (src/actor_b1.inc, through snd_b1)
 ifdef  PLAYABLE
; get_verb_entry's absent path: C = the id's low byte (gve_hi, gve_verb
; are IV_ID+1 / IV_VERB) -> A = the entry (0 = none), HL = IBUF (the OBCD
; copy, when A != 0).
gve_inv:
        ld    a,c
        ld    (IV_ID),a
        ld    hl,inv_verb_b1
        call  snd_b1              ; A = the entry, C = IBUF's low byte
        jp    on_tail             ; HL = IBUF (obj_name's tail, same page)
 endif
; ===================== BOXFLAGS (2026-11-23): setBoxFlags + the box flags
; in RAM.  The engine changes a box's flags in its loaded box resource
; (setBoxFlags - the bus door's lock on the street), reloaded with the
; room; the box records here are ROM (the room page), so the flags live in
; BOXFL, re-read from the records whenever the current room differs from
; the one they were read for.  PLAYABLE builds only (the verification
; builds keep their ROM reads; their route table has no room).  Rule (a).
 ifdef  PLAYABLE
BOXFL:          ds    16                ; the current room's box flags
BOXFL_RM:       defb  0xFF              ; the room BOXFL was read for
; BOXFL for the current room (A, BC, DE, HL clobbered).
bf_sync:
        ld    a,(CURRENT_ROOM)
        ld    hl,BOXFL_RM
        cp    (hl)
        ret   z
        ld    (hl),a
        ld    a,(NBCOUNT)
        or    a
        ret   z
        ld    b,a
        ld    c,0
        ld    de,BOXFL
bfs_lp:
        push  bc
        push  de
        call  bfa_rec                   ; HL = the record (C kept)
        ld    de,7
        add   hl,de
        ld    a,(hl)                    ; its flags byte
        pop   de
        ld    (de),a
        inc   de
        pop   bc
        inc   c
        djnz  bfs_lp
        ret
; box_flags_a's body: C = box -> A = its flags (a count-sized request is
; the last box, anything above 0); C = the box used.  DE, HL clobbered.
bfx:
        ld    a,(NBCOUNT)
        or    a
        ret   z
        call  bfx_box                   ; C -> A = the box; NC = valid
        jr    c,bfx_none
        ld    c,a
        push  bc
        call  bf_sync
        pop   bc
        ld    e,c
        ld    d,0
        ld    hl,BOXFL
        add   hl,de
        ld    a,(hl)
        ret
bfx_none:
        xor   a
        ret
; adjust_xy's loop: its box (ax_i) -> A = the flags
bfx_ax:
        ld    a,(ax_i)
        ld    c,a
        jr    bfx
; C = a box -> A = the box the engine uses; carry = none (above the count)
bfx_box:
        ld    a,c
        ld    hl,NBCOUNT
        cp    (hl)
        jr    c,bxb_ok                  ; below the count: itself
        scf
        ret   nz                        ; above: none (carry)
        ld    a,(hl)
        dec   a                         ; == count: the last box
bxb_ok:
        or    a                         ; NC: valid (A = the box)
        ret
; 0x30 / 0xB0 setBoxFlags: box (var-or-direct byte, P1), flags (byte).
h_setboxfl:
        ld    a,(ix+1)
        call  resolve_byte_p1           ; C = the box
        ld    a,(NBCOUNT)
        or    a
        jr    z,hsb_out
        call  bfx_box
        jr    c,hsb_out
        push  af
        call  bf_sync
        pop   af
        ld    e,a
        ld    d,0
        ld    hl,BOXFL
        add   hl,de
        ld    a,(ix+2)
        ld    (hl),a
hsb_out:
        ld    de,3
        jp    adv_ix
 endif
 ifdef  PLAYABLE
; BUS H2 (2026-11-23): 0x6C / 0xEC getObjPreposition - result var (byte),
; object (var-or-direct word, P1).  The result = OBCD+12 >> 5 (a room object;
; a carried object's from its home room), 0xFF for any other.
h_getobjprep:
        ld    e,(ix+2)
        ld    d,(ix+3)
        call  resolve_word_p1       ; BC = the object
        ld    a,(PREPO+2)           ; OBJ-PREP: setObjPreposition's value
        or    a                     ; (src/p0ops.inc) first
        jr    z,gop_obcd
        ld    hl,(PREPO)
        sbc   hl,bc                 ; (carry clear after or)
        jr    nz,gop_obcd
        and   7
        jr    gop_set
gop_obcd:
        push  bc
        call  obj_obcd              ; HL = its OBCD in this room; carry = absent
        pop   bc
        jr    c,gop_inv
        ld    de,12
        add   hl,de
        ld    a,(hl)
        rlca
        rlca
        rlca
        and   7                     ; >> 5
gop_set:
        ld    c,a
        ld    a,(ix+1)
        call  varaddr
        ld    (hl),c
        inc   hl
        ld    (hl),0
        ld    hl,RD_DIRTY           ; SENTENCE-PREP: the preposition (var 29)
        set   0,(hl)                ; is not in the sentence's signature
        ld    de,4
        bit   7,(ix+0)
        jr    z,gop_len
        dec   e                     ; the var form is 3 bytes
gop_len:
        jp    adv_ix
gop_inv:
        ld    (IV_ID),bc            ; carried, from another room: its home
        ld    hl,inv_prep_b1        ; OBCD (src/actor_b1.inc); 0xFF otherwise
        call  snd_b1
        jr    gop_set
; BUS H4 (2026-11-23): 0x1D / 0x5D / 0x9D / 0xDD ifClassOfIs - object
; (var-or-direct word, P1), class mask (var-or-direct byte, P2), a jump
; word: (class & mask) == mask falls through, else the jump; no OBCD - the
; jump (o5_jumpRelative).  The class byte is OBCD+6.
h_ifclass:
        ld    e,(ix+1)
        ld    d,(ix+2)
        call  resolve_word_p1       ; BC = the object
        ld    (icl_obj),bc
        push  ix
        pop   hl
        inc   hl
        inc   hl                    ; ix + 2: the mask after a var object
        bit   7,(ix+0)
        jr    nz,icl_v
        inc   hl                    ; ix + 3 after a direct word
icl_v:
        ld    a,(hl)
        call  resolve_byte_p2       ; C = the mask (HL kept)
        inc   hl                    ; HL = the jump word
        ld    a,c
        ld    (icl_op),a
        push  hl
        ld    bc,(icl_obj)
        call  obj_obcd              ; HL = its OBCD here; carry = absent
        jr    c,icl_inv
        ld    de,6
        add   hl,de
        ld    a,(hl)                ; the class byte
icl_cls:
        ld    c,a
        ld    a,(icl_op)
        ld    b,a
        and   c
        cp    b                     ; Z = (class & mask) == mask
        pop   hl
icl_j:
        ld    e,(hl)
        inc   hl
        ld    d,(hl)
        inc   hl                    ; HL = the next instruction
        jr    z,icl_go
        add   hl,de                 ; the jump
icl_go:
        push  hl
        pop   ix
        jp    inst_done
icl_inv:
        ld    (IV_ID),bc            ; carried, from another room: its home
        ld    a,6                   ; OBCD's class byte (src/actor_b1.inc)
        ld    hl,inv_obyte_b1
        call  snd_b1                ; A = the byte, C = 1 found
        dec   c
        jr    z,icl_cls
        pop   hl                    ; not found: the jump
        or    1                     ; NZ
        jr    icl_j
icl_obj:        defw  0
icl_op:         defb  0
; INV-SCROLL (2026-11-23): the v2 inventory's scroll (verbs.cpp
; redrawV2Inventory / checkV2Inventory).  INVOFF = _inventoryOffset.
INVOFF:         defb  0
ivo_last:       defb  0             ; the ego's item count at the last draw
; inv_render's box: E = INV_BOX + INVOFF; at box 1 the offset resets when
; the ego's item count changed (handleMouseOver(true)).  BC kept.
ivo_box:
        ld    a,(INV_BOX)
        dec   a
        jr    nz,ivb_add
        push  bc
        ld    hl,v_spaces           ; the inventory rows cleared first (the
        ld    de,0x1600             ; engine's restoreBackground) - a scroll
        ld    c,3                   ; moves the names
        call  draw_text
        ld    hl,v_spaces
        ld    de,0x1700
        ld    c,3
        call  draw_text
        call  ivo_count             ; A = the ego's items
        pop   bc
        ld    hl,ivo_last
        cp    (hl)
        jr    z,ivb_add
        ld    (hl),a
        xor   a
        ld    (INVOFF),a
 ifdef  PLAYABLE
        call  inv_mark              ; INV-GEN: INVOFF changed
 endif
ivb_add:
        ld    a,(INV_BOX)
        ld    hl,INVOFF
        add   a,(hl)
        ld    e,a
        ret
; the click's item: E = the box -> find_inventory(BC, E + INVOFF)
ivo_find:
        ld    a,(INVOFF)
        add   a,e
        ld    e,a
        jp    find_inventory
; A = the ego's item count - findInventory's matches, counted in ONE walk
; of INVTAB (IVO-ONESCAN, 2026-12-06: was findInventory idx 1, 2, ... until
; 0, each a scan from the front - 25 scans a pass with 24 items, ~54 ms of
; rd_bands).  idx 0 never matches (fi_n counts from 1), so find_inventory
; walks the whole list and leaves fi_n = the matches + 1; fi_n is set first
; for the empty list, where it returns before touching it.
ivo_count:
        ld    a,1
        ld    (fi_n),a
        ld    a,(VARS)
        ld    c,a                   ; the owner (find_inventory reads C only)
        ld    e,0                   ; idx 0: no match ends the walk
        call  find_inventory
        ld    a,(fi_n)
        dec   a
        ret
; after the boxes: " \1\2" (up) when INVOFF > 0, " \3\4" (down) when
; INVOFF + 4 < the count; colour 1 (pen 1, white).  Row 22 / 23, column 18.
inv_arrows:
        ld    a,(INVOFF)
        or    a
        jr    z,iva_dn
        ld    hl,iva_up_s
        ld    de,0x1612             ; row 22, column 18
        ld    c,1
        call  draw_text
iva_dn:
        call  ivo_count
        ld    hl,INVOFF
        sub   (hl)
        cp    5
        ret   c                     ; offset + 4 >= the count
        ld    hl,iva_dn_s
        ld    de,0x1712             ; row 23, column 18
        ld    c,1
        jp    draw_text
iva_up_s:       defb  " ",0x7C,0
iva_dn_s:       defb  " ",0x7D,0
; ce_ivscr's 144..175 gap (A = MX low, MY in the inventory rows): the upper
; row scrolls up 2 (offset >= 2), the lower down 2 (offset + 4 < count).
inv_arrow_click:
        ld    hl,(MY)
        ld    de,144+40
        or    a
        sbc   hl,de                 ; carry = the upper row
        jr    nc,iac_dn
        ld    a,(INVOFF)
        cp    2
        ret   c
        sub   2
        jr    iac_set
iac_dn:
        call  ivo_count
        ld    hl,INVOFF
        sub   (hl)
        cp    5
        ret   c
        ld    a,(INVOFF)
        add   a,2
iac_set:
        ld    (INVOFF),a
        ld    a,(RD_DIRTY)          ; the inventory redrawn
        or    4
        ld    (RD_DIRTY),a
        ret
; SENTENCE-PREP (2026-11-23): drawSentence's preposition (string.cpp:
; 0 < VAR_SENTENCE_PREPOSITION (var 29) <= 4 -> " in" / " with" / " on" /
; " to" after objectA).  SR_COL is past objectA's separating space already:
; the word goes there, SR_COL moves past it + a space.  Called from
; sentence_render (main) - this sits in bank 5: banked in around the call.
sr_prep:
        ld    a,(VARS+58)           ; var 29 (lo); the hi byte must be 0
        dec   a
        cp    4
        ret   nc                    ; 0 or > 4: none
        ld    hl,VARS+59
        inc   (hl)
        dec   (hl)
        ret   nz
        ld    hl,srp_words
        or    a
        jr    z,srp_have
        ld    b,a
srp_skip:
        ld    a,(hl)
        inc   hl
        or    a
        jr    nz,srp_skip
        djnz  srp_skip
srp_have:
        ld    de,ON_BUF             ; to base RAM: draw_text may page bank 0
        ld    bc,5                  ; over this bank (the longest word + NUL)
        ldir
        ld    hl,ON_BUF
        push  hl
        ld    a,(SR_COL)
        ld    e,a
        ld    d,18
        ld    c,3
        call  draw_text
        pop   hl
        call  str_len
        inc   a
        ld    hl,SR_COL
        add   a,(hl)
        ld    (hl),a
        ret
srp_words:      defb  "in",0,"with",0,"on",0,"to",0
; STREET-CAM H2 (2026-11-23): the room switch - CURRENT_ROOM and var 4
; (VAR_ROOM, the engine's startScene: VAR(VAR_ROOM) = room).  A = the room;
; A kept.  Bank 5 in (both callers).
; ROOM-RES (2026-12-02, found by E2E): + var 36 (VAR_ROOM_RESOURCE) =
; _roomResource - a pseudo room through RESMAP (rl_alias), else the room
; (room.cpp:166-172).  Script 28 opens the Sphinx's entryway only when it
; reads 22; the cart left it 0.  HL destroyed (rl_alias).
set_room:
        ld    (CURRENT_ROOM),a
        ld    (VARS+8),a
        push  af
        call  rl_alias            ; A = the room's resource (DE kept)
        ld    (VARS+72),a         ; var 36
        xor   a
        ld    (VARS+9),a
        ld    (VARS+73),a
        pop   af
        ret
 endif
; WAKE-DIALOGUE H1 (2026-11-23): the per-pass displayDialog entry maps the
; message's script page first - between the script runs the cart page in
; is the last slot's, and a later segment's walk read another script's
; bytes (a stray keep code ended the message).  Bank 5 in (the caller).
 if     RENDER_EN
 ifdef  PLAYABLE
; SFX-DOS (2026-11-24): the effect player (src/fxplay.asm, cart page
; FX_PAGE through the upper-ROM window, its state in RAM bank 6) on the
; music's DMA ring.  fill_disp: gvt_fill's refill (A = the half; bank 5 and
; cart page 0 in, interrupts on): the music's half, or an effect's.
fill_disp:
        ld    c,a
        ld    a,(GM_TRACK)
        or    a
        ld    a,c
        jp    p,dma_fill_half
        jp    fd_fx               ; FX-PRERENDER: the effects' refill (fx_code.inc)
; mus_fills: gm_started's music start, C:HL = the track (interrupts off,
; gm_ctx_in's map, IX / IY saved).  KAZOO-START (2026-11-24): the ring's
; frame and both halves with interrupts ON - held off they took 18 ms at
; the Main Theme's start (AceDL), a split came late: the flicker.  DMA 0 is
; stopped and unarmed (no refill nests); a nested handler exits to cart
; page 0 (RMR2 0xA0).
mus_fills:
        ld    a,(RMR2_LIVE)       ; C:HL = the track
        push  af
        ld    a,0xA0
        ld    (RMR2_LIVE),a
        ei                        ; IRQ-HEADER (2026-12-16): the header read
                                  ; too (2.85 ms held off: a beep's restart
                                  ; made a split late - KITCHEN-SPLIT-FLICKER)
        call  mus_init            ; the silent start (a split may come
        ei                        ; between its PSG writes; di after them)
        call  dma_ring_init
        xor   a
        call  dma_fill_half
        ld    a,1
        call  dma_fill_half
        di
        pop   af
        ld    (RMR2_LIVE),a
        jp    gm_fill_done
; fx_begin: gm_started's effect start (A = 0x80 + the sound; interrupts
; off, gm_ctx_in's map, IX / IY saved).  The ring's frame, the program
; started, both halves filled - with interrupts ON for the fills (DMA 0 is
; stopped and unarmed, so no refill nests; a nested handler exits to cart
; page 0, RMR2 0xA0) - then gm_started's own tail arms DMA 0.
fx_begin:
        call  fxp_map             ; FX-PRERENDER(2): 83 / 87 / 114 play as music
        jr    nz,fb_fx            ; tracks (GM_TRACK stays 0x80 + the sound: the
        ld    a,b                 ; model's effect rules); gm_started's music
        jp    gs_music            ; start, the same state
fb_fx:  and   0x7F
        ld    c,a                 ; C = the sound
        ld    hl,RMR2_LIVE
        ld    a,(hl)
        push  af
        ld    (hl),0xA0
        ei                        ; (KAZOO-START: the ring init too)
        push  bc
        call  dma_ring_init
        ld    a,0x80 + FX_PAGE
        ld    b,0xDF
        out   (c),a
        pop   bc
        ld    a,c
        call  FXR_START
        xor   a
        call  dma_fill_begin
        call  FXR_FILL
        ld    a,1
        call  dma_fill_begin
        call  FXR_FILL
        di
        pop   af
        ld    (RMR2_LIVE),a
        jp    gm_fill_done
 endif
dd_pass:
        ld    a,(MSG_PTR+1)
        cp    0x40
        jp    nc,dd_win           ; TEXT-GARBAGE: a window string's page
        ld    a,(DLG_SPG)
        call  spage_set
        jp    display_dialog
 endif
 ifdef  PLAYABLE
; TERMINAL-TICKET-LINE H4 (2026-11-24): a print's code 4 - the variable named
; by the byte at HL, read as readVar (rvaddr: vars 14-16 indirect), into
; DLG_NUM as decimal (ScummVM convertIntMessage "%d"; Zak's values are not
; negative), then a space when the code byte E has bit 7, then NUL.
; Preserves HL, BC, DE (pr2_scan's walk).
; TEXT-WETSUIT (2026-12-05): called for codes 4-7; code 6's variable (the
; object whose name is shown) is read here too, into DLG_OBJ - the script may
; change it before the drawer runs (c47_6 takes DLG_OBJ); 5 and 7: nothing.
pr2_fmt:
        push  hl
        push  bc
        push  de
        ld    a,e
        ld    (DLG_NUM+8),a
        ld    a,(hl)
        call  rvaddr
        ld    a,(hl)
        inc   hl
        ld    h,(hl)
        ld    l,a
        ld    (DLG_OBJ),hl      ; every code (c47_6 reads it for code 6 only)
        ld    a,(DLG_NUM+8)
        and   3                 ; 4-7: only code 4 (low bits 00) is a number
        jr    nz,pf_x
        ld    de,DLG_NUM
        ld    bc,-10000
        call  pf_d
        ld    bc,-1000
        call  pf_d
        ld    bc,-100
        call  pf_d
        ld    bc,-10
        call  pf_d
        ld    a,l
        add   a,'0'
        ld    (de),a
        inc   de
        ld    a,(DLG_NUM+8)
        rla
        jr    nc,pf_ns
        ld    a,' '
        ld    (de),a
        inc   de
pf_ns:  xor   a
        ld    (de),a
pf_x:   pop   de
        pop   bc
        pop   hl
        ret
 endif
; unfreezeScripts: every slot's freeze bit clears (v1ref.unfreeze_scripts);
; the freezeResistant flag (FRFLAGS bit 1) PERSISTS until the slot's next
; script (run_object_script sets / clears it - FREEZE-LEAK).  Moved here
; from src/sd_code.inc (its space, 2026-11-28).
unfreeze_scripts:
        ld    hl,SLOTS+1
        ld    bc,0                ; B = the slot index
ufs_loop:
        ld    a,(hl)
        and   0xBF                ; the status byte's bit 6 clears
        ld    (hl),a
        push  hl
        ld    a,b
        ld    e,a
        ld    d,0
        ld    hl,FRFLAGS
        add   hl,de
        ld    a,(hl)
        and   0xFE                ; FRFLAGS bit 0 clears
        ld    (hl),a
        pop   hl
        inc   b
        ld    a,b
        cp    NUM_SLOTS
        jp    nz,ufs_next
        ret
ufs_next:
        inc   hl
        inc   hl
        inc   hl
        inc   hl
        jp    ufs_loop
sd_data_last:
