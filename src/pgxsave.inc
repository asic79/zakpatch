; SPDX-FileCopyrightText: 2026 asic79
; SPDX-License-Identifier: GPL-3.0-or-later
; PICOGX-SAVE (2026-11-24): the PicoGX cartridge save - one slot, the whole
; game state (HYPOTHESES.md PICOGX-SAVE D1-D6, D2', D5').
;
; The device (github.com/Neo2003/PicoGX Programming.md): reads of cart bank
; 0 at offsets #133C, #25C4, then N - with no other cartridge read between -
; issue command N: 5 read (bank 0 shows the 16 KB save), 6 write (each bank-0
; read stores its address's low byte, sequentially from offset 0), 7 stop
; (after a write: committed to the SD card).  So the module runs from RAM
; with interrupts off (the IM1 stub at 0x0038 is in cart bank 0, hidden in
; read mode) and cart bank 0 mapped at 0x0000 (RMR2 0xA0, ASIC hidden).
; Code: the trace area 0x96B0-0x989F (the inventory buffers - transient);
; data: ACT_TILE (the 256-byte bounce - transient).  Rule (a): PLAYABLE
; builds write no trace; nothing else runs while interrupts are off.
;
; The save: a 16-byte header then whole RAM ranges (pg_tab) - engine state
; together with the code bytes sharing those ranges, valid on this exact
; build only (BUILD_ID; another build's save is refused, the game goes on).
;   +0 "ZKSV"  +4 version 1  +5 BUILD_ID  +7 GM_TRACK  +8 CURSLOT
;   +10 PG_TOTAL  +12 the data's 16-bit byte sum  +14 0
;
; pgx_run (from pgx_go, the saveLoadGame opcode): C = the action (0x40 load,
; 0x80 save), IX = the script pc at the opcode.  Returns:
;   A = 0xFF, NC   no PicoGX - the disk save (SAVE-PLAN)
;   A = result, NC save (0) / refused load (5) - sl_store as usual
;   C              restored: the result var = 3, the music restarted - the
;                  pass is restarted (sl_rst; SAVELOAD-FRESH)
; Preserves the RAM config, RMR2 and the interrupt state.
; PICOGX-ROBUST (2026-11-25, HYPOTHESES): the real device does not switch
; instantly - every command waits for its effect (timeouts), detection never
; writes, a save is read back before it reports success; the border shows
; each wait.

PGC             equ   TRACE                 ; the module's code
PGC_MAX         equ   DLG_NUM - TRACE       ; 496 B (to DLG_NUM)
PGD             equ   ACT_TILE              ; its data (the 256-byte bounce,
PGD_MAX         equ   256                   ; transient)
PG_TOTAL        equ   0x0D00 + 0x1100 + 0x06B0 + 0x0310 + 0x0010 + 0x0160

pgx_code_img:
        disp  PGC
pgx_run:                            ; (pgx_go: interrupts off, cart bank 0
        ld    hl,pgx_data_img       ; at 0x0000; the stack: the action, the
        ld    de,PGD                ; IFF2 flags) - the data image first
        ld    bc,pgx_data_len
        ldir
        pop   bc                    ; C = the action
        pop   af                    ; P/V = IFF2
        ld    a,c
        ld    (pg_act),a
        ld    a,0
        jp    po,pr_ie
        inc   a
pr_ie:  ld    (pg_ie),a             ; (not AF': the interrupt handler's)
        ld    a,(RMR2_LIVE)
        ld    (pg_rmr),a
        ld    a,(CFG_LIVE)
        ld    (pg_cfg),a
        ld    a,(PG_ON)
        dec   a
        call  nz,pg_detect          ; until found: detect (PICOGX-ROBUST)
        ld    a,(PG_ON)
        or    a
        ld    a,0xFF
        jr    z,pg_exit             ; no PicoGX: the disk save
        ld    a,(pg_act)
        and   0xE0
        cp    0x40
        jp    z,pg_load
        jp    pg_save

; A = the result -> the caller's RAM config, RMR2 and interrupt state back
; (carry clear)
pg_exit:
        ld    (pg_res),a
        ld    bc,GA_PORT
        ld    a,(pg_cfg)
        out   (c),a
        ld    a,(pg_rmr)
        out   (c),a
        ld    a,(pg_ie)
        or    a                     ; (clears carry)
        ld    a,(pg_res)
        ret   z                     ; interrupts were off: stay off
        ei
        ret

; BC = the command (5 / 6 / 7): the three consecutive bank-0 reads
pg_cmd: ld    a,(0x133C)
        ld    a,(0x25C4)
        ld    a,(bc)
        ret

; D1 (PICOGX-ROBUST): detection never writes - read mode either shows (a
; save, or a blank one) within the timeout or this is no PicoGX (yet).
pg_detect:
        call  pg_in
        ld    a,0
        jr    c,pg_dset
        call  pg_out
        ld    a,1
pg_dset:
        ld    (PG_ON),a
        ret

; write DE bytes from HL into the open save (each a bank-0 read)
pg_wr:  ld    b,0
pw_l:   ld    c,(hl)
        ld    a,(bc)                ; B = 0: cart bank 0 at 0x0000
        inc   hl
        dec   de
        ld    a,d
        or    e
        jr    nz,pw_l
        ret

; walk the range table: for each [config, start, length] the RAM config is
; set and the op (pg_opc's call) runs with HL = start, DE = length
pg_walk:
        ld    hl,pg_tab
pk_l:   ld    a,(hl)
        or    a
        ret   z
        inc   hl
        push  hl
        ld    bc,GA_PORT
        out   (c),a
        ld    e,(hl)
        inc   hl
        ld    d,(hl)
        inc   hl
        ld    c,(hl)
        inc   hl
        ld    b,(hl)
        ex    de,hl                 ; HL = start
        ld    d,b
        ld    e,c                   ; DE = length
pg_opc: call  pg_sum                ; (patched: the operation)
        pop   hl
        ld    de,4
        add   hl,de
        jr    pk_l

; pg_csum += the DE bytes at HL
pg_sum: ld    bc,(pg_csum)
ps_l:   ld    a,(hl)
        add   a,c
        ld    c,a
        jr    nc,ps_n
        inc   b
ps_n:   inc   hl
        dec   de
        ld    a,d
        or    e
        jr    nz,ps_l
        ld    (pg_csum),bc
        ret

; the range back from the save (read mode): HL = start, DE = length
pg_rd:  ld    b,d
        ld    c,e
        ex    de,hl
        ld    hl,(pg_off)
        ldir
        ld    (pg_off),hl
        ret

; save: the live pc past this 3-byte opcode into the slot (the saved state
; resumes there), the checksum pass, the header, the ranges, stop (= commit)
pg_save:
        push  ix
        pop   de
        inc   de
        inc   de
        inc   de
        ld    hl,(CURSLOT)
        inc   hl
        ld    (hl),e
        inc   hl
        ld    (hl),d
        ld    hl,0
        ld    (pg_csum),hl
        ld    hl,pg_sum
        ld    (pg_opc+1),hl
        call  pg_walk
        ld    hl,(pg_csum)
        ld    (pg_hdr+12),hl
        ld    a,(GM_TRACK)
        ld    (pg_hdr+7),a
        ld    hl,(CURSLOT)
        ld    (pg_hdr+8),hl
        call  pg_w6                 ; write mode (+ the settle)
        ld    hl,pg_hdr
        ld    de,16
        call  pg_wr
        ld    hl,pg_wr
        ld    (pg_opc+1),hl
        call  pg_walk
        call  pg_out                ; stop = commit; waits for the ROM
        call  pg_vfyr               ; read back: A = 0 ok / 2 failed
        jp    pg_exit

; PICOGX-RETRY (HW-31b rev 2: a READ straight after the commit is not
; taken): up to 10 read-backs, each after ~100 ms -> A = 0 / 2
pg_vfyr:
        ld    b,10
pvr_l:  push  bc
        ld    hl,100
pvr_w:  call  pg_dly
        dec   hl
        ld    a,h
        or    l
        jr    nz,pvr_w
        call  pg_vfy
        pop   bc
        or    a
        ret   z
        djnz  pvr_l
        ret

; load: read mode; magic, version, build, length and checksum
; must all agree before a single byte is restored
pg_load:
        ld    a,(ix+1)              ; this opcode's result var
        ld    (pg_rv),a
        call  pg_in
        jp    c,pl_no               ; read mode never showed: refused
        ld    hl,0
        ld    de,pg_hdr
        ld    b,7
pl_h:   ld    a,(de)                ; "ZKSV", 1, BUILD_ID
        cp    (hl)
        jr    nz,pl_bad
        inc   hl
        inc   de
        djnz  pl_h
        ld    hl,(8)                ; SAVELOAD-FRESH: no slot rule - the saved
        ld    (SL_SLOT),hl          ; script's slot, for sl_rst
        or    a
        ld    hl,(10)
        ld    de,PG_TOTAL
        sbc   hl,de                 ; (carry clear)
        jr    nz,pl_bad
        ld    hl,0
        ld    (pg_csum),hl
        ld    hl,16                 ; the checksum over the saved data
        ld    de,PG_TOTAL
        call  pg_sum
        ld    hl,(12)
        ld    de,(pg_csum)
        or    a
        sbc   hl,de
        jr    nz,pl_bad
        ld    a,(7)
        ld    (pg_trk),a            ; the saved music track
        ld    hl,16
        ld    (pg_off),hl
        ld    hl,pg_rd
        ld    (pg_opc+1),hl
        call  pg_walk               ; restore
        call  pg_out
        xor   a
        call  pg_exit               ; config, RMR2, interrupts back
        ld    a,(pg_rv)             ; the result (3) in the restored vars
        call  varaddr
        ld    (hl),3
        inc   hl
        ld    (hl),0                ; (the restored slot runs from its saved
        ld    a,(pg_trk)            ; pc in the next pass: sl_rst) the music
        ld    c,a
        call  gms_have
        ld    a,7
        ld    (RD_DIRTY),a          ; every band redrawn
        ld    (RD_SHOWN),a
        scf
        ret
pl_bad: call  pg_out
pl_no:  ld    a,5
        jp    pg_exit
pgx_code_end:
        ent
pgx_code_len    equ   pgx_code_end - PGC
        assert pgx_code_len <= PGC_MAX  ; the trace area, to DLG_NUM

pgx_data_img:
        disp  PGD
; the ranges (HYPOTHESES.md PICOGX-SAVE D2'): config, start, length
pg_tab: defb  0xC5
        defw  0x6000, 0x0D00        ; bank 5: CURRENT_ROOM, VERBTAB, OBJLOOK,
                                    ; RESMAP, INVTAB, OBJXY, SENTQ, OBJID...
        defb  0xC0
        defw  0x6B00, 0x1100        ; block 1: the costume slot's workspace and
                                    ; the actor core's variables (to 0x7BFF)
        defb  0xC0
        defw  0x9000, 0x06B0        ; VARS, SLOTS, DELAYS, engine state, verb
                                    ; names, COSTUMES, FLASHL
        defb  0xC0
        defw  0x9B60, 0x0310        ; OBJTAB
        defb  0xC0
        defw  0xA800, 0x0010        ; camera / user state
        defb  0xC0
        defw  0xB2A0, 0x0160        ; COMMON..ACT_B2, PAL_RAM
        defb  0
pg_hdr: defb  "ZKSV", 1
        defw  BUILD_ID
        defb  0                     ; +7 the music track
        defw  0                     ; +8 CURSLOT
        defw  PG_TOTAL              ; +10 the data length
        defw  0                     ; +12 the checksum
        defw  0
pg_act:   defb  0
pg_rmr:   defb  0
pg_cfg:   defb  0
pg_res:   defb  0
pg_ie:    defb  0
pg_rv:    defb  0
pg_trk:   defb  0
pg_csum:  defw  0
pg_off:   defw  0

; PICOGX-ROBUST helpers (code in the data image - the code block is full).
PG_TIN          equ   500           ; read mode: ~0.5 s of ~1 ms polls
PG_TOUT         equ   2000          ; the ROM back after a stop: ~2 s a try
PG_WSET         equ   50            ; write mode settle: ~50 ms (HW-31b)
; A = a hardware colour -> the border (GA pen 0x10); BC, E
pg_bord:
        ld    bc,GA_PORT
        ld    e,0x10
        out   (c),e
        out   (c),a
        ret
; ~1 ms
pg_dly: push  bc
        ld    b,0
pdl:    djnz  pdl
        pop   bc
        ret
; Z = cart bank 0 shows this module's ROM image (8 bytes); HL, DE, B, A
pg_isrom:
        ld    hl,pgx_code_img
        ld    de,PGC
        ld    b,8
pir:    ld    a,(de)
        cp    (hl)
        ret   nz
        inc   hl
        inc   de
        djnz  pir
        ret
; read mode on: NC = it shows; C = never (the stop sent, the ROM back)
pg_in:  ld    bc,5
        call  pg_cmd
        ld    a,0x55                ; blue: waiting for read mode
        call  pg_bord
        ld    hl,PG_TIN
pin:    push  hl
        call  pg_isrom
        pop   hl
        jr    nz,pin_ok
        call  pg_dly
        dec   hl
        ld    a,h
        or    l
        jr    nz,pin
        call  pg_out
        scf
        ret
pin_ok: call  pg_dly                ; settle
        ld    a,0x54
        call  pg_bord
        or    a
        ret
; stop, and wait for the ROM image (never returns without it: the stop is
; re-sent every ~2 s)
pg_out: ld    bc,7
        call  pg_cmd
        ld    a,0x4C                ; red: waiting for the ROM
        call  pg_bord
        ld    hl,PG_TOUT
pout:   call  pg_dly
        push  hl
        call  pg_isrom
        pop   hl
        jr    z,pout_ok
        dec   hl
        ld    a,h
        or    l
        jr    nz,pout
        jr    pg_out
pout_ok:
        ld    a,0x54
        jp    pg_bord
; write mode on, then the settle (nothing to poll: reads would be stored)
pg_w6:  ld    bc,6
        call  pg_cmd
        ld    a,0x4A                ; yellow: writing
        call  pg_bord
        ld    hl,PG_WSET
pw6:    call  pg_dly
        dec   hl
        ld    a,h
        or    l
        jr    nz,pw6
        ret
; the save read back: header and checksum -> A = 0 (ok) / 2 (failed)
pg_vfy: call  pg_in
        ld    a,2
        ret   c
        ld    hl,0
        ld    de,pg_hdr
        ld    b,16
pvh:    ld    a,(de)
        cp    (hl)
        jr    nz,pv_bad
        inc   hl
        inc   de
        djnz  pvh
        ld    hl,0
        ld    (pg_csum),hl
        ld    hl,16
        ld    de,PG_TOTAL
        call  pg_sum
        ld    hl,(pg_hdr+12)
        ld    de,(pg_csum)
        or    a
        sbc   hl,de
        jr    nz,pv_bad
        call  pg_out
        xor   a
        ret
pv_bad: call  pg_out
        ld    a,2
        ret
pgx_data_end:
        ent
pgx_data_len    equ   pgx_data_end - PGD
        assert pgx_data_len <= PGD_MAX
        assert 16 + PG_TOTAL <= 0x4000  ; the save is read at 0x0000-0x3FFF
