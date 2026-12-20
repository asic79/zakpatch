; SPDX-FileCopyrightText: 2026 asic79
; SPDX-License-Identifier: GPL-3.0-or-later
; bootstate.inc - apply_boot_state (moved out of src/zak.asm 2026-11-20,
; MAIN-SPACE): the harness keeps it in its main block; the full cart runs it
; in place from ROM bank 0 (boot_rom_init) - it reads boot_state from bank 0.

; Apply the boot-state records (tag, id, lo, hi ... 0xFF): the engine's initial
; variables, actor costumes, object owners and object states, dumped from the
; reference engine at script 1's start.  Runs at boot with cart bank 0 mapped.
; The walk pointer lives in IX: the one-byte stores below go through HL and
; would clobber a pointer kept there.
apply_boot_state:
        ld    ix,boot_state
abs_next:
        ld    a,(ix+0)
        inc   ix
        cp    0xFF
        ret   z
        ld    d,a                  ; D = tag
        ld    e,(ix+0)             ; E = id
        ld    c,(ix+1)             ; C = value low
        ld    b,(ix+2)             ; B = value high
        inc   ix
        inc   ix
        inc   ix
        ld    a,d
        dec   a
        jr    z,abs_var
        dec   a
        jr    z,abs_cost
        jr    abs_next            ; tags 3/4 (object owner/state): OBJ-775 -
                                  ; OBJTAB is copied whole from obj_init
                                  ; (00.LFL, equal for ids < 256)
abs_cost:
        ld    hl,COSTUMES         ; tag 2: actor costume
abs_store:
        ; HL = the table's base + the id byte - the tables are NOT 0x100
        ; aligned in the new layout, so the id must be added with carry
        ; (the old `ld h,table>>8 / ld l,e` wrote 0x80 too low and the boot
        ; state's costume/owner/state records never landed)
        push  bc
        ld    c,e
        ld    b,0
        add   hl,bc
        pop   bc
        ld    (hl),c
        jr    abs_next
abs_var:
        ld    h,0
        ld    l,e
        add   hl,hl                ; VARS[id] is a 16-bit entry
        ld    a,h
        add   a,VARS>>8
        ld    h,a
        ld    (hl),c
        inc   hl
        ld    (hl),b
        jr    abs_next

