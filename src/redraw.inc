; SPDX-FileCopyrightText: 2026 asic79
; SPDX-License-Identifier: GPL-3.0-or-later
; redraw.inc - REDRAW-ON-CHANGE (2026-11-20).  The pass tail used to redraw
; the sentence line, the verb grid and the inventory band EVERY pass (~143 ms
; of a 158 ms pass in room 50 - the [budget] measurement).  These wrappers
; draw each only when its inputs differ from the last drawn ones, or when
; RD_DIRTY says the band was overwritten (the boot, a render's band copy,
; setObjectName).  The renderers themselves are
; unchanged, so a drawn screen is byte-identical to the old per-pass one.
; Bank 5 (SD_CODE), called from the pass tail in config 5.
;
; RD_DIRTY bits: 1 = the sentence line, 2 = the verbs, 4 = the inventory.

; HL = the new image, DE = the stored one, B = bytes.  Equal: Z.  Different:
; the new image is copied over the stored one, NZ.  Clobbers AF, BC.
rd_cmp_copy:
        push  hl
        push  de
        push  bc
rcc_l:
        ld    a,(de)
        cp    (hl)
        jr    nz,rcc_diff
        inc   hl
        inc   de
        djnz  rcc_l
        pop   bc
        pop   de
        pop   hl
        xor   a                    ; Z: unchanged
        ret
rcc_diff:
        pop   bc
        pop   de
        pop   hl
        ld    c,b
        ld    b,0
        ldir
        or    1                    ; NZ: changed
        ret

; A = the RD_DIRTY bit; NZ: it was set (and is now cleared).
rd_take:
        ld    c,a
        ld    a,(RD_DIRTY)
        and   c
        ret   z
        ld    a,c
        cpl
        ld    c,a
        ld    a,(RD_DIRTY)
        and   c
        ld    (RD_DIRTY),a
        or    1
        ret

; ---- the sentence line: vars 26-28 (6 bytes)
rd_sentence:
        ld    hl,VARS+52
        ld    de,RD_SIGS
        ld    b,6
        call  rd_cmp_copy
        push  af
        ld    a,1
        call  rd_take
        pop   bc                   ; C = rd_cmp_copy's flags
        jr    nz,rds_go
        bit   6,c                  ; Z flag (bit 6 of F): unchanged?
        ret   nz
rds_go:
        jp    sentence_render

; ---- the verbs: per slot (verbid, curmode) + the hovered slot + 1 (0: none)
; - the hover test is verb_render_b's (cell = MX>>3, MY>>3; row equal and
; col <= cell col <= col + len).  verb_tab is cart bank 0 data.
rd_verbs:
 ifndef PLAYABLE
        call  b0_in
 endif
        ld    hl,(MX)
        srl   h
        rr    l
        srl   h
        rr    l
        srl   h
        rr    l
 ifdef  PLAYABLE
        ; VERB-KEY (2026-12-14): the walk only when the cursor's cell moved,
        ; RD_DIRTY bit 1 (the verbs band: every store of 7 / us_dirty, seen
        ; before rd_take) or bit 4 (vb_mark: a verbOps changed VERBTAB).
        ; Else RD_IMGV still equals RD_SIGV (the last walk's compare copied
        ; it): straight to rd_take with Z, the compare's "unchanged".
        ; (No page 0 here: nothing below 0x4000 is read - VERBTAB is bank 5.)
        ld    e,l                  ; E = the cell column
        ld    hl,(MY)
        srl   h
        rr    l
        srl   h
        rr    l
        srl   h
        rr    l
        ld    d,l                  ; D = the cell row
        ld    hl,(RD_CC)
        ld    (RD_CC),de           ; RD_CC = E, RD_CR = D
        or    a
        sbc   hl,de                ; Z: the same cell
        ld    hl,RD_DIRTY
        jr    nz,rdv_walk
        ld    a,(hl)
        and   0x12
        jr    z,rdv_same
rdv_walk:
        res   4,(hl)
 else
        ld    a,l
        ld    (RD_CC),a
        ld    hl,(MY)
        srl   h
        rr    l
        srl   h
        rr    l
        srl   h
        rr    l
        ld    a,l
        ld    (RD_CR),a
 endif
        xor   a
        ld    (RD_IMGV+32),a       ; no hovered slot yet
        ld    hl,VERBTAB
        ld    de,RD_IMGV
        ld    b,16
