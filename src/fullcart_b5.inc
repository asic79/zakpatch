; SPDX-FileCopyrightText: 2026 asic79
; SPDX-License-Identifier: GPL-3.0-or-later
; fullcart_b5.inc - full-cart code moved OUT of the main block into bank 5
; (MAIN-SPACE, 2026-11-20): included at the end of the routing block (bank
; 5, paged whenever it runs).  The callers page bank 5 in (ibank_in) - the
; scheduler's pass tail, the bank-5 handlers, the boot.

; ---- the boot's bank-5 part (main calls it between ibank_in / ibank_out)
boot_b5_init:
        ld    hl,MSG_PTR
        ld    de,MSG_PTR+1
        ld    bc,SOUNDS-MSG_PTR
        ld    (hl),0
        ldir
        ld    hl,SOUNDS
        ld    de,SOUNDS+1
        ld    bc,ACTORS-SOUNDS
        ld    (hl),0
        ldir
        ld    hl,ACTORS
        ld    de,ACTORS+1
        ld    bc,ACTORS_LEN-1
        ld    (hl),0
        ldir
        ; actor records: number, facing 180, walkbox/destbox/curbox/destdir
        ; invalid (initActors: costume = the actor's number - the COSTUMES
        ; table already carries it - room 0, position (0,0))
        ld    a,1
        ld    (ld_i),a
mi_next:
        ld    a,(ld_i)
        call  actor_rec           ; HL = &record
        push  hl
        pop   de
        ld    a,(ld_i)
        ld    hl,23
        add   hl,de
        ld    (hl),a              ; number
        ld    hl,6
        add   hl,de
        ld    (hl),2              ; facing = 180 degrees (the code 2)
        ld    hl,7
        add   hl,de
        ld    (hl),2              ; target_facing = 180
        ld    hl,5
        add   hl,de
        ld    (hl),0xFF           ; walkbox
        ld    hl,10
        add   hl,de
        ld    (hl),0xFF           ; destbox
        ld    hl,12
        add   hl,de
        ld    (hl),0xFF           ; curbox
        ld    hl,11
        add   hl,de
        ld    (hl),0xFF           ; destdir
        ld    a,(ld_i)
        inc   a
        ld    (ld_i),a
        cp    13
        jr    nz,mi_next
        xor   a
        ld    (DONE_FLAG),a
        ld    hl,0
        ld    (TICKS),hl
        xor   a
        ld    (TRACEN),a
        ld    (TRPAGE),a
        ld    a,0xFF
        ld    (TRREADY),a
        xor   a
        ld    (TRPAGES),a
        ; the bank-5 interaction tables start zeroed (uninitialised CPC RAM
        ; reads 0xFF and every counter here would look saturated)
        ld    hl,SENTQ
        ld    bc,OBJIDH+OBJMAX-SENTQ ; SENTQ .. OBJIDH's end (bank 5, INV-80)
sfz_loop:
        ld    (hl),0
        inc   hl
        dec   bc
        ld    a,b
        or    c
        jr    nz,sfz_loop
        ld    hl,EVQ                ; ACTOR-DRAW S3b: the event ring starts
        ld    (EVQ_P),hl            ; at its first entry
        ret

