; SPDX-FileCopyrightText: 2026 asic79
; SPDX-License-Identifier: GPL-3.0-or-later
; The ACT_TILE stubs kept in the actor page's ROM (BANK-1 space, 2026-11-23):
; each is assembled AT ACT_TILE, shipped by extract_bank5.py at the actor
; page's offset ST_OFF and copied into ACT_TILE by stub_run (actor_b1.inc)
; before it runs.  Physical labels (*_p) give each stub's page offset.
cv_stub_p:
        disp  ACT_TILE
; INTRO-SYNC H4: run at ACT_TILE (assembled there).
; Bank 4 in: a staged record (RES) whose object is drawn (OBJTAB intrinsic
; bit, non-zero size) and whose cells cover DIRTY_X0..X1 x Y0..Y1 sets
; BB_COVER.  V1 objects draw opaque, so the background under it never shows.
cv_stub:
        ld    a,0xC4
        call  cfg_set               ; RES (bank 4) at 0x4000
        ld    hl,RES+0x14
        ld    b,(hl)                ; the record count
        ld    a,b
        or    a
        jr    z,cvs_x
        add   a,a
        add   a,28
        ld    l,a
        ld    h,RES >> 8            ; HL = RES + 28 + 2n: the code offsets
cvs_lp:
        ld    e,(hl)
        inc   hl
        ld    d,(hl)
        inc   hl
        push  hl
        push  bc
        ld    hl,RES
        add   hl,de                 ; HL = the record
        push  hl
        ld    de,4
        add   hl,de
        ld    c,(hl)
        inc   hl
        ld    b,(hl)                ; BC = its id
        call  obj_ent               ; HL = &OBJTAB[id]
        ld    a,(hl)
        pop   hl
        and   0x80
        jr    z,cvs_nx              ; not drawn
        ld    de,7
        add   hl,de
        ld    c,(hl)                ; C = col
        ld    a,(DIRTY_X0)
        cp    c
        jr    c,cvs_nx              ; X0 < col
        inc   hl
        ld    a,(hl)
        and   0x7F
        ld    e,a                   ; E = row
        ld    a,(DIRTY_Y0)
        cp    e
        jr    c,cvs_nx              ; Y0 < row
        inc   hl
        ld    a,(hl)                ; wc
        or    a
        jr    z,cvs_nx
        add   a,c
        ld    c,a                   ; C = col + wc
        ld    a,(DIRTY_X1)
        cp    c
        jr    z,cvs_w
        jr    nc,cvs_nx             ; X1 > col + wc
cvs_w:
        inc   hl
        inc   hl
        inc   hl
        inc   hl                    ; +13
        ld    a,(hl)
        and   0xF8
        jr    z,cvs_nx              ; zero height
        rrca
        rrca
        rrca                        ; hc
        add   a,e
        ld    e,a                   ; E = row + hc
        ld    a,(DIRTY_Y1)
        cp    e
        jr    z,cvs_hit
        jr    nc,cvs_nx             ; Y1 > row + hc
cvs_hit:
        ld    a,1
        ld    (BB_COVER),a
        pop   bc
        pop   hl
        jr    cvs_x
cvs_nx:
        pop   bc
        pop   hl
        djnz  cvs_lp
cvs_x:
        ld    a,0xC0
        jp    cfg_set               ; block 1 again
cv_stub_end:
        ent
        assert cv_stub_end - cv_stub <= 256
om_stub_p:
        disp  ACT_TILE
; DEPTH-OBJMASK: run at ACT_TILE (assembled there).  Bank 4 (RES, MASKMAP) and
; cart bank 0 (map_len) in: MASKMAP = the room's own mask map, then each
; drawn object, the last record first (the engine's draw order), its mask
; plane over its cells.  MASK-PRE (SPEED-PLAN step 1, 2026-11-26): the
; planes come pre-decoded, column-major, from the room's chunk (the room page
; is in the window; tools/mkbank1.py room_chunk, the header's word at
; ROOM_OFF-10) - no image decode, a block copy a column; the mask
; characters are not decoded again (the room load did; they never change).
om_stub:
        ld    a,0xC4
        call  cfg_set
        ld    a,0xA0
        call  rm_set
        ld    hl,(RES+0x10)         ; rr_mask's map half
        ld    de,RES
        add   hl,de
        ld    de,MASKMAP
        call  map_len
        call  decode_v1
        ld    hl,(P_ROOMOFF)        ; the room's mask table
        ld    de,0xC000-10
        add   hl,de
        ld    e,(hl)
        inc   hl
        ld    d,(hl)
        ld    (OM_PL),de
        ld    a,(RES+0x14)
        ld    (OM_N),a
        jp    ACT_TILE + (oms_nx - om_stub) ; (the count test: no records, no loop)
