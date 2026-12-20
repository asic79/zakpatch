; SPDX-FileCopyrightText: 2026 asic79
; SPDX-License-Identifier: GPL-3.0-or-later
; ==================== ACTOR-DRAW (2026-11-25): THE COSTUME SLOT
; The Zak DOS costumes (SCUMM v1, format 0x57), decoded and animated as the
; original engine does - the Python twin tools/slotmodel.py is the exact
; specification (checked instruction-level by tools/test_slotz80.py); it is
; built on tools/costume.py, itself checked against ScummVM's frames (S1)
; and animation (S2, [costanim]).  docs/ACTOR-SLOT.md is the contract;
; docs/HYPOTHESES.md ACTOR-DRAW the design.
;
; S3a: the animation starts are inferred from the state code (a new costume
; or the first call after a room change = showActor; a facing change =
; setDirection; walking starting / ending = the walk / stand frame).  S3b
; replaces the inference by the engine's event queue.
;
; Lives in BASE RAM BLOCK 1: code at SLOT_BASE (0x5000-0x5FFF), the per-actor
; records in the workspace (0x6B00-).  Entered in config 0 with the ASIC
; hidden, interrupts ON.  Preserves IX, IY and the alternate registers; the
; stack stays shallow (< 16 bytes).
;
; The costumes are read through the upper-ROM window (docs/ACTOR-SLOT.md
; section 8): the directory on cart page COST_PAGE, each resource whole in
; one page.  UROM_LIVE is saved on entry and put back on exit.

SLOT_INIT       equ   SLOT_BASE
SLOT_CHANGED    equ   SLOT_BASE+3
SLOT_DRAW       equ   SLOT_BASE+6
SLOT_EVENTS     equ   SLOT_BASE+9

CS_SL_COST_PAGE    equ   15                ; tools/mkcostpage.py (cost_syms.inc)
CS_SL_COST_DIR     equ   0xC000

; the per-actor record (64 bytes, actor n at SL_REC + (n-1)*64)
CS_SL_REC          equ   0x6B00            ; workspace: 12 x 64 = 0x6B00-0x6DFF
CS_R_COST          equ   0                 ; costume id (0 = none yet)
CS_R_FACE          equ   1                 ; facing code 0-3 (0, 90, 180, 270 deg)
CS_R_WALK          equ   2                 ; walking 0 / 1
CS_R_FRAME         equ   3                 ; the actor's _frame
CS_R_STOP          equ   4                 ; stopped limbs (bit i = limb i)
CS_R_DUE           equ   5                 ; a limb step is due (after a draw)
CS_R_COL           equ   6                 ; the actor's colour (EGA index)
CS_R_SHV           equ   7                 ; the picture last reported: valid,
CS_R_SHC           equ   8                 ; costume,
CS_R_SHM           equ   9                 ; mirrored,
CS_R_SHP           equ   10                ; 8 picture codes (0xFF = none),
                                        ; then 18-20 its 3 pens (S4)
CS_R_LASTP         equ   21                ; S3b: the pass it was last called in
CS_R_NPEND         equ   22                ; S3b: this pass's starts from the
CS_R_PEND          equ   56                ; events: count, 8 x [frame | 0x80 =
CS_SL_NPEND        equ   8                 ; skip when already that frame]
CS_R_LIMB          equ   24                ; 8 x [curpos (bit 7 hold), start,
                                        ;      end, frame]; 0xFF = none
CS_SL_COL_DEFAULT  equ   0                 ; ScummVM v1: _palette[n] starts at 0
CS_SL_MAXH         equ   80                ; S4: ACT_PIC's rows (the tall costumes)
CS_SL_SIG          equ   14                ; a picture: valid, costume, mirrored,
                                        ; 8 codes, the pens of pixel values 1-3
CS_SL_LIGHTS       equ   VARS + 2 * 12     ; VAR_CURRENT_LIGHTS (v1/v2: var 12);
                                        ; bit 3 = actors use their colours
CS_EXP0         equ   0x6F00            ; workspace: 2 pen-table sets for 2 colours,
CS_EXP1         equ   0x7300            ; 4 pages each - page k: a byte -> the pen
                                        ; of its pixel k (bits 7-6 = pixel 0)
; SLOT-CACHE (2026-12-17, owner: RAM bank 6 for it): composed pictures kept
; in bank 6 (config C6 at 0x4000, 0x4400-0x7FFF: RAM-TABLES - 0x4000-0x43FF is the effect player's) - entry e = ACT_PIC's 5 tiles at
; (CS_CA_HI + 5e) << 8; tags here: age (0 = empty, 255 = newest), the
; signature (cssl_pic), ACT_HDR, a spare.  A hit restores the picture with
; no decode.  The bank's copies go through c6_copy (C6_COPY: the script
; page's head) and ACT_TILE.  DEFINE SLOT_NOCACHE (tools/test_slotz80.py: a
; flat 64 KB) assembles the slot without it.
 ifdef  SLOT_NOCACHE
SLOT_CACHE      equ   0
 else
SLOT_CACHE      equ   1
 endif
 if     SLOT_CACHE
CS_CA_N         equ   12
CS_CA_TL        equ   20
CS_CA_TAG       equ   0x7700            ; workspace: 12 x 20 = 0x7700-0x77EF
CS_CA_HI        equ   0x44              ; SLOT-CACHE-FX: above the effect player's 0x4000-0x43FF (RAM-TABLES)
 endif
; SLOT-CACHE: the slot's zero-started scratch moved out of its code page into
; the free workspace page 0x6E00 (rule (a)); slot_init zeroes the page
cssl_pic        equ   0x6E00            ; CS_SL_SIG: the picture now
cssl_lpic       equ   0x6E10            ; the picture ACT_PIC holds (with cssl_lact)
cssl_list       equ   0x6E20            ; 48 B: 8 x [src lo, hi, w8, h, x, first line]
cssl_pen        equ   0x6E50            ; 4 B
cssl_mir        equ   0x6E54            ; then the draw's scratch bytes
cssl_c0         equ   0x6E55
cssl_c1         equ   0x6E56
cssl_y0         equ   0x6E57
cssl_y1         equ   0x6E58
cssl_any        equ   0x6E59
cssl_pass       equ   0x6E5A
cssl_xm         equ   0x6E5B
cssl_ym         equ   0x6E5C
cssl_w8         equ   0x6E5D
cssl_h          equ   0x6E5E
cssl_lx         equ   0x6E5F
cssl_ly         equ   0x6E60
cssl_lc         equ   0x6E61
cssl_src        equ   0x6E62            ; word
cssl_cx         equ   0x6E64
cssl_row0       equ   0x6E65
cssl_row        equ   0x6E66
cssl_cols       equ   0x6E67
cssl_line       equ   0x6E68
cssl_n          equ   0x6E69
cssl_rep        equ   0x6E6A
cssl_byte       equ   0x6E6B
cssl_in_a       equ   0x6E6C            ; the entry's A, then C, B (a word)
cssl_in_c       equ   0x6E6D
cssl_in_b       equ   0x6E6E
cssl_rec        equ   0x6E6F            ; word
cssl_urom       equ   0x6E71
cssl_base       equ   0x6E72            ; word
cssl_cmds       equ   0x6E74            ; word
cssl_fnew       equ   0x6E76
cssl_wnew       equ   0x6E77
cssl_od         equ   0x6E78
cssl_i          equ   0x6E79
cssl_fi         equ   0x6E7A
cssl_anim       equ   0x6E7B
cssl_hold       equ   0x6E7C
CS_LAZY         equ   0x6E7D            ; SLOT-STAGE: 0, or the bank-6 tile page
                                        ; of the picture a cache hit left there
                                        ; (ACT_PIC not restored: acm_get stages
                                        ; from bank 6, cssl_ca_mat restores)