; ===================== draw_text: the mode-1 text renderer ==================
; Renders a NUL-terminated string into the mode-1 screen (the verb/sentence/
; inventory bands), one 8x8 cell per glyph, from the game's own font
; (build/font8.bin, 96 glyphs, leftmost pixel in bit 7).  A glyph row's eight
; pixels split into two nibbles; nibble N (bit 3 = leftmost pixel) packs to a
; mode-1 byte (N & mh) | ((N << 4) & ml), where mh = pen-high-bit * 0x0F and
; ml = pen-low-bit * 0xF0 (the same interleaving pack_mode1 uses).
;
; In:  HL = string (NUL-terminated), D = row (0-24), E = column (0-39),
;      C = pen (0-3).  IX preserved (the caller's pc).
; Out: AF, BC, DE, HL clobbered.
; FULLCART-SCRIPT-STORAGE: the string is read with the CALLER's mapping
; (bundle strings live in bank 1); ROW80 is cart bank 0 data, paged in
; (b0_in/b0_out) around its read only; font8 is in the art bank (FONT_PAGE,
; FONT-OUT 2026-12-22), paged in around a glyph's rows; BLK8 is computed.
draw_text:
        push  ix
        ld    (DT_STR),hl           ; save the string pointer
        ; ---- pen masks (high bit -> bits 3-0, low bit -> bits 7-4) ----
        ld    a,c                   ; FONT-OUT (route space): the same masks
        rrca                        ; branch-free - CF = the pen's bit 0,
        sbc   a,a                   ; A = 0xFF / 0
        and   0xF0
        ld    (DT_ML),a
        ld    a,c
        rrca
        rrca                        ; CF = bit 1
        sbc   a,a
        and   0x0F
        ld    (DT_MH),a
        ; ---- DT_BASE = ROW80[row] + col*2 (the byte column base) ----
        ld    a,e                   ; col
        add   a,a                   ; col*2
        ld    c,a                   ; c = colbase
        ld    e,d                   ; row
        ld    d,0
        ld    hl,ROW80
        add   hl,de
        add   hl,de                 ; word table: index 2*row
        call  b0_in                 ; ROW80 is bank 0 data
        ld    e,(hl)
        inc   hl
        ld    d,(hl)                ; de = rowoff (row*80)
        call  b0_out
        ld    a,e
        add   a,c
        ld    (DT_BASE),a
        ld    a,d
        adc   a,0
        ld    (DT_BASE+1),a         ; DT_BASE = rowoff + col*2
dt_char:
        ld    hl,(DT_STR)
        ld    a,(hl)
        or    a
        jr    z,dt_done             ; NUL: end of string
        inc   hl
        ld    (DT_STR),hl
        cp    32
        jr    c,dt_qm               ; control -> '?'
        cp    127
        jr    c,dt_ok
dt_qm:  ld    a,'?'
dt_ok:  ld    e,a                   ; FONT-OUT (2026-12-22): the glyph is in
        ld    a,(RMR2_LIVE)         ; the art bank (FONT_PAGE) - paged in at
        push  af                    ; 0x0000 for its eight rows (it has the
        and   0xF8                  ; IM1 stub head), the caller's mapping
        or    FONT_PAGE             ; back after; BLK8 computed (was read
        call  rm_set                ; from bank 0 with the glyph, b0_in)
        ld    a,e
        sub   32
        ld    l,a
        ld    h,0
        add   hl,hl
        add   hl,hl
        add   hl,hl                 ; hl = (char-32)*8 (16-bit; 'Z'=464)
        ld    de,font8
        add   hl,de                 ; hl = the glyph (8 bytes)
        ld    b,8                   ; eight rows
dt_row:
        ld    a,(hl)                ; the row's bitmap (bit 7 = leftmost)
        inc   hl
        ld    c,a                   ; c = bitmap
        push  hl                    ; the glyph pointer (next row)
        ; ---- base address = SCREEN + BLK8[y] + DT_BASE, y = 8-b ----
        ld    a,8
        sub   b                     ; y = 0..7
        add   a,a
        add   a,a
        add   a,a
        ld    d,a                   ; d = BLK8[y]'s high byte (y * 8; low 0)
        ld    a,(DT_BASE)
        ld    l,a
        ld    a,(DT_BASE+1)
        add   a,d                   ; + block high byte
        add   a,0xC0                ; + screen base
        ld    h,a                   ; hl = the screen byte address
        ; ---- byte 0 = pack(bitmap >> 4) ----
        ld    a,c
        srl   a
        srl   a
        srl   a
        srl   a                     ; the leftmost four pixels
        call  dt_pack
        ld    (hl),a
        ; ---- byte 1 = pack(bitmap & 0x0F) ----
        ld    a,c
        and   0x0F                  ; the rightmost four pixels
        call  dt_pack
        inc   hl
        ld    (hl),a
        pop   hl                    ; the glyph pointer (next row)
        djnz  dt_row
        pop   af                    ; FONT-OUT: the caller's mapping
        call  rm_set
        ; ---- advance one cell: DT_BASE += 2 ----
        ld    hl,DT_BASE
        ld    a,(hl)
        add   a,2
        ld    (hl),a
        jr    nc,dt_char
        inc   hl
        inc   (hl)
        jr    dt_char
dt_done:
        pop   ix
        ret

; dt_pack: nibble in A (bits 3-0) -> a mode-1 byte in A.  Clobbers DE only.
dt_pack:
        ld    d,a                   ; d = nibble
        rlca
        rlca
        rlca
        rlca                        ; a = nibble << 4
        and   0xF0
        ld    e,a                   ; e = nibble << 4
        ld    a,(DT_ML)
        and   e                     ; a = (nibble<<4) & ml  (low plane)
        ld    e,a
        ld    a,(DT_MH)
        and   d                     ; a = nibble & mh  (high plane)
        or    e                     ; a = the packed mode-1 byte
        ret

; ===================== verb_render: the verb grid + hover ====================
; Draws the 15 fixed verbs (verb_tab) into the mode-1 verb band - green (pen 2)
; normally, and the verb under the cursor magenta (pen 3).  Hover = the cursor
; cell (MX>>3, MY>>3) falls inside a verb's [col, col+len) x row cell.  The
; on/off state (VERBTAB curmode) is not wired yet - VERBTAB is harness-only, so
; all 15 render until the Stage F interaction model is ported to RENDER_EN=1.
;
; In: nothing (reads MX/MY).  IX preserved.  Out: AF BC DE HL clobbered.
verb_render:                           ; FULLCART-SCRIPT-STORAGE: it reads
        call  b0_in                 ; cart bank 0 data - page bank 0 in
        call  verb_render_b
        jp    b0_out
verb_render_b:
        push  ix
        ; ---- the cursor cell: MX>>3, MY>>3 ----
        ld    hl,(MX)
        srl   h
        rr    l
        srl   h
        rr    l
        srl   h
        rr    l                    ; hl = MX >> 3
        ld    a,l
        ld    (VR_CC),a
        ld    hl,(MY)
        srl   h
        rr    l
        srl   h
        rr    l
        srl   h
        rr    l                    ; hl = MY >> 3
        ld    a,l
        ld    (VR_CR),a
        ; ---- the live VERBTAB: 16 slots x [verbid key curmode saveid left
        ; top right bottom].  Empty (verbid 0) and off (curmode 0) slots are
        ; skipped; the verb's fixed [col,row,name] come from verb_tab (the
        ; names/positions are data script 19 defines once, so they are fixed).
        ld    a,16
        ld    (VR_CNT),a
        ld    hl,VERBTAB