rdv_slot:
        ld    a,(hl)               ; verbid
        ld    (de),a
        inc   de
        inc   hl
        inc   hl
        ld    c,(hl)               ; curmode
        ld    a,c
        ld    (de),a
        inc   de
        dec   hl
        dec   hl                   ; HL = the slot again
        or    a
        jr    z,rdv_next           ; off: no hover
        ld    a,(hl)
        or    a
        jr    z,rdv_next           ; empty: no hover
        push  hl
        push  de
        push  bc
        ; VERB-PICK: the slot's own rectangle (the click's geometry) - the
        ; cursor's cell row == top / 8 and left <= cell col < right
        ld    a,(RD_CR)
        ld    b,a                 ; B = the cursor's cell row
        inc   hl
        inc   hl
        inc   hl
        inc   hl                  ; &left
        ld    e,(hl)              ; E = left
        inc   hl
        ld    a,(hl)              ; top (pixels)
        rrca
        rrca
        rrca
        and   0x1F
        cp    b
        jr    nz,rdv_nohov        ; another row
        inc   hl
        ld    b,(hl)              ; B = right
        ld    a,(RD_CC)
        cp    e
        jr    c,rdv_nohov         ; left of the verb
        cp    b
        jr    nc,rdv_nohov        ; at / after right (exclusive)
rdv_hov:
        pop   bc
        ld    a,17
        sub   b                    ; slot index + 1 (B counts 16..1)
        ld    (RD_IMGV+32),a
        pop   de
        pop   hl
        jr    rdv_next
rdv_nohov:
        pop   bc
        pop   de
        pop   hl
rdv_next:
        ld    a,l
        add   a,8
        ld    l,a
        ld    a,h
        adc   a,0
        ld    h,a
        djnz  rdv_slot
 ifndef PLAYABLE
        call  b0_out
 endif
        ld    hl,RD_IMGV
        ld    de,RD_SIGV
        ld    b,33
        call  rd_cmp_copy
rdv_same:
        push  af
        ld    a,2
        call  rd_take
        pop   bc
        jr    nz,rdv_go
        bit   6,c
        ret   nz
rdv_go:
        jp    verb_render

 ifdef  PLAYABLE
; VERB-KEY (2026-12-14): h_verbops' three tails (new / delete / on-off, the
; only VERBTAB writers) come here: a verb input changed - RD_DIRTY bit 4.
; DE = the instruction's size, as adv_ix takes it.
vb_mark:
        ld    hl,RD_DIRTY
        set   4,(hl)
        jp    adv_ix
 endif

; ---- the inventory: VAR_EGO + the first 4 inventory objects (10 bytes)
rd_inventory:
 ifdef  PLAYABLE
        ; INV-GEN (2026-12-13): walk only when an input may have changed -
        ; RD_DIRTY bit 3 (inv_mark: INVTAB, an owner, INVOFF) or bit 2 (a
        ; boot / load / band copy / userstate / scroll: every store of 7
        ; that may wipe bit 3 sets it; seen here before rd_take takes it),
        ; or the ego is not the one the image was built for (RD_IMGI[0]).
        ; Else RD_IMGI still holds the last walk's image.
        ld    a,(RD_DIRTY)
        and   0x0C
        jr    nz,rdi_walk
        ld    a,(VARS)
        ld    hl,RD_IMGI
        cp    (hl)
        jr    z,rdi_cmp
rdi_walk:
        call  b0_in                ; INV-ONEWALK (2026-12-13): the image in
        call  ivo_walk             ; one walk (cart page 0, src/zak.asm) -
        call  b0_out               ; was ivo_egocnt + four ivo_find walks
 else
        ld    hl,(VARS)
        ld    (RD_IMGI),hl
        ld    a,1
rdi_box:
        push  af
        ld    e,a
        ld    a,(VARS)
        ld    c,a
        ld    a,(VARS+1)
        ld    b,a
        call  find_inventory       ; HL = the object id or 0
        pop   af
        push  af
        add   a,a                  ; 2 x index -> RD_IMGI + 2 x index
        ld    e,a
        ld    d,0
        ex    de,hl
        ld    bc,RD_IMGI
        add   hl,bc
        ld    (hl),e
        inc   hl
        ld    (hl),d
        pop   af
        inc   a
        cp    5
        jr    nz,rdi_box
 endif
rdi_cmp:
        ld    hl,RD_IMGI
        ld    de,RD_SIGI
        ld    b,10
        call  rd_cmp_copy
        push  af
        ld    a,4
        call  rd_take
        pop   bc
        jr    nz,rdi_go
        bit   6,c
        ret   nz
rdi_go:
        jp    inv_render
