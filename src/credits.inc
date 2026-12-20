; SPDX-FileCopyrightText: 2026 asic79
; SPDX-License-Identifier: GPL-3.0-or-later
; credits.inc - included into the sound blob (PLAYABLE) or the dialogue
; blob (the other RENDER_EN builds): both are RAM code, always mapped.
; CREDITS (2026-11-22): the intro's credits are verbs whose names are whole
; lines.  verbOps' copy (verb_new_f) keeps 15 characters in the slot; vn_tail
; ends it: HL = the next source character, DE = the slot's next byte, B = 0
; when 15 were copied, IX = the verbOps record.  A longer name goes whole
; into a pool buffer (VPOOL, 3 in turn - a credits screen has at most three
; lines); the slot keeps a 14-char prefix (the sentence line's verb_name)
; and byte 15 = 0x80 | the buffer, else byte 15 = 0.  Clobbers AF BC DE HL.
vn_tail:
        ld    a,b
        or    a
        jr    nz,vt_short           ; stopped at the end of the name
        ld    a,(hl)
        or    a
        jr    z,vt_short
        cp    '@'
        jr    nz,vt_long
vt_short:
        xor   a
        ld    (de),a                ; NUL
        ld    a,e
        or    VNAME_SZ-1
        ld    e,a
        xor   a
        ld    (de),a                ; byte 15: no pool copy
        ret
vt_long:
        ld    a,(VPOOL_N)
        inc   a
        cp    3
        jr    c,vt_n
        xor   a
vt_n:
        ld    (VPOOL_N),a
        ld    c,a
        or    0x80
        ld    (de),a                ; byte 15 (DE = the slot + 15)
        dec   de
        xor   a
        ld    (de),a                ; byte 14: NUL
        ld    a,c
        call  vpool_addr
        push  ix
        pop   hl
        ld    bc,6
        add   hl,bc                 ; the name from its start
        ld    b,VPOOL_SZ-1
vt_lp:
        ld    a,(hl)
        or    a
        jr    z,vt_end
        cp    '@'
        jr    z,vt_end
        ld    (de),a
        inc   hl
        inc   de
        djnz  vt_lp
vt_end:
        xor   a
        ld    (de),a
        ret
; verb_render: VR_NAME = the slot's name -> the pool's copy for a long one.
; Keeps HL.
vr_pool:
        push  hl
        ld    hl,(VR_NAME)
        ld    a,l
        or    VNAME_SZ-1
        ld    l,a
        ld    a,(hl)                ; byte 15: 0x80 | the buffer
        add   a,a
        jr    nc,vp_s
        rrca
        call  vpool_addr
        ld    (VR_NAME),de
vp_s:
        pop   hl
        ret
; A = a pool buffer (0-2) -> DE = VPOOL + 42 * A.  Clobbers A.
vpool_addr:
        push  hl
        add   a,a
        ld    e,a
        ld    d,0
        ld    hl,vp_tab
        add   hl,de
        ld    e,(hl)
        inc   hl
        ld    d,(hl)
        pop   hl
        ret
vp_tab:         defw  VPOOL, VPOOL + VPOOL_SZ, VPOOL + 2 * VPOOL_SZ
; killVerb's restoreVerbBG (and a slot re-set by verbOps): A = the slot
; (< 16) - its old name's cells in the verbs band written with spaces (the
; renderer only draws names, so a shorter or removed line stayed on screen:
; the credits).  Keeps A, BC, IX.
vr_kill:
        push  af
        push  bc
        add   a,a
        add   a,a
        add   a,a
        ld    l,a
        ld    h,0
        ld    de,VERBTAB
        add   hl,de
        ld    a,(hl)
        or    a
        jr    z,vk_x                ; an empty slot: nothing drawn
        inc   hl
        inc   hl
        inc   hl
        inc   hl
        ld    e,(hl)                ; E = left (cells)
        inc   hl
        ld    a,(hl)
        rrca
        rrca
        rrca
        and   0x1F
        ld    d,a                   ; D = the row
        inc   hl
        ld    a,(hl)                ; right
        sub   e
        jr    z,vk_x
        jr    c,vk_x
        ld    b,a                   ; B = the width
        ld    a,40
        sub   e
        jr    c,vk_x
        jr    z,vk_x
        cp    b
        jr    nc,vk_w
        ld    b,a                   ; clipped at the band's right edge
vk_w:
        ld    a,40
        sub   b
        ld    c,a
        ld    b,0
        ld    hl,v_spaces
        add   hl,bc                 ; B spaces, NUL-terminated
        ld    c,2
        call  draw_text             ; (preserves IX)
vk_x:
        pop   bc
        pop   af
        ret