oms_lp:
        ld    a,(OM_N)
        dec   a
        ld    (OM_N),a              ; A = i
        add   a,a
        ld    e,a
        ld    d,0                   ; DE = 2i
        push  de
        ld    a,(RES+0x14)
        add   a,a
        ld    l,a
        ld    h,0                   ; HL = 2n
        add   hl,de
        ld    de,RES+28
        add   hl,de                 ; &code offset[i]
        ld    e,(hl)
        inc   hl
        ld    d,(hl)
        ld    hl,RES
        add   hl,de                 ; HL = the record
        push  hl
        ld    de,4
        add   hl,de
        ld    c,(hl)
        inc   hl
        ld    b,(hl)
        call  obj_ent
        ld    a,(hl)
        pop   hl
        pop   de                    ; DE = 2i
        and   0x80
        jp    z,ACT_TILE + (oms_nx - om_stub)              ; not drawn
        ld    bc,7
        add   hl,bc
        ld    a,(hl)
        ld    (OM_COL),a
        inc   hl
        ld    a,(hl)
        and   0x7F
        ld    (OM_ROW),a
        inc   hl
        ld    a,(hl)
        ld    (OM_WC),a
        or    a
        jp    z,ACT_TILE + (oms_nx - om_stub)
        ld    bc,4
        add   hl,bc                 ; +13
        ld    a,(hl)
        and   0xF8
        jp    z,ACT_TILE + (oms_nx - om_stub)
        rrca
        rrca
        rrca
        ld    (OM_HC),a
        ld    hl,(OM_PL)            ; MASK-PRE: the plane's address
        add   hl,de                 ; (DE = 2i)
        ld    a,(hl)
        inc   hl
        ld    h,(hl)
        ld    l,a                   ; HL = the plane, hc bytes a column
        ld    a,(OM_ROW)
        cp    16
        jr    nc,oms_nx             ; wholly below the band
        ld    c,a                   ; C = the row
        ld    a,16
        sub   c
        ld    b,a                   ; the rows left in the band
        ld    a,(OM_HC)
        cp    b
        jr    nc,oms_h
        ld    b,a                   ; B = the rows copied a column (>= 1)
oms_h:
        push  hl
        ld    a,(OM_COL)
        ld    l,a
        ld    h,0
        add   hl,hl
        add   hl,hl
        add   hl,hl
        add   hl,hl                 ; col * 16
        ld    a,l
        or    c
        ld    l,a                   ; + the row
        ld    de,MASKMAP
        add   hl,de
        ex    de,hl                 ; DE = MASKMAP[col * 16 + row]
        pop   hl
oms_col:
        ld    a,(OM_COL)
        cp    120
        jr    nc,oms_nx             ; past MASKMAP's 120 columns (cells
                                    ; past a narrower room are never read)
        push  bc
        push  hl
        push  de
        ld    c,b
        ld    b,0
        ldir
        pop   hl
        ld    c,16
        add   hl,bc
        ex    de,hl                 ; DE = the next column's cell
        pop   hl
        ld    a,(OM_HC)
        ld    c,a
        add   hl,bc                 ; HL = the plane's next column
        pop   bc
        ld    a,(OM_COL)
        inc   a
        ld    (OM_COL),a
        ld    a,(OM_WC)
        dec   a
        ld    (OM_WC),a
        jr    nz,oms_col
oms_nx:
        ld    a,(OM_N)
        or    a
        jp    nz,ACT_TILE + (oms_lp - om_stub)
oms_x:
        ld    a,(RMR2_BASE)
        and   0xE7
        call  rm_set
        ld    a,0xC0
        jp    cfg_set               ; block 1 again