vr_next:
        ld    (VR_TAB),hl          ; the slot base
        ld    a,(hl)               ; verbid
        or    a
        jr    z,vr_adv             ; empty slot: skip
        ld    e,a                  ; E = verbid (across the curmode check)
        inc   hl
        inc   hl                   ; &curmode
        ld    a,(hl)
        or    a
        jr    z,vr_adv             ; curmode 0 = off: skip
        ; VERB-PICK (2026-11-21): the slot's own live data - column = left,
        ; row = top / 8, the hover width = right - left (the click's own
        ; rectangle), the name = VNAMES[slot] (verbOps' copy).  The old
        ; verb_tab indexed fixed grid positions by verbid - wrong for Zak.
        ld    hl,(VR_TAB)
        ld    a,l
        sub   VERBTAB&0xFF        ; 8 * slot
        add   a,a                 ; 16 * slot
        ld    (VR_NAME),a
        ld    a,VNAMES>>8
        ld    (VR_NAME+1),a
        call  vr_pool               ; CREDITS: a long name's whole copy
        ld    de,4
        add   hl,de               ; &left
        ld    a,(hl)
        ld    (VR_COL),a
        ld    b,a                 ; B = left
        inc   hl
        ld    a,(hl)              ; top (pixels)
        rrca
        rrca
        rrca
        and   0x1F
        ld    (VR_ROW),a
        inc   hl
        ld    a,(hl)              ; right
        sub   b
        ld    (VR_LEN),a          ; the width in cells
        ; ---- hover: cell_row == row AND col <= cell_col < col+len ----
        ; (C is reserved for the pen; B/E hold the temporaries)
        ld    a,(VR_CR)
        ld    e,a                  ; e = cell_row
        ld    a,(VR_ROW)
        cp    e                    ; row vs cell_row
        jr    nz,vr_nohov          ; wrong row
        ld    a,(VR_CC)
        ld    e,a                  ; e = cell_col
        ld    a,(VR_COL)
        ld    b,a                  ; b = col
        ld    a,e                  ; a = cell_col
        cp    b                    ; cell_col vs col: CY if cell_col < col
        jr    c,vr_nohov           ; left of the verb
        sub   b                    ; a = cell_col - col
        ld    e,a
        ld    a,(VR_LEN)
        cp    e                    ; width vs (cell_col-col): past the end
        jr    c,vr_nohov           ; right of the verb
        jr    z,vr_nohov           ; (exclusive, like the click's rectangle)
        ld    c,3                  ; hovered: magenta
        jr    vr_draw
vr_nohov:
        ld    c,2                  ; green
vr_draw:
        ld    hl,(VR_NAME)
        ld    a,(VR_ROW)
        ld    d,a
        ld    a,(VR_COL)
        ld    e,a
        call  draw_text            ; c = the pen
vr_adv:
        ld    hl,(VR_TAB)
        ld    de,8
        add   hl,de                ; the next slot
        ld    a,(VR_CNT)
        dec   a
        ld    (VR_CNT),a
        jr    nz,vr_next
        pop   ix
        ret
