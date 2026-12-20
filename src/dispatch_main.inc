; SPDX-FileCopyrightText: 2026 asic79
; SPDX-License-Identifier: GPL-3.0-or-later
; The main-block opcode compare chain (A = the opcode byte, first match
; wins).  Included at the head of dispatch's no_trace path under
; RENDER_EN=0, and at the head of the bank-5 route_start chain under
; RENDER_EN=1 (2026-11-20, B': frees ~246 bytes of the full cart's main
; block; same compares, same order, so dispatch is unchanged).
        and   0x07                ; USE-WITH (2026-11-24): 0x?7 / 0x?F - the
        cp    0x07                ; object-state family, every form
        ld    a,(ix+0)            ; (src/fx_code.inc h_stfam)
        jp    z,h_stfam
        and   0x1F                ; AIRPORT-TERMINAL (2026-11-24): 0x?5 with
        cp    0x05                ; bit 4 clear - drawObject, all eight forms
        ld    a,(ix+0)            ; (obj / x / y from vars: bits 7 / 6 / 5);
        jp    z,h_drawobj         ; 0x25/0x65/0xA5/0xE5 were never dispatched
        and   0x3F                ; TERMINAL-TICKET-LINE (2026-11-24): 0x2A /
        cp    0x2A                ; 0x6A / 0xAA / 0xEA add/subIndirect - never
        ld    a,(ix+0)            ; dispatched (the length table skipped them)
        jp    z,h_addind
        and   0x1F                ; OPCODE-AUDIT (2026-11-25): every form of
        cp    0x01                ; a family - the variable forms (bit 7 / 6 /
        ld    a,(ix+0)            ; 5) fell to h_default and were skipped:
        jp    z,h_putactor        ; putActor 0x?1 (0x81: the boarding),
        and   0x3F
        cp    0x29                ; setOwnerOf 0x29/0x69/0xA9/0xE9,
        ld    a,(ix+0)
        jp    z,h_setowner
        and   0x3F
        cp    0x11                ; animateActor 0x11/0x51/0x91/0xD1,
        ld    a,(ix+0)
        jp    z,h_animate
 ifndef PLAYABLE                  ; (the playable carts: the page-0 gate -
        and   0x3F                ; ELEVATION stores it)
        cp    0x3D                ; setActorElevation 0x3D/0x7D/0xBD/0xFD
        ld    a,(ix+0)
        jp    z,h_elev
 endif
        and   0x7F
        cp    0x3A                ; subtract 0x3A/0xBA
        ld    a,(ix+0)
        jp    z,h_sub
        cp    0x00
        jp    z,stop_current
        cp    0xA0
        jp    z,stop_current
        cp    0x1A
        jp    z,h_move
        cp    0x9A
        jp    z,h_move
        cp    0x26
        jp    z,h_setrange
        cp    0x44
        jp    z,h_isless
        cp    0xC4
        jp    z,h_isless
        cp    0x46
        jp    z,h_incr
        cp    0xFA
        jp    z,h_verbops
        cp    0x13
        jp    z,h_actorops
        cp    0x53
        jp    z,h_actorops
        cp    0x93
        jp    z,h_actorops
        cp    0xD3
        jp    z,h_actorops
        cp    0x14
 if     RENDER_EN
        jp    z,dlg_pr14          ; DIALOGUE: the talker, then h_print
 else
        jp    z,h_print
 endif
        cp    0x42
        jp    z,h_startscript
        cp    0xC2
        jp    z,h_startscript
        cp    0x62
        jp    z,h_stopscript
        cp    0xE2
        jp    z,h_stopscript
        cp    0x18
        jp    z,h_jumprel
        cp    0x2C
        jp    z,h_assignbyte
        cp    0x5A
        jp    z,h_add
        cp    0x48
        jp    z,h_eq
        cp    0xC8
        jp    z,h_eq
        cp    0x88
        jp    z,h_ne
        cp    0x08
        jp    z,h_ne
        cp    0x38
        jp    z,h_le
        cp    0xB8
        jp    z,h_le
        cp    0x04
        jp    z,h_ge
        cp    0x84
        jp    z,h_ge
        cp    0x28
        jp    z,h_eqzero
        cp    0x1B
        jp    z,h_setbit
        cp    0x31
        jp    z,h_getbit
        cp    0x0C
        jp    z,h_resrc
        cp    0x80
        jp    z,h_break
        cp    0x2E
        jp    z,h_delay
        cp    0x2B                ; ROOM17: delayVariable
        jp    z,h_delayvar
        cp    0x72
        jp    z,h_loadroom
        cp    0x70
        jp    z,h_lights
        cp    0xF0
        jp    z,h_lights
        cp    0x78
        jp    z,h_gt
        cp    0x68
        jp    z,h_isrun
        cp    0xE8
        jp    z,h_isrun
        cp    0x50
        jp    z,h_pickup
        cp    0x8A                ; assignVarWordIndirect, value from a var
        jp    z,h_asgnwv          ; (2026-11-20; 0x0A stays h_asgnwi)