om_stub_end:
        ent
        assert om_stub_end - om_stub <= 256
os_stub_p:
        disp  ACT_TILE
; DEPTH-OBJMASK H3: HL = a 16-bit sum of MASKMAP[0 .. WIDE*16) (bank 4) -
; compared only with its own last value (om_sum), so its exact definition is
; free.  OS-FAST (SPEED-PLAN, 2026-11-26): the sum of the map's little-endian
; WORDS, four words a loop (WIDE*16 is a multiple of 8; WIDE*2 <= 240 loops)
; - ~22.5 T-states a byte instead of ~59 (IX the sum, saved).
os_stub:
        ld    a,0xC4
        call  cfg_set
        push  ix
        ld    a,(WIDE)
        add   a,a
        ld    e,a                   ; E = WIDE*2 loops of 8 bytes
        ld    ix,0                  ; the sum
        ld    hl,MASKMAP
oss_lp:
        ld    c,(hl)
        inc   hl
        ld    b,(hl)
        inc   hl
        add   ix,bc
        ld    c,(hl)
        inc   hl
        ld    b,(hl)
        inc   hl
        add   ix,bc
        ld    c,(hl)
        inc   hl
        ld    b,(hl)
        inc   hl
        add   ix,bc
        ld    c,(hl)
        inc   hl
        ld    b,(hl)
        inc   hl
        add   ix,bc
        dec   e
        jr    nz,oss_lp
        push  ix
        pop   hl
        pop   ix
        push  hl
        ld    a,0xC0
        call  cfg_set               ; block 1 again
        pop   hl
        ret
os_stub_end:
        ent
sg_stub_p:
        disp  ACT_TILE