cssl_ln         equ   0x6E80            ; pass 1's limb list: count,
cssl_lp         equ   0x6E81            ; (pass 2's pointer, word)
cssl_dirok      equ   0x6E83            ; slot_init: the costume directory is there
cssl_evon       equ   0x6E84            ; S3b: slot_events has run
cssl_evpass     equ   0x6E85            ; S3b: slot_events' pass count
cssl_rd         equ   0x6E86            ; S3b: the ring's next entry to read
cssl_talker     equ   0x6E87            ; ScummVM's _talkingActor
cssl_usetalk    equ   0x6E88            ; ScummVM's _useTalkAnims
cssl_evb        equ   0x6E89            ; slot_events' ring copy (word)
cssl_snap       equ   0x6E8B            ; and the core's snapshot (word)
cssl_ewho       equ   0x6E8D            ; the entry: who (then the actor)
cssl_ekind      equ   0x6E8E
cssl_earg       equ   0x6E8F
cssl_np         equ   0x6E90            ; slot_changed's pending count
cssl_pi         equ   0x6E91            ; and index
CS_WS           equ   0x6E00            ; the page slot_init zeroes (the blob's 0s)
 if     SLOT_CACHE
        assert CS_CA_TAG + CS_CA_N * CS_CA_TL <= 0x7900
        assert CS_CA_HI + 5 * CS_CA_N <= 0x80
        assert CS_CA_HI >= 0x44         ; SLOT-CACHE-FX: never the effect player's page
        assert (CS_CA_TAG & 0xFF) == 0 && CS_CA_TL == 20
 endif

slot_table:
        jp    slot_init
        jp    slot_changed
        jp    slot_draw
        jp    slot_events                 ; S3b (docs/ACTOR-SLOT.md section 13)

; ---------------------------------------------------------------- slot_init
; Out: HL = the 14 sprite pens (pens 2-15 = EGA 0-13, Plus format).
slot_init:
        ld    hl,CS_WS                  ; SLOT-CACHE: the moved variables zeroed
        ld    b,0                       ; first (256 bytes; the blob's 0s)
cssli_ws: ld    (hl),0
        inc   hl
        djnz  cssli_ws
        ld    a,1
cssli_lp:
        push  af
        call  cssl_rec_of
        ld    d,h
        ld    e,l
        ld    b,CS_R_LIMB
cssli_z:  ld    (hl),0
        inc   hl
        djnz  cssli_z
        ld    b,32
cssli_f:  ld    (hl),0xFF                 ; every limb: none
        inc   hl
        djnz  cssli_f
        ld    hl,CS_R_COL
        add   hl,de
        ld    (hl),CS_SL_COL_DEFAULT
        ld    hl,CS_R_LASTP
        add   hl,de
        ld    (hl),0xFE                 ; (the model's -2: never called)
        pop   af
        inc   a
        cp    13
        jr    nz,cssli_lp
        call  cssl_dircheck
        xor   a                         ; S3b: no events yet (the walk is then
        ld    (cssl_evon),a             ; read from the state code); the
        ld    (cssl_evpass),a           ; engine's talk state as ScummVM's
        ld    (cssl_talker),a           ; at start
        ld    (cssl_usetalk),a
        ld    a,EVQ & 0xFF
        ld    (cssl_rd),a               ; the ring read from its first entry
 if     SLOT_CACHE
        ld    hl,CS_CA_TAG              ; SLOT-CACHE: every tag empty
        ld    b,CS_CA_N * CS_CA_TL
cssli_ca: ld    (hl),0
        inc   hl
        djnz  cssli_ca
 endif
        ld    hl,cssl_pens
        ret

; ------------------------------------------------------------- slot_events
; S3b: once a pass, before any slot_changed.  In: HL = a copy of the
; engine's event ring (from EVQ_P: [next-entry address lo, hi], then the
; entries at offset 2 + (address - EVQ)), DE = the core's snapshot (room,
; camera, blank, 0, then per actor 8 bytes: room x y visible moving facing
; costume mask).  Every entry since the last call: COLOUR sets the
; actor's colour; CHORE / WALK / TALK / STOPTALK leave starts in the
; actors' records for slot_changed (ScummVM's rules: tools/slotmodel.py).
slot_events:
        ld    (cssl_evb),hl
        ld    (cssl_snap),de
        ld    a,1
        ld    (cssl_evon),a
        ld    hl,cssl_evpass
        inc   (hl)
        ld    a,1                       ; every actor: no starts yet
csev_z: push  af
        call  cssl_rec_of
        ld    de,CS_R_NPEND
        add   hl,de
        ld    (hl),0
        pop   af
        inc   a
        cp    13
        jr    nz,csev_z
        ld    hl,(cssl_evb)             ; the engine's pointer: in the ring, on
        ld    a,(hl)                    ; an entry - else nothing is read
        sub   EVQ & 0xFF
        ret   c
        cp    3 * EVQ_N
        ret   nc
csev_3: sub   3
        jr    nc,csev_3
        inc   a
        inc   a
        inc   a
        ret   nz
        inc   hl
        ld    a,(hl)
        cp    EVQ >> 8
        ret   nz
csev_l: ld    hl,(cssl_evb)
        ld    a,(cssl_rd)
        cp    (hl)                      ; caught up with the engine
        ret   z
        sub   EVQ & 0xFF
        add   a,2
        ld    e,a
        ld    d,0
        add   hl,de
        ld    a,(hl)
        ld    (cssl_ewho),a
        inc   hl
        ld    a,(hl)
        ld    (cssl_ekind),a
        inc   hl
        ld    a,(hl)
        ld    (cssl_earg),a
        ld    a,(cssl_rd)               ; the next entry
        add   a,3
        cp    (EVQ + 3 * EVQ_N) & 0xFF
        jr    c,csev_r
        ld    a,EVQ & 0xFF
csev_r: ld    (cssl_rd),a
        ld    a,(cssl_ekind)
        cp    3
        jr    nc,csev_k3
        ld    a,(cssl_ewho)             ; CHORE / WALK: who = the record's
        ld    c,a                       ; low byte -> the actor
        ld    b,12
csev_m: ld    a,b                       ; (ACTORS + 24 n) & 0xFF, distinct
        add   a,a                       ; for n = 1-12
        add   a,b
        add   a,a
        add   a,a
        add   a,a
        add   a,ACTORS & 0xFF
        cp    c
        jr    z,csev_mf
        djnz  csev_m
        jp    csev_l                    ; no actor: ignored
csev_mf:
        ld    a,b
        ld    (cssl_ewho),a
        call  cssl_inroom
        jp    nz,csev_l
        ld    a,(cssl_ekind)
        cp    1
        ld    a,(cssl_earg)             ; CHORE: the frame
        jr    z,csev_p
        or    a                         ; WALK: the walk frame (0), skipped when
        ld    a,0                       ; already walking - unless the facing
        jr    nz,csev_p                 ; differs
        ld    a,0x80
csev_p: call  cssl_pend
        jp    csev_l
csev_k3:
        jr    nz,csev_k4
        ld    a,(cssl_ewho)             ; COLOUR
        dec   a
        cp    12
        jr    nc,csev_l
        inc   a
        call  cssl_rec_of
        ld    de,CS_R_COL
        add   hl,de
        ld    a,(cssl_earg)
        ld    (hl),a
        jp    csev_l
csev_k4:
        cp    4
        jr    nz,csev_k5
        ld    a,(cssl_ewho)             ; TALK (actor or 0xFF, keep-text)
        inc   a
        jr    nz,csev_ta
        ld    a,(cssl_earg)             ; 0xFF: no talker
        or    a
        call  z,cssl_stopanim
        ld    a,0xFF
        ld    (cssl_talker),a
        jp    csev_l
csev_ta:
        call  cssl_inroom
        jp    nz,csev_l
        ld    a,(cssl_earg)
        or    a
        call  z,cssl_stopanim
        ld    a,(cssl_ewho)
        ld    (cssl_talker),a
        ld    a,1
        ld    (cssl_usetalk),a
        ld    a,5 + 0x80                ; the talk-start frame, unless already
        call  cssl_pend
        jp    csev_l
csev_k5:
        cp    5
        call  z,cssl_stopanim           ; STOPTALK
        jp    csev_l

; stopTalk's animation half: the talker (an actor) in the current room that
; uses the talk animations gets its talk-stop frame; no talker after
cssl_stopanim:
        ld    a,(cssl_ewho)             ; (the entry's actor kept for the caller)
        push  af
        call  cssa_go
        pop   af
        ld    (cssl_ewho),a
        ret
cssa_go:
        ld    a,(cssl_talker)
        or    a
        ret   z
        cp    0x80
        jr    nc,cssa_x
        ld    (cssl_ewho),a
        call  cssl_inroom
        jr    nz,cssa_x
        ld    a,(cssl_usetalk)
        or    a
        jr    z,cssa_x
        xor   a
        ld    (cssl_usetalk),a
        ld    a,4 + 0x80
        call  cssl_pend
cssa_x: ld    a,0xFF
        ld    (cssl_talker),a
        ret

; cssl_ewho (1-12, else not) in the current room?  Z = yes.
cssl_inroom:
        ld    a,(cssl_ewho)
        dec   a
        cp    12
        jr    nc,cssi_no
        add   a,a
        add   a,a
        add   a,a
        add   a,4
        ld    hl,(cssl_snap)
        ld    e,a
        ld    d,0
        add   hl,de
        ld    a,(hl)                    ; the actor's room
        ld    hl,(cssl_snap)
        cp    (hl)                      ; the current room
        ret
cssi_no:
        or    1                         ; NZ
        ret

; A = a start (frame | 0x80 = skip if already) for actor cssl_ewho
cssl_pend:
        ld    c,a
        ld    a,(cssl_ewho)
        call  cssl_rec_of
        ld    de,CS_R_NPEND
        add   hl,de
        ld    a,(hl)
        cp    CS_SL_NPEND
        ret   nc                        ; full: dropped
        inc   (hl)
        ld    de,CS_R_PEND - CS_R_NPEND
        add   hl,de
        add   a,l
        ld    l,a
        jr    nc,csp_h
        inc   h
csp_h:  ld    (hl),c
        ret

; The costume directory present?  (Carts built without the costume pages -
; the gate carts - hold other data on pages 14 / 15.)  Valid: entry 0 is
; 0, 0, 0; every entry names page 0 (none), 14 or 15, and a page entry's
; address lies in the window (>= 0xC000); at least one costume.  Not valid:
; cssl_dirok = 0 and every costume is "none" (slot_changed answers 0xFF).
cssl_dircheck:
        xor   a
        ld    (cssl_dirok),a
        ld    a,1
        call  cssl_enter                ; (UROM_LIVE saved)
        ld    a,0x80+CS_SL_COST_PAGE
        call  cssl_page
        ld    hl,CS_SL_COST_DIR
        ld    a,(hl)
        inc   hl
        or    (hl)
        inc   hl
        or    (hl)
        inc   hl
        jr    nz,csdc_x
        ld    bc,36 << 8                ; B = entries 1-36, C = costumes seen
csdc_l: ld    a,(hl)
        inc   hl
        inc   hl
        or    a
        jr    z,csdc_n
        cp    14
        jr    z,csdc_p
        cp    15
        jr    nz,csdc_x
csdc_p: ld    a,(hl)                    ; the address's high byte
        cp    0xC0
        jr    c,csdc_x
        inc   c
csdc_n: inc   hl
        djnz  csdc_l
        ld    a,c
        or    a
        jr    z,csdc_x
        ld    a,1
        ld    (cssl_dirok),a
csdc_x: jp    cssl_leave

; HL = the record of actor A (1-12)
cssl_rec_of:
        dec   a
        ld    l,a
        ld    h,0
        add   hl,hl
        add   hl,hl
        add   hl,hl
        add   hl,hl
        add   hl,hl
        add   hl,hl
        ld    de,CS_SL_REC
        add   hl,de
        ret

; ------------------------------------------------------------- slot_changed
; In: A = actor, B = costume, C = state.  Out: A = 0 / 1 / 0xFF.
slot_changed:
        ld    (cssl_in_c),bc
        call  cssl_enter                  ; the record, UROM saved
        ; 1. the previous pass's step
        ld    hl,(cssl_rec)
        ld    de,CS_R_DUE
        add   hl,de
        ld    a,(hl)
        ld    (hl),0
        or    a
        jr    z,csslc_ev
        ld    hl,(cssl_rec)
        ld    a,(hl)                    ; R_COST
        call  cssl_select
        call  nc,cssl_step_all
csslc_ev:
        ; 2. this pass's starts, in ScummVM's order (tools/slotmodel.py):
        ;    showActor; the engine's events (S3b); the facing; (S3a only)
        ;    walking from the state code
        ld    a,(cssl_in_c)               ; C
        and   3
        ld    (cssl_fnew),a
        ld    a,(cssl_in_c)
        rrca
        rrca
        and   1
        ld    (cssl_wnew),a
        ld    hl,(cssl_rec)               ; S3b: called in the previous pass?
        ld    de,CS_R_LASTP
        add   hl,de
        ld    a,(cssl_evpass)
        ld    c,(hl)
        ld    (hl),a
        dec   a
        sub   c                         ; 0: yes
        ld    c,a
        ld    hl,(cssl_rec)
        ld    a,(cssl_evon)
        or    a
        jr    z,csslc_s3a               ; (S3a: no such rule)
        ld    a,c
        or    a
        jr    nz,csslc_show             ; a pass missed: shown again
csslc_s3a:
        ld    a,(cssl_in_b)
        cp    (hl)                      ; a new costume?
        jr    nz,csslc_show
        ld    a,(cssl_in_c)
        rla                             ; bit 7: the first call after a room change
        jr    c,csslc_show
        ld    a,(hl)
        call  cssl_select
        jp    c,csslc_nost
        jr    csslc_pend
csslc_show:                               ; showActor: reset; stand, init, talk-stop
        ld    a,(cssl_in_b)
        ld    (hl),a                    ; R_COST
        inc   hl
        ld    a,(cssl_fnew)
        ld    (hl),a                    ; R_FACE
        inc   hl
        ld    (hl),0                    ; R_WALK
        ld    hl,(cssl_rec)
        ld    de,CS_R_STOP
        add   hl,de
        ld    (hl),0
        ld    hl,(cssl_rec)
        ld    de,CS_R_LIMB
        add   hl,de
        ld    b,32
csslc_r:  ld    (hl),0xFF
        inc   hl
        djnz  csslc_r
        ld    a,(cssl_in_b)
        call  cssl_select
        jr    c,csslc_nost
        ld    a,1
        call  cssl_start                  ; stand
        ld    a,2
        call  cssl_start                  ; init
        ld    a,4
        call  cssl_start                  ; talk stop
csslc_pend:                               ; S3b: this actor's starts from the events
        ld    hl,(cssl_rec)
        ld    de,CS_R_NPEND
        add   hl,de
        ld    a,(hl)
        or    a
        jr    z,csslc_face
        ld    (cssl_np),a
        xor   a
        ld    (cssl_pi),a
csslc_pl:
        ld    hl,(cssl_rec)
        ld    de,CS_R_PEND
        add   hl,de
        ld    a,(cssl_pi)
        add   a,l
        ld    l,a
        jr    nc,csslc_ph
        inc   h
csslc_ph:
        ld    a,(hl)                    ; frame | 0x80: skip when the actor's
        ld    c,a                       ; frame is already that one
        and   0x7F
        ld    b,a
        bit   7,c
        jr    z,csslc_pgo
        ld    hl,(cssl_rec)
        inc   hl
        inc   hl
        inc   hl                        ; R_FRAME
        cp    (hl)
        jr    z,csslc_pnx
csslc_pgo:
        ld    a,b
        call  cssl_start
csslc_pnx:
        ld    hl,cssl_pi
        inc   (hl)
        ld    a,(cssl_np)
        cp    (hl)
        jr    nz,csslc_pl
csslc_face:
        ld    a,(cssl_fnew)
        call  cssl_set_facing
        ld    a,(cssl_evon)             ; S3a (no events yet): walking from
        or    a                         ; the state code
        jr    nz,csslc_nost
        ld    hl,(cssl_rec)
        inc   hl
        inc   hl                        ; R_WALK
        ld    a,(cssl_wnew)
        cp    (hl)
        jr    z,csslc_nost
        ld    (hl),a
        or    a
        ld    a,0                       ; the walk frame (0) ...
        jr    nz,csslc_w
        inc   a                         ; ... or the stand frame (1)
csslc_w:  call  cssl_start
csslc_nost:
        ld    hl,(cssl_rec)             ; the starts are used up
        ld    de,CS_R_NPEND
        add   hl,de
        ld    (hl),0
csslc_due:
        ld    hl,(cssl_rec)
        ld    de,CS_R_DUE
        add   hl,de
        ld    (hl),1
        ; 3. the result: the picture against the one reported last
        ld    a,(cssl_in_b)
        call  cssl_select
        ld    a,0xFF
        jp    c,cssl_leave
        call  cssl_picture                ; sl_pic = this picture
        ld    a,(UROM_LIVE)             ; PERF-SLOTPIC: slot_draw's for this
        ld    (cssl_dpg),a              ; actor (the selection, cssl_pic,
        ld    a,(cssl_in_a)             ; cssl_pv) until the next cssl_enter
        ld    (cssl_dok),a
        ld    hl,(cssl_rec)
        ld    de,CS_R_SHV
        add   hl,de
        ld    de,cssl_pic
        ld    b,CS_SL_SIG
        xor   a
csslc_cmp:
        ld    a,(de)
        cp    (hl)
        jr    nz,csslc_diff
        inc   hl
        inc   de
        djnz  csslc_cmp
        xor   a
        jp    cssl_leave
csslc_diff:
        ld    hl,(cssl_rec)               ; store it
        ld    de,CS_R_SHV
        add   hl,de
        ex    de,hl
        ld    hl,cssl_pic
        ld    bc,CS_SL_SIG
        ldir
        ld    a,1
        jp    cssl_leave

; sl_picture: sl_pic = [1, costume, mirrored, 8 codes] (the costume selected)
cssl_picture:
        ld    hl,(cssl_rec)
        inc   hl
        ld    a,(hl)                    ; R_FACE
        sub   3
        ld    a,0
        jr    nz,csslp_m
        inc   a
csslp_m:  ld    (cssl_pic+2),a
        call  cssl_pens3                ; the pens: part of the picture (S4)
        ld    hl,cssl_pv+1
        ld    de,cssl_pic+11
        ld    bc,3
        ldir
        ld    a,1
        ld    (cssl_pic),a
        ld    a,(cssl_in_b)
        ld    (cssl_pic+1),a
        ld    hl,(cssl_rec)
        ld    de,CS_R_STOP
        add   hl,de
        ld    a,(hl)
        ld    (cssl_stp),a
        ld    hl,(cssl_rec)
        ld    de,CS_R_LIMB
        add   hl,de
        ld    de,cssl_pic+3
        ld    b,8
csslp_l:  ld    a,(cssl_stp)
        rrca
        ld    (cssl_stp),a
        ld    a,(hl)                    ; curpos
        jr    c,csslp_none                ; stopped
        cp    0xFF
        jr    z,csslp_st
        and   0x7F
        push  hl
        ld    hl,(cssl_cmds)
        add   a,l
        ld    l,a
        jr    nc,csslp_c
        inc   h
csslp_c:  ld    a,(hl)
        pop   hl
        and   0x7F
        cp    0x7B
        jr    nz,csslp_st
csslp_none:
        ld    a,0xFF
csslp_st: ld    (de),a
        inc   de
        inc   hl
        inc   hl
        inc   hl
        inc   hl
        djnz  csslp_l
        ret

; A = limb -> A = its picture code (0xFF = nothing drawn); keeps C
cssl_code_of:
        ld    b,a
        call  cssl_limb                   ; HL = &limb, curpos in A
        cp    0xFF
        ret   z
        push  af
        ld    hl,(cssl_rec)
        ld    de,CS_R_STOP
        add   hl,de
        ld    a,(hl)
        inc   b
csslco_b: rrca
        djnz  csslco_b                    ; carry = the limb's stopped bit
        jr    c,csslco_none
        pop   af
        and   0x7F
        call  cssl_cmd                    ; A = animCmds[A]
        and   0x7F
        cp    0x7B
        ret   nz
        ld    a,0xFF
        ret
csslco_none:
        pop   af
        ld    a,0xFF
        ret

; A = limb (0-7) -> HL = &its 4 bytes, A = curpos.  Keeps B, C.
cssl_limb:
        add   a,a
        add   a,a
        add   a,CS_R_LIMB
        ld    e,a
        ld    d,0
        ld    hl,(cssl_rec)
        add   hl,de
        ld    a,(hl)
        ret

; A = an animCmds index -> A = the command byte.  Keeps BC.
cssl_cmd:
        ld    hl,(cssl_cmds)
        add   a,l
        ld    l,a
        jr    nc,csslcm
        inc   h
csslcm:   ld    a,(hl)
        ret

; ---------------------------------------------------------------- the frame
; A = frame (0 walk, 1 stand, 2 init, 4 talk stop): startAnimActor - every
; limb decoded with anim = old dir + frame * 4; the actor's _frame = frame.
cssl_start:
        push  af
        ld    b,a
        ld    hl,(cssl_rec)
        inc   hl
        ld    a,(hl)                    ; R_FACE
        call  cssl_olddir
        ld    c,a
        ld    a,b
        add   a,a
        add   a,a
        add   a,c
        call  cssl_decode
        pop   af
        ld    hl,(cssl_rec)
        inc   hl
        inc   hl
        inc   hl
        ld    (hl),a                    ; R_FRAME
        ret

; S4: the pens of pixel values 1-3 -> cssl_pv+1..3, cssl_pvkey (ScummVM's
; v1 renderer): actors use colours (VAR_CURRENT_LIGHTS bit 3) - skin EGA 8,
; the actor's colour, black; else (a dark room) black, EGA 11, EGA 11.
cssl_pens3:
        ld    a,(CS_SL_LIGHTS)
        and   8
        jr    z,csp3_dark
        ld    a,(cssl_egapen+8)
        ld    (cssl_pv+1),a
        ld    a,(cssl_egapen+0)
        ld    (cssl_pv+3),a
        ld    hl,(cssl_rec)
        ld    de,CS_R_COL
        add   hl,de
        ld    a,(hl)
        and   15
        ld    hl,cssl_egapen
        add   a,l
        ld    l,a
        jr    nc,csp3_h
        inc   h
csp3_h: ld    a,(hl)
        ld    (cssl_pv+2),a
        ld    (cssl_pvkey),a
        ret
csp3_dark:
        ld    a,(cssl_egapen+0)
        ld    (cssl_pv+1),a
        ld    a,(cssl_egapen+11)
        ld    (cssl_pv+2),a
        ld    (cssl_pv+3),a
        or    0x80
        ld    (cssl_pvkey),a
        ret

; A = facing code -> A = the old direction (3, 1, 2, 0)
cssl_olddir:
        ld    hl,cssl_old
        add   a,l
        ld    l,a
        jr    nc,csslod
        inc   h
csslod:   ld    a,(hl)
        ret

; A = the new facing code: setDirection (v1/v2: each limb's frame again in
; the new direction, the actor's _frame follows)
cssl_set_facing:
        ld    hl,(cssl_rec)
        inc   hl
        cp    (hl)
        ret   z
        ld    (hl),a                    ; R_FACE
        call  cssl_olddir
        ld    (cssl_od),a
        xor   a
        ld    (cssl_fi),a
csslf_l:  ld    a,(cssl_fi)
        call  cssl_limb
        inc   hl
        inc   hl
        inc   hl
        ld    a,(hl)                    ; frame[i]
        cp    0xFF
        jr    z,csslf_n
        ld    b,a
        and   3
        ld    c,a
        ld    a,(cssl_od)
        cp    c
        jr    nz,csslf_d
        ld    a,b
        srl   a
        srl   a
        ld    c,a
        ld    hl,(cssl_rec)
        inc   hl
        inc   hl
        inc   hl
        ld    a,(hl)                    ; R_FRAME
        cp    c
        jr    z,csslf_n
csslf_d:  ld    a,b
        srl   a
        srl   a                         ; vald >>= 2
        ld    hl,(cssl_rec)
        inc   hl
        inc   hl
        inc   hl
        ld    (hl),a                    ; _frame = vald
        add   a,a
        add   a,a
        ld    c,a
        ld    a,(cssl_od)
        add   a,c
        call  cssl_decode
csslf_n:  ld    a,(cssl_fi)
        inc   a
        ld    (cssl_fi),a
        cp    8
        jr    nz,csslf_l
        ret

; A = anim: costumeDecodeData (every limb in the definition's mask).
; DECODE-FAST (K1b, 2026-12-11): the limb loop in registers - C = the
; mask, B = the limb's stop bit (1 << i), DE = the limb's 4 bytes, HL =
; the definition; the same writes in the same order as before.
cssl_decode:
        ld    (cssl_anim),a
        ld    b,a
        ld    hl,(cssl_base)              ; numAnim = res[4] = B[0]
        ld    a,(hl)
        cp    b
        ret   c                         ; anim > numAnim
        ld    a,b
        add   a,a                       ; anim * 2 (anim <= 127)
        ld    e,a
        ld    d,0
        add   hl,de
        ld    e,20                      ; res[24 + 2*anim] = B + 20 + 2*anim
        add   hl,de
        ld    e,(hl)
        inc   hl
        ld    d,(hl)
        ld    a,d
        or    e
        ret   z                         ; no definition
        ld    hl,(cssl_base)
        add   hl,de                     ; HL = the definition
        ld    c,(hl)                    ; C = the mask
        inc   hl
        push  hl
        ld    hl,(cssl_rec)
        ld    de,CS_R_LIMB
        add   hl,de
        ex    de,hl                     ; DE = limb 0's 4 bytes
        pop   hl
        ld    b,1                       ; limb 0's stop bit
cssld_l:  ld    a,c
        or    a
        ret   z
        sla   c
        jr    nc,cssld_n                  ; this limb not in the mask
        ld    a,(hl)                    ; j
        inc   hl
        cp    0xFF
        jr    nz,cssld_j
        ex    de,hl                     ; j = none: curpos none, start 0,
        ld    (hl),0xFF                 ; frame = anim
        inc   hl
        ld    (hl),0
        inc   hl
        inc   hl
        ld    a,(cssl_anim)
        ld    (hl),a
        dec   hl
        dec   hl
        dec   hl
        ex    de,hl
        jr    cssld_n
cssld_j:  push  bc
        ld    b,a                       ; B = j
        ld    c,(hl)                    ; C = extra
        inc   hl
        push  hl
        ld    hl,(cssl_cmds)            ; animCmds[j]
        add   a,l
        ld    l,a
        jr    nc,cssld_c
        inc   h
cssld_c:  ld    a,(hl)
        cp    0x7A
        jr    z,cssld_go
        cp    0x79
        jr    z,cssld_stop
        ld    h,d
        ld    l,e
        ld    a,c
        rla
        ld    a,b
        jr    nc,cssld_nh
        or    0x80                      ; hold at the end
cssld_nh: ld    (hl),a                    ; curpos
        inc   hl
        ld    (hl),b                    ; start
        inc   hl
        ld    a,c
        and   0x7F
        add   a,b
        ld    (hl),a                    ; end
        inc   hl
        ld    a,(cssl_anim)
        ld    (hl),a                    ; frame
        pop   hl
        pop   bc
cssld_n:  inc   de
        inc   de
        inc   de
        inc   de
        rlc   b                         ; the next limb's stop bit
        jr    cssld_l
cssld_go: pop   hl
        pop   bc
        push  hl
        call  cssld_stp
        ld    a,b
        cpl
        and   (hl)
        ld    (hl),a                    ; stopped &= ~bit
        pop   hl
        jr    cssld_n
cssld_stop:
        pop   hl
        pop   bc
        push  hl
        call  cssld_stp
        ld    a,b
        or    (hl)
        ld    (hl),a                    ; stopped |= bit
        pop   hl
        jr    cssld_n

; -> HL = &R_STOP; keeps BC, DE
cssld_stp:
        push  de
        ld    hl,(cssl_rec)
        ld    de,CS_R_STOP
        add   hl,de
        pop   de
        ret

; increaseAnims: every live limb one step (0x7C / 0x78 counters skipped).
; HL walks the limbs; DE = animCmds; per limb B = the hold bit, C = i.
cssl_step_all:
        ld    hl,(cssl_rec)
        ld    de,CS_R_LIMB
        add   hl,de
        ld    de,(cssl_cmds)
        ld    a,8
cssls_l:  ld    (cssl_cnt),a
        ld    a,(hl)                    ; curpos
        cp    0xFF
        jr    z,cssls_n
        ld    b,a
        and   0x7F
        ld    c,a                       ; i
        ld    a,b
        and   0x80
        ld    b,a                       ; the hold bit
        inc   hl                        ; -> start
cssls_t:  inc   hl                        ; -> end
        ld    a,b
        or    a
        ld    a,c
        jr    nz,cssls_h
        cp    (hl)
        dec   hl                        ; -> start
        jr    nc,cssls_wrap               ; i >= end: back to start
        inc   c
        jr    cssls_c
cssls_wrap:
        ld    c,(hl)
        jr    cssls_c
cssls_h:  cp    (hl)
        dec   hl
        jr    z,cssls_c                   ; held at the end
        inc   c
cssls_c:  push  hl                        ; nc = animCmds[i]
        ld    a,c
        ld    l,a
        ld    h,0
        add   hl,de
        ld    a,(hl)
        pop   hl
        cp    0x7C
        jr    z,cssls_sk
        cp    0x78
        jr    nz,cssls_set
cssls_sk: ld    a,(hl)                    ; start != end: a counter, step on
        inc   hl
        cp    (hl)
        dec   hl
        jr    nz,cssls_t
cssls_set:
        dec   hl                        ; -> curpos
        ld    a,c
        or    b
        ld    (hl),a
cssls_n:  inc   hl
        inc   hl
        inc   hl
        inc   hl
        ld    a,(cssl_cnt)
        dec   a
        jr    nz,cssls_l
        ret

; ---------------------------------------------------------------- slot_draw
; In: A = actor (B, C as slot_changed).  Out: ACT_HDR, ACT_PIC.
slot_draw:
        ld    (cssl_in_c),bc
        ld    hl,cssl_dok               ; PERF-SLOTPIC: slot_changed's last
        cp    (hl)                      ; call was this actor's (the core
        push  af                        ; draws right after it)
        call  cssl_enter
        ld    hl,(cssl_rec)
        ld    a,(hl)
        ld    (cssl_in_b),a             ; (the picture uses this record's costume)
        pop   af
        jr    nz,sdr_sel
        ld    a,(cssl_in_b)             ; its selection: the same costume
        ld    (cssl_selid),a
        xor   a
        ld    (cssl_selok),a
        ld    a,(cssl_dpg)
        call  cssl_page
        jr    sdr_pic                   ; its picture: cssl_pic / cssl_pv kept
sdr_sel:
        call  cssl_select
        jr    c,sdr_none
        ; ACT_PIC still holds this actor's picture (the core redraws on moves
        ; too): nothing to compose
        call  cssl_picture              ; cssl_pic = the picture now (+ pens)
sdr_pic:
        ld    a,(cssl_in_a)
        ld    hl,cssl_lact
        cp    (hl)
        jr    nz,sdr_new
        ld    hl,cssl_lpic
        ld    de,cssl_pic
        ld    b,CS_SL_SIG
sdr_cmp:
        ld    a,(de)
        cp    (hl)
        jr    nz,sdr_new
        inc   hl
        inc   de
        djnz  sdr_cmp
        jp    cssl_leave                ; the same picture: ACT_HDR / ACT_PIC kept
sdr_new:
        ld    a,(cssl_in_a)             ; this one becomes the buffer's picture
        ld    (cssl_lact),a
        ld    hl,cssl_pic
        ld    de,cssl_lpic
        ld    bc,CS_SL_SIG
        ldir
 if     SLOT_CACHE
        call  cssl_ca_get               ; SLOT-CACHE: stored? ACT_HDR, the
        jp    nc,cssl_leave             ; tiles and the area restored
 endif
        ld    hl,ACT_HDR
        ld    (hl),0
        inc   hl
        ld    (hl),0                    ; nothing yet
        ; the pens (cssl_picture set cssl_pv)
        call  cssl_exp                  ; the pen tables for these pens
        ld    hl,(cssl_rec)
        inc   hl
        ld    a,(hl)
        sub   3
        ld    a,0
        jr    nz,cssdr_m
        inc   a
cssdr_m:  ld    (cssl_mir),a
        jr    sdr_go
sdr_none:
        ld    hl,ACT_HDR
        ld    (hl),0
        inc   hl
        ld    (hl),0
        xor   a
        ld    (cssl_lact),a             ; the buffer: nobody's
        jp    cssl_leave
sdr_go:
        ; pass 1: the box (columns of 8 art px, lines; the actor's column in)
        xor   a
        ld    (cssl_c0),a                 ; min column (<= 0)
        ld    a,0x80
        ld    (cssl_c1),a                 ; max column (signed; -128 = none)
        ld    (cssl_y0),a                 ; ymin - set on the first limb
        ld    (cssl_y1),a                 ; ymax (-128 = none yet)
        ld    a,0
        ld    (cssl_any),a
        ld    (cssl_ln),a
        ld    a,1
        ld    (cssl_pass),a
        call  cssl_limbs
        ld    a,(cssl_any)
        or    a
        jp    z,cssl_leave                ; nothing to draw
        ld    a,(cssl_c0)                 ; columns: c1 at most c0 + 3
        add   a,3
        ld    b,a
        ld    a,(cssl_c1)
        sub   b
        jp    m,cssdr_w
        ld    a,b
        ld    (cssl_c1),a
cssdr_w:  ld    a,(cssl_c0)
        ld    b,a
        ld    a,(cssl_c1)
        sub   b
        inc   a
        add   a,a
        add   a,a
        ld    (ACT_HDR),a               ; width
        ld    a,(cssl_y0)
        ld    b,a
        ld    a,(cssl_y1)
        sub   b
        inc   a                         ; height (lines)
        cp    CS_SL_MAXH+1
        jr    c,cssdr_h
        ld    a,CS_SL_MAXH
cssdr_h:  ld    (ACT_HDR+1),a
        ld    b,a
        ld    a,(cssl_c0)
        neg
        add   a,a
        add   a,a
        ld    (ACT_HDR+2),a             ; anchor x
        ld    a,(cssl_y0)
        neg
        ld    (ACT_HDR+3),a             ; anchor y
        call  cssl_stale                ; ACT_PIC outside width x height: 0
        ld    a,(ACT_HDR)               ; clear the width used, each row:
        ld    c,a                       ; jump into 16 x "ld (hl),a : inc l"
        ld    a,16
        sub   c
        add   a,a
        ld    e,a
        ld    d,0
        ld    hl,cssdr_z16
        add   hl,de
        ld    (cssdr_jp+1),hl             ; the entry for this width
        ld    a,(ACT_HDR+1)
        ld    b,a                       ; B = the rows (height, 1-64)
        ld    hl,ACT_PIC
        ld    de,16
        xor   a
cssdr_row:
        push  hl                        ; (inc l stays in the row: rows are
cssdr_jp: jp    cssdr_z16                   ; 16-aligned, the width <= 16)
cssdr_z16:
        rept  16
        ld    (hl),a
        inc   l
        endr
        pop   hl
        add   hl,de                     ; the next row (carry-safe)
        djnz  cssdr_row
        xor   a
        ld    (cssl_pass),a
        push  ix
        push  iy
        call  cssl_paintall               ; pass 2: the pixels, from the list
        pop   iy
        pop   ix
 if     SLOT_CACHE
        call  cssl_ca_put                 ; SLOT-CACHE: kept for its next use
 endif
        jp    cssl_leave

; The contract (docs/ACTOR-SLOT.md section 6): ACT_PIC is 0 outside width
; x height within the picture's tiles (rows below height rounded up to 16,
; all 16 columns) - the core copies whole tiles.  Pixels can only linger in
; the area written before and not cleaned since (cssl_dw x cssl_dh, which
; only grows): zero its columns width .. dw-1 in rows below min(height, dh),
; and its rows height .. min(tiles, dh)-1; rows past the tiles stay as they
; are (the core does not read them).
cssl_stale:
        ld    a,(ACT_HDR+1)
        ld    b,a                       ; B = height
        add   a,15
        and   0xF0
        ld    (cssl_tr),a               ; the tile rows
        ld    a,(cssl_dh)
        cp    b
        jr    c,csst_m
        ld    a,b
csst_m: ld    c,a                       ; C = min(height, dh)
        ld    a,(ACT_HDR)
        ld    e,a                       ; E = width
        ld    a,(cssl_dw)
        sub   e
        jr    c,csst_rows
        jr    z,csst_rows               ; dw <= width: no stale columns
        ld    d,a                       ; D = dw - width
        ld    a,c
        or    a
        jr    z,csst_rows
        ld    hl,ACT_PIC
        push  bc
csst_r: push  hl
        ld    a,l
        add   a,e
        ld    l,a                       ; (a row stays in its 16 bytes)
        ld    b,d
        xor   a
csst_c: ld    (hl),a
        inc   l
        djnz  csst_c
        pop   hl
        ld    a,l
        add   a,16
        ld    l,a
        jr    nc,csst_n
        inc   h
csst_n: dec   c
        jr    nz,csst_r
        pop   bc
csst_rows:
        ld    a,(cssl_dh)               ; rows height .. min(tiles, dh)-1
        ld    c,a
        ld    a,(cssl_tr)
        cp    c
        jr    c,csst_t
        ld    a,c
csst_t: sub   b
        jr    c,csst_done
        jr    z,csst_done
        ld    c,a                       ; C = the rows
        ld    l,b
        ld    h,0
        add   hl,hl
        add   hl,hl
        add   hl,hl
        add   hl,hl
        ld    de,ACT_PIC
        add   hl,de
        ld    a,(cssl_dw)
        or    a
        jr    z,csst_done
        ld    e,a
csst_rr:
        push  hl
        ld    b,e
        xor   a
csst_rc:
        ld    (hl),a
        inc   l
        djnz  csst_rc
        pop   hl
        ld    a,l
        add   a,16
        ld    l,a
        jr    nc,csst_rn
        inc   h
csst_rn:
        dec   c
        jr    nz,csst_rr
csst_done:
        ld    a,(ACT_HDR)               ; the dirty area grows to this picture
        ld    hl,cssl_dw
        cp    (hl)
        jr    c,csst_w
        ld    (hl),a
csst_w: ld    a,(ACT_HDR+1)
        ld    hl,cssl_dh
        cp    (hl)
        ret   c
        ld    (hl),a
        ret

; the limbs in order: pass 1 the box, pass 0 the pixels
cssl_limbs:
        xor   a
        ld    (cssl_xm),a
        ld    (cssl_ym),a
        ld    (cssl_i),a
csslb_l:  ld    a,(cssl_i)
        ld    c,a
        call  cssl_code_of
        cp    0xFF
        jp    z,csslb_n
        ld    c,a                       ; the picture code
        ; the picture: B + u16(B + frameOffs[limb] + 2 * code)
        ld    a,(cssl_i)
        add   a,a
        add   a,4                       ; frameOffs at res + 8 = B + 4
        ld    e,a
        ld    d,0
        ld    hl,(cssl_base)
        add   hl,de
        ld    e,(hl)
        inc   hl
        ld    d,(hl)                    ; frameOffs[limb]
        ld    hl,(cssl_base)
        add   hl,de                     ; the limb's table
        ld    a,c
        add   a,a
        ld    e,a
        ld    d,0
        jr    nc,csslb_t
        inc   d
csslb_t:  add   hl,de
        ld    e,(hl)
        inc   hl
        ld    d,(hl)
        ld    hl,(cssl_base)
        add   hl,de                     ; HL = the picture header
        ld    a,(hl)
        ld    (cssl_w8),a
        inc   hl
        ld    a,(hl)
        ld    (cssl_h),a
        inc   hl
        ld    a,(cssl_xm)
        add   a,(hl)                    ; xm = xmove + dx
        ld    (cssl_lx),a
        inc   hl
        ld    a,(cssl_ym)
        sub   (hl)                      ; ym = ymove - dy
        ld    (cssl_ly),a
        inc   hl
        ld    a,(cssl_xm)
        add   a,(hl)
        ld    (cssl_xm),a                 ; xmove += move dx
        inc   hl
        ld    a,(cssl_ym)
        sub   (hl)
        ld    (cssl_ym),a                 ; ymove -= move dy
        inc   hl
        ld    (cssl_src),hl
        ; the first column: xm, or mirrored -xm - (w8 - 1)
        ld    a,(cssl_lx)
        ld    b,a
        ld    a,(cssl_mir)
        or    a
        ld    a,b
        jr    z,csslb_f
        ld    a,(cssl_w8)
        dec   a
        add   a,b
        neg
csslb_f:  ld    (cssl_lc),a
        ld    a,(cssl_ly)
        inc   a
        ld    (cssl_ly),a                 ; the first line: ym + 1
        ld    a,(cssl_w8)
        or    a
        jp    z,csslb_n
        ld    a,(cssl_h)
        or    a
        jp    z,csslb_n
        ld    a,(cssl_pass)
        or    a
        jp    z,csslb_pix
        ; pass 1: the limb into the list (pass 2 paints from it), the box grows
        ld    a,(cssl_ln)
        ld    l,a
        add   a,a
        add   a,l
        add   a,a                       ; 6 bytes a limb
        ld    hl,cssl_list
        add   a,l
        ld    l,a
        jr    nc,cslst_h
        inc   h
cslst_h:
        ld    de,(cssl_src)
        ld    (hl),e
        inc   hl
        ld    (hl),d
        inc   hl
        ld    a,(cssl_w8)
        ld    (hl),a
        inc   hl
        ld    a,(cssl_h)
        ld    (hl),a
        inc   hl
        ld    a,(cssl_lx)
        ld    (hl),a
        inc   hl
        ld    a,(cssl_ly)
        ld    (hl),a
        ld    hl,cssl_ln
        inc   (hl)
        ld    a,1
        ld    (cssl_any),a
        ld    a,(cssl_c0)
        ld    b,a
        ld    a,(cssl_lc)
        call  cssl_smin
        ld    (cssl_c0),a
        ld    a,(cssl_w8)
        dec   a
        ld    b,a
        ld    a,(cssl_lc)
        add   a,b                       ; the last column
        ld    b,a
        ld    a,(cssl_c1)
        call  cssl_smax
        ld    (cssl_c1),a
        ld    a,(cssl_y0)
        cp    0x80
        ld    a,(cssl_ly)
        jr    z,csslb_y0
        ld    b,a
        ld    a,(cssl_y0)
        call  cssl_smin
csslb_y0: ld    (cssl_y0),a
        ld    a,(cssl_h)
        dec   a
        ld    b,a
        ld    a,(cssl_ly)
        add   a,b                       ; the last line
        ld    b,a
        ld    a,(cssl_y1)
        call  cssl_smax
        ld    (cssl_y1),a
        jp    csslb_n
csslb_pix:
        call  cssl_paint
csslb_n:  ld    a,(cssl_i)
        inc   a
        ld    (cssl_i),a
        cp    8
        jp    nz,csslb_l
        ret

; pass 2: each listed limb painted, in order
cssl_paintall:
        ld    a,(cssl_ln)
        or    a
        ret   z
        ld    hl,cssl_list
cspa_l: ld    (cssl_lp),hl
        ld    e,(hl)
        inc   hl
        ld    d,(hl)
        inc   hl
        ld    (cssl_src),de
        ld    a,(hl)
        ld    (cssl_w8),a
        inc   hl
        ld    a,(hl)
        ld    (cssl_h),a
        inc   hl
        ld    a,(hl)
        ld    (cssl_lx),a
        inc   hl
        ld    a,(hl)
        ld    (cssl_ly),a
        call  cssl_paint
        ld    hl,(cssl_lp)
        ld    de,6
        add   hl,de
        ld    a,(cssl_ln)
        dec   a
        ld    (cssl_ln),a
        jr    nz,cspa_l
        ret

; signed min / max of A and B -> A
cssl_smin:
        ld    c,a
        sub   b
        jp    pe,csssmn_v
        ld    a,c
        ret   m
        ld    a,b
        ret
csssmn_v: ld    a,c
        ret   p
        ld    a,b
        ret
cssl_smax:
        ld    c,a
        sub   b
        jp    pe,csssmx_v
        ld    a,c
        ret   p
        ld    a,b
        ret
csssmx_v: ld    a,c
        ret   m
        ld    a,b
        ret

; pass 0: one limb's RLE columns into ACT_PIC.  Column k at sprite px
; (first column + k - c0) * 4 (mirrored: (-xm - k - c0) * 4, the bit pairs
; low first); line l at row (ym + 1 + l - y0).  A column at or past the
; width, and rows at or past 64, are decoded but not written.
; Registers: IX the source, HL the destination, D the pen table's page,
; B the run's count, C its byte; IYL the column's lines left, IYH the
; lines still written.  (IX / IY are saved by slot_draw.)
cssl_paint:
        ld    a,(cssl_mir)
        or    a
        ld    a,(cssl_lx)
        jr    z,csslpt_u
        neg                             ; mirrored: column k at -xm - k
csslpt_u: ld    b,a
        ld    a,(cssl_c0)
        ld    c,a
        ld    a,b
        sub   c
        add   a,a
        add   a,a
        ld    (cssl_cx),a                 ; this column's first sprite px
        ld    a,(cssl_ly)
        ld    b,a
        ld    a,(cssl_y0)
        ld    c,a
        ld    a,b
        sub   c
        ld    (cssl_row0),a               ; the first line's row
        ld    a,(cssl_w8)
        ld    (cssl_cols),a
        ld    ix,(cssl_src)
        call  csslpt_col
        ld    a,(cssl_row0)             ; wholly inside: row0 + h <= 64 and the
        ld    b,a                       ; last column < the width
        ld    a,(cssl_h)
        add   a,b
        cp    CS_SL_MAXH+1
        jr    nc,csslpt_chk
        ld    a,(cssl_mir)
        or    a
        ld    a,(cssl_cx)
        jr    nz,cssf_m                 ; mirrored: the first column is the rightmost
        ld    b,a
        ld    a,(cssl_w8)
        dec   a
        add   a,a
        add   a,a
        add   a,b                       ; the last column's first px
cssf_m: ld    b,a
        ld    a,(ACT_HDR)
        dec   a
        cp    b
        jr    c,csslpt_chk              ; past the width
        ld    a,(cssl_xpg)              ; ROW-LOOP: D = the pen page once a
        ld    d,a                       ; limb (mirrored: pixel 3's), kept
        ld    a,(cssl_mir)              ; by every row (csslpt_next keeps DE)
        or    a
        jp    z,csslpf_runu
        inc   d
        inc   d
        inc   d
        jp    csslpf_runm
csslpt_chk:
        ld    a,(cssl_mir)
        or    a
        jp    nz,csslpt_runm
csslpt_runu:
        ld    a,(ix+0)
        inc   ix
        bit   7,a
        jr    nz,csslpt_repu
        and   0x7F
        jr    z,csslpt_runu
        ld    b,a
        jp    csslpt_litu
csslpt_repu:
        and   0x7F
        ld    b,a
        ld    c,(ix+0)
        inc   ix
        jr    z,csslpt_runu
        jp    csslpt_rpu
csslpt_runm:
        ld    a,(ix+0)
        inc   ix
        bit   7,a
        jr    nz,csslpt_repm
        and   0x7F
        jr    z,csslpt_runm
        ld    b,a
        jp    csslpt_litm
csslpt_repm:
        and   0x7F
        ld    b,a
        ld    c,(ix+0)
        inc   ix
        jr    z,csslpt_runm
        jp    csslpt_rpm
csslpt_litu:
        ld    c,(ix+0)
        inc   ix
        ld    a,iyh                     ; a visible line?
        or    a
        jr    z,csslpt_litu_s
        dec   iyh
        ld    e,c                       ; 4 pixels through the pen tables
        ld    a,(cssl_xpg)
        ld    d,a
        ld    a,(de)
        or    a
        jr    z,$+3
        ld    (hl),a
        inc   l
        inc   d
        ld    a,(de)
        or    a
        jr    z,$+3
        ld    (hl),a
        inc   l
        inc   d
        ld    a,(de)
        or    a
        jr    z,$+3
        ld    (hl),a
        inc   l
        inc   d
        ld    a,(de)
        or    a
        jr    z,$+3
        ld    (hl),a
        ld    a,l                       ; the next row: +16 - 3
        add   a,13
        ld    l,a
        jr    nc,$+3
        inc   h
csslpt_litu_s:
        dec   iyl                       ; the column's lines
        call  z,csslpt_next               ; column done: Z out = all done
        ret   z
        djnz  csslpt_litu
        jp    csslpt_runu
csslpt_rpu:
        ld    a,iyh                     ; a visible line?
        or    a
        jr    z,csslpt_rpu_s
        dec   iyh
        ld    e,c                       ; 4 pixels through the pen tables
        ld    a,(cssl_xpg)
        ld    d,a
        ld    a,(de)
        or    a
        jr    z,$+3
        ld    (hl),a
        inc   l
        inc   d
        ld    a,(de)
        or    a
        jr    z,$+3
        ld    (hl),a
        inc   l
        inc   d
        ld    a,(de)
        or    a
        jr    z,$+3
        ld    (hl),a
        inc   l
        inc   d
        ld    a,(de)
        or    a
        jr    z,$+3
        ld    (hl),a
        ld    a,l                       ; the next row: +16 - 3
        add   a,13
        ld    l,a
        jr    nc,$+3
        inc   h
csslpt_rpu_s:
        dec   iyl                       ; the column's lines
        call  z,csslpt_next               ; column done: Z out = all done
        ret   z
        djnz  csslpt_rpu
        jp    csslpt_runu
csslpt_litm:
        ld    c,(ix+0)
        inc   ix
        ld    a,iyh                     ; a visible line?
        or    a
        jr    z,csslpt_litm_s
        dec   iyh
        ld    e,c                       ; 4 pixels through the pen tables
        ld    a,(cssl_xpg)
        add   a,3                       ; mirrored: pixel 3 first
        ld    d,a
        ld    a,(de)
        or    a
        jr    z,$+3
        ld    (hl),a
        inc   l
        dec   d
        ld    a,(de)
        or    a
        jr    z,$+3
        ld    (hl),a
        inc   l
        dec   d
        ld    a,(de)
        or    a
        jr    z,$+3
        ld    (hl),a
        inc   l
        dec   d
        ld    a,(de)
        or    a
        jr    z,$+3
        ld    (hl),a
        ld    a,l
        add   a,13
        ld    l,a
        jr    nc,$+3
        inc   h
csslpt_litm_s:
        dec   iyl                       ; the column's lines
        call  z,csslpt_next               ; column done: Z out = all done
        ret   z
        djnz  csslpt_litm
        jp    csslpt_runm
csslpt_rpm:
        ld    a,iyh                     ; a visible line?
        or    a
        jr    z,csslpt_rpm_s
        dec   iyh
        ld    e,c                       ; 4 pixels through the pen tables
        ld    a,(cssl_xpg)
        add   a,3                       ; mirrored: pixel 3 first
        ld    d,a
        ld    a,(de)
        or    a
        jr    z,$+3
        ld    (hl),a
        inc   l
        dec   d
        ld    a,(de)
        or    a
        jr    z,$+3
        ld    (hl),a
        inc   l
        dec   d
        ld    a,(de)
        or    a
        jr    z,$+3
        ld    (hl),a
        inc   l
        dec   d
        ld    a,(de)
        or    a
        jr    z,$+3
        ld    (hl),a
        ld    a,l
        add   a,13
        ld    l,a
        jr    nc,$+3
        inc   h
csslpt_rpm_s:
        dec   iyl                       ; the column's lines
        call  z,csslpt_next               ; column done: Z out = all done
        ret   z
        djnz  csslpt_rpm
        jp    csslpt_runm

; the same loops without the visibility check: a limb wholly inside the
; picture (its rows below 64, its columns inside the width)
csslpf_runu:
        ld    a,(ix+0)
        inc   ix
        bit   7,a
        jr    nz,csslpf_repu
        and   0x7F
        jr    z,csslpf_runu
        ld    b,a
        jp    csslpf_litu
csslpf_repu:
        and   0x7F
        ld    b,a
        ld    c,(ix+0)
        inc   ix
        jr    z,csslpf_runu
        ld    e,c                       ; ROW-LOOP: E = the byte once a run
        inc   c                         ; PERF-PAINT: a run of 0 (pen 0 on
        dec   c                         ; every page: nothing written) only
        jp    nz,csslpf_rpu           ; steps its lines
csslpf_rzu:
        ld    a,l                       ; the next row: +16
        add   a,16
        ld    l,a
        jr    nc,$+3
        inc   h
        dec   iyl                       ; the column's lines
        jr    z,csslpf_rzu_c                ; ROW-LOOP: column done (cold)
csslpf_rzu_d:
        djnz  csslpf_rzu
        jp    csslpf_runu
csslpf_rzu_c:   call  csslpt_next               ; Z out = all done
        ret   z
        jr    csslpf_rzu_d
csslpf_runm:
        ld    a,(ix+0)
        inc   ix
        bit   7,a
        jr    nz,csslpf_repm
        and   0x7F
        jr    z,csslpf_runm
        ld    b,a
        jp    csslpf_litm
csslpf_repm:
        and   0x7F
        ld    b,a
        ld    c,(ix+0)
        inc   ix
        jr    z,csslpf_runm
        ld    e,c                       ; ROW-LOOP: E = the byte once a run
        inc   c                         ; PERF-PAINT: a run of 0 (pen 0 on
        dec   c                         ; every page: nothing written) only
        jp    nz,csslpf_rpm           ; steps its lines
csslpf_rzm:
        ld    a,l                       ; the next row: +16
        add   a,16
        ld    l,a
        jr    nc,$+3
        inc   h
        dec   iyl                       ; the column's lines
        jr    z,csslpf_rzm_c                ; ROW-LOOP: column done (cold)
csslpf_rzm_d:
        djnz  csslpf_rzm
        jp    csslpf_runm
csslpf_rzm_c:   call  csslpt_next               ; Z out = all done
        ret   z
        jr    csslpf_rzm_d
csslpf_litu:
        ld    e,(ix+0)                  ; ROW-LOOP: the byte (D: the page)
        inc   ix
        ld    a,(de)
        or    a
        jr    z,$+3
        ld    (hl),a
        inc   l
        inc   d
        ld    a,(de)
        or    a
        jr    z,$+3
        ld    (hl),a
        inc   l
        inc   d
        ld    a,(de)
        or    a
        jr    z,$+3
        ld    (hl),a
        inc   l
        inc   d
        ld    a,(de)
        or    a
        jr    z,$+3
        ld    (hl),a
        dec   d                         ; ROW-LOOP: D back to pixel 0's page
        dec   d
        dec   d
        ld    a,l                       ; the next row: +16 - 3
        add   a,13
        ld    l,a
        jr    nc,$+3
        inc   h
csslpf_litu_s:
        dec   iyl                       ; the column's lines
        jr    z,csslpf_litu_c                ; ROW-LOOP: column done (cold)
csslpf_litu_d:
        djnz  csslpf_litu
        jp    csslpf_runu
csslpf_litu_c:   call  csslpt_next               ; Z out = all done
        ret   z
        jr    csslpf_litu_d
csslpf_rpu:
        ld    a,(de)
        or    a
        jr    z,$+3
        ld    (hl),a
        inc   l
        inc   d
        ld    a,(de)
        or    a
        jr    z,$+3
        ld    (hl),a
        inc   l
        inc   d
        ld    a,(de)
        or    a
        jr    z,$+3
        ld    (hl),a
        inc   l
        inc   d
        ld    a,(de)
        or    a
        jr    z,$+3
        ld    (hl),a
        dec   d                         ; ROW-LOOP: D back to pixel 0's page
        dec   d
        dec   d
        ld    a,l                       ; the next row: +16 - 3
        add   a,13
        ld    l,a
        jr    nc,$+3
        inc   h
csslpf_rpu_s:
        dec   iyl                       ; the column's lines
        jr    z,csslpf_rpu_c                ; ROW-LOOP: column done (cold)
csslpf_rpu_d:
        djnz  csslpf_rpu
        jp    csslpf_runu
csslpf_rpu_c:   call  csslpt_next               ; Z out = all done
        ret   z
        jr    csslpf_rpu_d
csslpf_litm:
        ld    e,(ix+0)                  ; ROW-LOOP: the byte (D: pixel 3's page)
        inc   ix
        ld    a,(de)
        or    a
        jr    z,$+3
        ld    (hl),a
        inc   l
        dec   d
        ld    a,(de)
        or    a
        jr    z,$+3
        ld    (hl),a
        inc   l
        dec   d
        ld    a,(de)
        or    a
        jr    z,$+3
        ld    (hl),a
        inc   l
        dec   d
        ld    a,(de)
        or    a
        jr    z,$+3
        ld    (hl),a
        inc   d                         ; ROW-LOOP: D back to pixel 3's page
        inc   d
        inc   d
        ld    a,l
        add   a,13
        ld    l,a
        jr    nc,$+3
        inc   h
csslpf_litm_s:
        dec   iyl                       ; the column's lines
        jr    z,csslpf_litm_c                ; ROW-LOOP: column done (cold)
csslpf_litm_d:
        djnz  csslpf_litm
        jp    csslpf_runm
csslpf_litm_c:   call  csslpt_next               ; Z out = all done
        ret   z
        jr    csslpf_litm_d
csslpf_rpm:
        ld    a,(de)
        or    a
        jr    z,$+3
        ld    (hl),a
        inc   l
        dec   d
        ld    a,(de)
        or    a
        jr    z,$+3
        ld    (hl),a
        inc   l
        dec   d
        ld    a,(de)
        or    a
        jr    z,$+3
        ld    (hl),a
        inc   l
        dec   d
        ld    a,(de)
        or    a
        jr    z,$+3
        ld    (hl),a
        inc   d                         ; ROW-LOOP: D back to pixel 3's page
        inc   d
        inc   d
        ld    a,l
        add   a,13
        ld    l,a
        jr    nc,$+3
        inc   h
csslpf_rpm_s:
        dec   iyl                       ; the column's lines
        jr    z,csslpf_rpm_c                ; ROW-LOOP: column done (cold)
csslpf_rpm_d:
        djnz  csslpf_rpm
        jp    csslpf_runm
csslpf_rpm_c:   call  csslpt_next               ; Z out = all done
        ret   z
        jr    csslpf_rpm_d


; a column is done: the next one (Z out = every column drawn).  Keeps BC,
; DE (ROW-LOOP: the unchecked loops keep the pen page and byte there).
csslpt_next:
        ld    a,(cssl_mir)
        or    a
        ld    a,(cssl_cx)
        jr    z,csslpn_r
        sub   8                         ; mirrored: one column left
csslpn_r: add   a,4
        ld    (cssl_cx),a
        ld    a,(cssl_cols)
        dec   a
        ld    (cssl_cols),a
        ret   z
        push  bc
        call  csslpt_col
        pop   bc
        or    1                         ; NZ: go on
        ret

; a column's start: IYL = h; IYH = the lines written (0 past the
; width; else min(h, 64 - row0)); HL = ACT_PIC + row0 * 16 + cx
csslpt_col:
        ld    a,(cssl_h)
        ld    iyl,a
        ld    c,a
        ld    a,(ACT_HDR)
        ld    b,a
        ld    a,(cssl_cx)
        cp    b
        ld    a,0
        jr    nc,csslpc_v                 ; at or past the width
        ld    a,(cssl_row0)
        ld    b,a
        ld    a,CS_SL_MAXH
        sub   b                         ; rows left below row0
        jr    c,csslpc_z
        cp    c
        jr    c,csslpc_v
        ld    a,c
        jr    csslpc_v
csslpc_z: xor   a
csslpc_v: ld    iyh,a
        ld    a,(cssl_row0)
        ld    l,a
        ld    h,0
        add   hl,hl
        add   hl,hl
        add   hl,hl
        add   hl,hl
        ld    a,(cssl_cx)               ; ROW-LOOP: + cx + ACT_PIC without DE
        add   a,l                       ; (ACT_PIC page-aligned, asserted)
        ld    l,a
        ld    a,h
        adc   a,ACT_PIC >> 8
        ld    h,a
        ret
        assert (ACT_PIC & 0xFF) == 0

; cssl_exp: the pen tables for cssl_pv's colour -> cssl_xpg = their first
; page.  Two colours cached (CS_EXP0 / CS_EXP1, the older one replaced).
; Page 3 (pixel 3 = bits 1-0) repeats P0 P1 P2 P3; page 2 runs of 4; page 1
; runs of 16; page 0 runs of 64 - each built by a fill and an overlapping
; LDIR.
cssl_exp:
        ld    a,(cssl_pvkey)
        ld    hl,cssl_xkey
        cp    (hl)
        jr    nz,csx_k1
        ld    a,CS_EXP0 >> 8
        ld    (cssl_xpg),a
        ret
csx_k1: inc   hl
        cp    (hl)
        jr    nz,csx_new
        ld    a,CS_EXP1 >> 8
        ld    (cssl_xpg),a
        ret
csx_new:
        ld    c,a                       ; the key (the colour pen; 0x80 dark)
        ld    a,(cssl_xlru)             ; the set to replace
        xor   1
        ld    (cssl_xlru),a
        ld    hl,cssl_xkey
        add   a,l
        ld    l,a
        jr    nc,csx_kh
        inc   h
csx_kh: ld    (hl),c
        ld    a,(cssl_xlru)
        or    a
        ld    a,CS_EXP0 >> 8
        jr    z,csx_s
        ld    a,CS_EXP1 >> 8
csx_s:  ld    (cssl_xpg),a
        ld    h,a                       ; page 0: runs of 64
        ld    l,0
        ld    c,64
        call  csx_runs
        inc   h                         ; page 1: runs of 16, the 64 repeated
        ld    l,0
        ld    c,16
        call  csx_runs
        ld    bc,192
        call  csx_rep64
        inc   h                         ; page 2: runs of 4, the 16 repeated
        ld    l,0
        ld    c,4
        call  csx_runs
        ld    bc,240
        call  csx_rep16
        inc   h                         ; page 3: P0 P1 P2 P3 repeated
        ld    l,0
        ld    c,1
        call  csx_runs
        ld    bc,252
        ld    d,h
        ld    e,4
        ld    l,0
        ldir
        ret
; the 4 pens, each C times, from HL (L advances; H kept)
csx_runs:
        ld    de,cssl_pv
        ld    b,4
csr_p:  push  bc
        ld    a,(de)
        ld    b,c
csr_f:  ld    (hl),a
        inc   l
        djnz  csr_f
        inc   de
        pop   bc
        djnz  csr_p
        ret
csx_rep64:
        ld    d,h
        ld    e,64
        ld    l,0
        ldir                            ; (within the page: H unchanged)
        ret
csx_rep16:
        ld    d,h
        ld    e,16
        ld    l,0
        ldir
        ret

; ---------------------------------------------------------------- the window
; sl_enter: A = actor -> sl_rec; UROM_LIVE saved
cssl_enter:
        ld    (cssl_in_a),a
        call  cssl_rec_of
        ld    (cssl_rec),hl
        ld    a,(UROM_LIVE)
        ld    (cssl_urom),a
        xor   a
        ld    (cssl_dok),a                ; (PERF-SLOTPIC: slot_changed's void)
        ld    a,0xFF
        ld    (cssl_selid),a              ; nothing selected in this call yet
        ret
; sl_leave: UROM_LIVE back (variable first, then the port); A kept
cssl_leave:
        push  af
        ld    a,(cssl_urom)
        ld    (UROM_LIVE),a
        ld    bc,0xDF00
        out   (c),a
        pop   af
        ret

 if     SLOT_CACHE
; SLOT-CACHE: cssl_pic's picture stored?  A hit (carry clear): ACT_HDR
; restored, the entry the newest, its tiles left in bank 6 (CS_LAZY).  A miss: carry.  A tag at CS_CA_TAG + L: its entry's
; tile page in bank 6 = CS_CA_HI + L / 4 (20-byte tags, 5 pages an entry).
cssl_ca_get:
        ld    hl,CS_CA_TAG
        ld    b,CS_CA_N
csg_l:  ld    a,(hl)
        or    a
        jr    z,csg_n                   ; empty
        push  hl
        push  bc
        inc   hl
        ld    de,cssl_pic
        ld    b,CS_SL_SIG
csg_c:  ld    a,(de)
        cp    (hl)
        jr    nz,csg_x
        inc   hl
        inc   de
        djnz  csg_c
        ld    de,ACT_HDR                ; a hit: HL = the tag's ACT_HDR copy
        ld    bc,4
        ldir
        pop   bc
        pop   hl                        ; HL = the tag
        ld    a,1                       ; a hit: CS_LAZY (SLOT-STAGE)
        call  cssl_ca_use
        or    a
        ret
csg_x:  pop   bc
        pop   hl
csg_n:  ld    a,l
        add   a,CS_CA_TL
        ld    l,a
        djnz  csg_l
        xor   a                         ; a miss: ACT_PIC is composed now
        ld    (CS_LAZY),a
        scf
        ret

; SLOT-CACHE: the picture just composed (cssl_pic, ACT_HDR, ACT_PIC) into
; the oldest entry (an empty one first).
cssl_ca_put:
        ld    hl,CS_CA_TAG
        ld    b,CS_CA_N
        ld    de,0xFF00                 ; D = the lowest age, E = its tag
csp_l:  ld    a,(hl)
        cp    d
        jr    nc,csp_n
        ld    d,a
        ld    e,l
csp_n:  ld    a,l
        add   a,CS_CA_TL
        ld    l,a
        djnz  csp_l
        ld    l,e                       ; HL = the victim's tag
        push  hl
        ex    de,hl
        inc   de                        ; its signature, then ACT_HDR
        ld    hl,cssl_pic
        ld    bc,CS_SL_SIG
        ldir
        ld    hl,ACT_HDR
        ld    c,4
        ldir
        pop   hl
        xor   a                         ; ACT_PIC -> bank 6

; HL = a tag, A = 1: bank 6 -> ACT_PIC, 0: ACT_PIC -> bank 6.  Every other
; tag one older (down to 1), this one the newest; then the picture's tiles
; (ACT_HDR+1 lines, rounded up) through ACT_TILE.
cssl_ca_use:
        ld    (cssl_cad),a
        ld    e,l                       ; E = this tag
        ld    a,l
        rrca
        rrca
        add   a,CS_CA_HI
        ld    (cssl_cab),a              ; the entry's tile page in bank 6
        ld    l,CS_CA_TAG & 0xFF
        ld    b,CS_CA_N
cst_l:  ld    a,(hl)
        cp    2
        jr    c,cst_n                   ; empty or already the oldest
        dec   (hl)
cst_n:  ld    a,l
        add   a,CS_CA_TL
        ld    l,a
        djnz  cst_l
        ld    l,e
        ld    (hl),255                  ; this one the newest (after the others)
        ld    a,(cssl_cad)
        or    a
        jr    z,csd_tiles               ; a store: the tiles to bank 6
        ld    a,(cssl_cab)              ; SLOT-STAGE: a hit stays in bank 6 -
        ld    (CS_LAZY),a               ; acm_get stages from there,
        ret                             ; cssl_ca_mat restores ACT_PIC
; SLOT-STAGE: ACT_PIC restored from bank 6 when a hit left the picture there
; (the masked / clipped staging reads ACT_PIC's rows); the dirty area as a
; composition's.
cssl_ca_mat:
        ld    a,(CS_LAZY)
        or    a
        ret   z
        ld    (cssl_cab),a
        ld    (cssl_cad),a              ; (non-zero: bank 6 -> ACT_PIC)
        xor   a
        ld    (CS_LAZY),a
        call  csd_tiles
        jp    csst_done
csd_tiles:
        ld    a,(ACT_HDR+1)
        add   a,15
        rrca
        rrca
        rrca
        rrca
        and   0x0F
        ld    b,a                       ; B = the tiles
        ld    c,ACT_PIC >> 8
csd_l:  push  bc
        ld    a,(cssl_cad)
        or    a
        jr    z,csd_put
        ld    a,(cssl_cab)              ; bank 6 -> ACT_TILE -> ACT_PIC
        ld    h,a
        ld    l,0
        ld    de,ACT_TILE
        call  C6_COPY
        pop   bc
        push  bc
        ld    hl,ACT_TILE
        ld    d,c
        ld    e,0
        call  sp_copy
        jr    csd_n
csd_put:  ld    h,c                     ; ACT_PIC -> ACT_TILE -> bank 6
        ld    l,0
        ld    de,ACT_TILE
        call  sp_copy
        ld    a,(cssl_cab)
        ld    d,a
        ld    e,0
        ld    hl,ACT_TILE
        call  C6_COPY
csd_n:  ld    hl,cssl_cab
        inc   (hl)
        pop   bc
        inc   c
        djnz  csd_l
        ret
 endif

; A = costume -> carry set: no such costume; else its page selected,
; sl_base = the resource + 4, sl_cmds = the animCmds
cssl_select:
        ld    hl,cssl_selid
        cp    (hl)
        jr    nz,cssls_new
        ld    a,(cssl_selok)              ; this costume is selected already
        rra
        ret
cssls_new:
        ld    (hl),a
        ld    hl,cssl_selok
        ld    (hl),1                    ; (carry = none, until found)
        or    a
        scf
        ret   z
        cp    37
        ccf
        ret   c
        ld    c,a
        ld    a,(cssl_dirok)            ; no directory in this cart: none
        or    a
        scf
        ret   z
        ld    a,0x80+CS_SL_COST_PAGE
        call  cssl_page
        ld    b,0
        ld    hl,CS_SL_COST_DIR
        add   hl,bc
        add   hl,bc
        add   hl,bc
        ld    a,(hl)
        or    a
        scf
        ret   z                         ; page 0: none
        inc   hl
        ld    e,(hl)
        inc   hl
        ld    d,(hl)
        add   a,0x80
        call  cssl_page
        ld    hl,4
        add   hl,de
        ld    (cssl_base),hl
        ex    de,hl                     ; DE = B
        ld    hl,2                      ; animCmds = B + u16(res + 6) = B + u16(B + 2)
        add   hl,de
        ld    a,(hl)
        inc   hl
        ld    h,(hl)
        ld    l,a
        add   hl,de
        ld    (cssl_cmds),hl
        xor   a
        ld    (cssl_selok),a
        ret
; A = 0x80 + page: UROM_LIVE first, then the port
cssl_page:
        ld    (UROM_LIVE),a
        push  bc
        ld    bc,0xDF00
        out   (c),a
        pop   bc
        ret

; ---------------------------------------------------------------- data
cssl_old:  defb  3, 1, 2, 0               ; facing code -> old direction
cssl_pens:                                ; SPRITE-COLOURS: pens 2-15 = EGA 0-10, 12, 14,
                                          ; 15 (Plus format; tools/slotmodel.py pen_table)
        defb  0x00, 0x00, 0x0A, 0x00, 0x00, 0x0A, 0x0A, 0x0A
        defb  0xA0, 0x00, 0xAA, 0x00, 0xA0, 0x05, 0xAA, 0x0A
        defb  0x55, 0x05, 0x5F, 0x05, 0x55, 0x0F, 0xF5, 0x05
        defb  0xF5, 0x0F, 0xFF, 0x0F
cssl_egapen:                              ; v1 colour -> pen through the Zak EGA map
                                          ; (slotmodel.py egapen_table: skin 8 -> EGA 12)
        defb  0x02, 0x0F, 0x06, 0x05, 0x07, 0x04, 0x03, 0x0E
        defb  0x0D, 0x08, 0x07, 0x0A, 0x09, 0x0C, 0x0B, 0x09
slot_code_end:

cssl_lact:  defb 0                      ; the actor whose picture ACT_PIC holds
cssl_xkey:  defb 0xFF, 0xFF              ; the colour pen of each table set
cssl_xlru:  defb 1                      ; the set replaced next (flips)
cssl_xpg:   defb 0                      ; this draw's set (its first page)
cssl_pv:    defb 0, 0, 0, 0
cssl_pvkey: defb 0                      ; the pen tables' key (cssl_exp)

 if     SLOT_CACHE
cssl_cad:   defb 0                      ; SLOT-CACHE: the copy's direction
cssl_cab:   defb 0                      ; and the entry's tile page
 endif
cssl_dw:    defb 0                      ; ACT_PIC's area written, not cleaned
cssl_dh:    defb 0
cssl_tr:    defb 0
cssl_stp:   defb 0
cssl_cnt:   defb 0
cssl_vis:   defb 0
cssl_selid: defb 0xFF
cssl_selok: defb 1
cssl_dok:   defb 0                        ; PERF-SLOTPIC: the actor slot_changed
cssl_dpg:   defb 0                        ; left its picture for, its page