; OM-SIG (2026-12-09): the mask (om_stub) depends only on which records WITH
; a plane (width byte 9 != 0, plane height byte 13 & 0xF8 != 0) are drawn.
; OM-SIG H3: records with the same plane at the same place, with no other
; plane over it between them, give the same cells whichever is drawn - the
; room page's class table (tools/mkbank1.py, n bytes before the mask table
; the header's word at ROOM_OFF-10 points at; 0xFF = no plane) names each
; record's class, and bit class[i] of SG_NEW = some record of that class is
; drawn (obj_ent bit 7).  SG-LIST (2026-12-11): built from the room page's
; plane list (the plane records' class and object id, tools/mkbank1.py) with
; only the room page switched - block 1 stays in - into the ACT_TILE tail;
; compared with AC_OSIG and copied there.  Out: Z = the same map as the last build (no rebuild needed); NZ =
; changed, or more than 128 records (always rebuild).  OM_PL: the class
; table (om_stub sets its own before use).
SG_NEW          equ   ACT_TILE + 0xF0
sg_stub:
        ld    a,0xA0
        call  rm_set                ; the room page at 0xC000
        ld    hl,SG_NEW
        ld    b,16
sgs_z:  ld    (hl),0
        inc   hl
        djnz  sgs_z
        ld    hl,(P_ROOMOFF)        ; SG-LIST (K2a): the plane list's count
        ld    de,0xC000-11          ; at ROOM_OFF - 11 (tools/mkbank1.py),
        add   hl,de                 ; [m x (class, id lo, id hi)] below it
        ld    a,(hl)
        cp    0xFF
        jp    z,sgs_all             ; too many records: always rebuild (jp: the stub runs where assembled)
        or    a
        jr    z,sgs_cmp
        ld    b,a                   ; B = m
sgs_lp:
        dec   hl
        ld    d,(hl)                ; the id
        dec   hl
        ld    e,(hl)
        dec   hl
        push  hl
        push  bc
        ld    c,(hl)                ; C = the class
        ld    hl,OBJ_N-1            ; obj_ent's bound: an id past the table
        or    a                     ; is not drawn
        sbc   hl,de
        jr    c,sgs_nx
        ld    hl,OBJTAB
        add   hl,de
        bit   7,(hl)
        jr    z,sgs_nx              ; not drawn
        ld    a,c
        rrca
        rrca
        rrca
        and   0x1F
        ld    e,a
        ld    d,0
        ld    hl,SG_NEW
        add   hl,de
        ld    a,c
        and   7
        ld    b,a
        inc   b
        ld    a,0x80
sgs_b:  rlca
        djnz  sgs_b                 ; A = 1 << (class & 7)
        or    (hl)
        ld    (hl),a
sgs_nx:
        pop   bc
        pop   hl
        djnz  sgs_lp
sgs_cmp:
        ld    a,(RMR2_BASE)
        and   0xE7
        call  rm_set                ; (SG-LIST: block 1 never left - AC_OSIG)
        ld    hl,SG_NEW
        ld    de,AC_OSIG
        ld    bc,16 * 256           ; B = 16, C = the differences
sgs_c:  ld    a,(de)
        xor   (hl)
        or    c
        ld    c,a
        ld    a,(hl)
        ld    (de),a
        inc   hl
        inc   de
        djnz  sgs_c
        ld    a,c
        or    a
        ret
sgs_all:
        ld    a,(RMR2_BASE)
        and   0xE7
        call  rm_set
        or    1                     ; NZ
        ret
sg_stub_end:
        ent
        assert sg_stub_end - sg_stub <= 0xF0   ; below SG_NEW
dm_stub_p:
        disp  ACT_TILE
; AIRPORT-SLOW (2026-11-25): moved here from actor_b1.inc (block 1 space).
; copied to ACT_TILE and run there: relative jumps only.  A = 1 found
; (DM_X/Y/W/H = the record's cells), 0 = not in RES.  Back in config 0.
; DM-RESIDENT (2026-12-13): run in place in the ROM window (dm_b1's
; DM_RUN), E = the slot - no self-modified byte, so it is never copied.
dm_stub:
        ld    a,0xC4
        call  cfg_set               ; RES (bank 4) at 0x4000
        ld    hl,RES+0x14
        ld    b,(hl)                ; the record count
        ld    a,b
        add   a,a
        add   a,28
        ld    l,a
        ld    h,RES >> 8            ; HL = RES + 28 + 2n: the code offsets
        ; DRAWOBJ-SLOT (2026-12-10): dm_b1 passes the live slot (slot
        ; i = record i); 0xFF = the scan.  A slot: its record only (B =
        ; n - slot, the rank; C = 1), its id still checked - a miss there
        ; restarts as the scan.  The scan: C = 0 (never back to 0, n <= 35).
dms_sl: ld    a,e                   ; DM-RESIDENT (2026-12-13): the slot in E
        ld    c,0                   ; (the stub runs in the ROM window)
        cp    b
        jr    nc,dms_lp             ; 0xFF (or out of range): the scan
        inc   c
        ld    e,a
        add   a,a
        add   a,l
        ld    l,a                   ; HL = &offset[slot] (no carry: < 256)
        ld    a,b
        sub   e
        ld    b,a                   ; B = n - slot
dms_lp:
        ld    e,(hl)
        inc   hl
        ld    d,(hl)
        inc   hl
        push  hl
        ld    hl,RES + 4
        add   hl,de                 ; &record[4]: its id
        ld    de,(DM_ID)
        ld    a,(hl)
        cp    e
        jr    nz,dms_nx
        inc   hl
        ld    a,(hl)
        cp    d
        jr    nz,dms_nx
        inc   hl
        inc   hl                    ; &record[7]: the column
        ld    a,(DM_X)
        cp    0xFF
        jr    z,dms_rd              ; not moved
        ld    (hl),a
        inc   hl
        ld    a,(hl)
        and   0x80
        ld    c,a
        ld    a,(DM_Y)
        or    c
        ld    (hl),a                ; record[8]: the row (bit 7 kept)
        dec   hl
dms_rd:
        ld    a,(hl)
        ld    (DM_X),a
        inc   hl
        ld    a,(hl)
        and   0x7F
        ld    (DM_Y),a
        inc   hl
        ld    a,(hl)
        ld    (DM_W),a              ; record[9]: the width (cells)
        inc   hl
        inc   hl
        inc   hl
        inc   hl                    ; record[13]: the height (px & 0xF8)
        ld    a,(hl)
        and   0xF8
        rrca
        rrca
        rrca
        ld    (DM_H),a
        pop   hl
        ld    a,1
        jr    dms_x
dms_nx:
        pop   hl
        dec   c
        jr    z,dms_rs              ; the slot's record is not the id
        djnz  dms_lp
        xor   a
        jr    dms_x
dms_rs: ld    e,0xFF
        jr    dm_stub               ; again, as the scan
dms_x:
        push  af
        ld    a,0xC0
        call  cfg_set
        pop   af
        ret
dm_stub_end:
        ent
        assert dm_stub_end - dm_stub <= 0xF0      ; below GATE_OP / P0_TMP
rc_stub_p:
        disp  ACT_TILE
; AIRPORT-SLOW (2026-11-25): moved here from actor_b1.inc (block 1 space).
rc_stub:
        ld    a,16                  ; ROOM-COLOR-PENS (2026-11-27): the pens of
        ld    (DM_W),a              ; selectors 1 / 2 are pen_for[16] / [17]
        inc   a                     ; (their own pens where the header colour's
        ld    (DM_H),a              ; EGA colour is drawn elsewhere too -
                                    ; tools/make_split.py room_pens)
        ld    a,(ART_BANK)
        or    0xA0
        call  rm_set                ; the ART bank at 0x0000 (P_PAL, pen_for)
        ld    hl,(P_PAL)
        ld    de,PAL_RAM
        ld    bc,32
        ldir                        ; (again from PAL_RAM: onto itself)
        ld    hl,PAL_RAM
        ld    (P_PAL),hl
        ld    hl,RC_1               ; new 1 (RC_1) / old 1 (DM_W), then 2
        ld    b,2
rcs_lp:
        push  bc
        push  hl
        ld    a,(hl)
        and   0x0F
        ld    c,a                   ; C = the new colour (C64)
        push  hl
        ld    de,DM_W - RC_1
        add   hl,de
        ld    a,(hl)                ; 16 / 17 (DM_W / DM_H)
        pop   hl
        ld    e,a                   ; (always written: the pen may still hold
        ld    d,0                   ; an earlier re-ink of this RAM copy)
        ld    hl,(P_PENFOR)
        add   hl,de
        ld    a,(hl)                ; the pen it owns
        add   a,a
        ld    e,a
        ld    hl,PAL_RAM
        add   hl,de
        push  hl                    ; &PAL_RAM[pen]
        ld    e,c
        ld    hl,ACT_TILE + (rc_zak - rc_stub)
        add   hl,de
        ld    a,(hl)                ; the new EGA index
        add   a,a
        ld    e,a
        ld    hl,ACT_TILE + (rc_plus - rc_stub)
        add   hl,de
        pop   de
        ldi
        ldi                         ; the pen's new ink
rcs_nx:
        pop   hl
        inc   hl
        pop   bc
        djnz  rcs_lp
        ld    a,(RR_BLANK)
        or    a
        jr    nz,rcs_out            ; a black band: unblank copies P_PAL
        ld    a,(RMR2_BASE)
        and   0x07
        or    0xB8
        call  rm_set                ; the ASIC visible: inks 4-15 now (0-3:
        ld    hl,PAL_RAM + 8        ; at_room, each frame, from P_PAL)
        ld    de,ASIC_PAL + 8
        ld    bc,24
        ldir
rcs_out:
        ld    a,(RMR2_BASE)
        and   0xE7
        jp    rm_set                ; snd_b1's mapping again
rc_zak:         defb  0x00, 0x0F, 0x04, 0x03, 0x05, 0x02, 0x01, 0x0E
                defb  0x0C, 0x06, 0x0D, 0x08, 0x07, 0x0A, 0x09, 0x07
rc_plus:        defb  0x00, 0x00, 0x0A, 0x00, 0x00, 0x0A, 0x0A, 0x0A
                defb  0xA0, 0x00, 0xAA, 0x00, 0xA0, 0x05, 0xAA, 0x0A
                defb  0x55, 0x05, 0x5F, 0x05, 0x55, 0x0F, 0x5F, 0x0F
                defb  0xF5, 0x05, 0xFF, 0x05, 0xF5, 0x0F, 0xFF, 0x0F
rc_stub_end:
        ent
        assert rc_stub_end - rc_stub <= 0xF0      ; below GATE_OP / P0_TMP
op_stub_p:
        disp  ACT_TILE
; SUN-DOOR (2026-12-02): run at ACT_TILE by op_b1, after render_room has
; re-staged RES from ROM.  drawObject with an x,y moves an object (OBJXY;
; dm_b1 patches its RES record) - but the room's ENCD runs BEFORE the render
; (lr_core), so its moves landed on the previous room's record and the
; render then drew the object at its ROM place (room 23 / pseudo-room 207:
; 406, the sun doorway, at x 152 instead of 592).  Each record whose column /
; row differs from its slot's OBJXY (x / 8, y / 8) takes the live place; the
; columns of the old and new places are unioned into DM_X..DM_H (x0, y0, w,
; h cells; the band's whole height).  Only when OBJCNT is RES's record
; count (the live list is this room's).  A = 1 a record moved, 0 none.
; Back in config 0.  Clobbers IX.
op_stub:
        ld    hl,0x00FF
        ld    (DM_X),hl             ; union x0 = 0xFF, x1 = 0 (DM_X, DM_Y)
        ld    a,0xC4
        call  cfg_set               ; RES (bank 4) at 0x4000
        ld    a,(RES+0x14)
        ld    e,a                   ; E = the record count
        ld    a,0xC5
        call  cfg_set               ; bank 5: OBJXY / OBJCNT
        ld    a,(OBJCNT)
        cp    e
        jr    nz,ops_x
        ld    c,0                   ; C = the slot
ops_lp:
        ld    a,c
        cp    e
        jr    z,ops_x
        ld    a,0xC5
        call  cfg_set
        ld    l,c
        ld    h,0
        add   hl,hl
        add   hl,hl
        add   hl,hl
        push  de
        ld    de,OBJXY
        add   hl,de                 ; HL = &OBJXY[slot]: x(2) y(2)
        pop   de
        ld    a,(hl)
        inc   hl
        ld    d,(hl)
        srl   d
        rra
        srl   d
        rra
        srl   d
        rra
        ld    d,a                   ; D = x / 8
        inc   hl
        ld    a,(hl)
        rrca
        rrca
        rrca
        and   0x1F
        ld    b,a                   ; B = y / 8
        ld    a,0xC4
        call  cfg_set
        ld    a,e
        add   a,a
        add   a,28
        add   a,c
        add   a,c
        ld    l,a
        ld    h,RES >> 8            ; HL = RES + 28 + 2n + 2 slot
        ld    a,(hl)
        inc   hl
        ld    h,(hl)
        add   a,low RES
        ld    l,a
        ld    a,h
        adc   a,RES >> 8
        ld    h,a                   ; HL = the record
        push  hl
        pop   ix
        ld    a,d
        cp    (ix+7)                ; record[7]: the column
        jr    nz,ops_mv
        ld    a,(ix+8)
        and   0x7F
        cp    b                     ; record[8] & 0x7F: the row
        jr    z,ops_nx
ops_mv:
        ld    a,(ix+7)
        call  ops_u                 ; the old columns
        ld    (ix+7),d
        ld    a,(ix+8)
        and   0x80
        or    b
        ld    (ix+8),a              ; (bit 7, the parent state, kept)
        ld    a,d
        call  ops_u                 ; the new ones
ops_nx:
        inc   c
        jr    ops_lp
ops_x:
        ld    a,0xC0
        call  cfg_set
        ld    hl,(DM_X)             ; L = x0, H = x1
        ld    a,h
        sub   l
        ld    (DM_W),a
        ld    a,0
        ret   c                     ; x1 < x0: nothing moved (A = 0)
        ld    (DM_Y),a              ; rows 0..15: the band
        ld    a,16
        ld    (DM_H),a
        ld    a,1
        ret
; A = a column (cells), record[9] (IX) = the width -> unioned into DM_X
; (x0) / DM_Y (x1).  Clobbers A HL.
ops_u:
        ld    hl,DM_X
        cp    (hl)
        jr    nc,opu_1
        ld    (hl),a
opu_1:  inc   hl
        add   a,(ix+9)
        cp    (hl)
        ret   c
        ld    (hl),a
        ret
op_stub_end:
        ent
        assert op_stub_end - op_stub <= 0xF0      ; below GATE_OP / P0_TMP
        assert DM_Y == DM_X + 1 && DM_W == DM_X + 2 && DM_H == DM_X + 3
