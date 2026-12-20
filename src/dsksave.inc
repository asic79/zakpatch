; SPDX-FileCopyrightText: 2026 asic79
; SPDX-License-Identifier: GPL-3.0-or-later
; dsksave.inc - DISK-SAVE (SAVE-PLAN, owner 2026-11-26): the game saved to a
; disk drive - the 6128 Plus's own, an external one, a Gotek / HxC - through
; the cart's own uPD765 driver (the Plus's AMSDOS lives on its system
; cartridge, which ours replaces).  One file, ZAKSAVE.SAV, user 0, on an
; AMSDOS DATA-format disk (40 tracks, sectors C1-C9 of 512 bytes, 1 KB
; blocks, the directory in blocks 0-1): a normal AMSDOS binary file (its
; 128-byte header, then the PicoGX save image: the 16-byte ZKSV header and
; the same RAM ranges, src/pgxsave.inc) - 10,688 bytes, 11 blocks.  A save
; reuses the file's blocks, else takes free ones; a load checks the header,
; the build, the slot and the checksum before a byte is restored.
;
; Cart page 0 (mapped by dsk_go, src/sd_data.inc).  The image and the
; directory are built in RAM bank 7 (config C7 at 0x4000); interrupts are
; off whenever bank 7 is mapped - the music refill expects bank 5 there -
; and while the FDC transfers a sector.  The spin-up wait and the seeks run
; with interrupts on and bank 5 mapped.
;
; dsk_run: C = the action (0x40 load, 0x80 save), IX = the opcode's pc,
; config C5, page 0 at 0x0000, interrupts on.  Returns:
;   A = 0xFF, NC   no disk controller (a GX4000)
;   A = result, NC saved (0), or failed: SL_* (the reason - script 8 prints
;                  it at the top, SAVE-MSG)
;   C              restored: DK_MUS = the saved music track (dsk_go ends it)

FDC_MSR         equ   0xFB7E
FDC_MOT         equ   0xFA7E
DK_IMG          equ   0x4000                ; bank 7: the file (header + image)
DK_DIR          equ   0x7000                ; bank 7: the directory (4 sectors)
DK_BL           equ   0x7800                ; bank 7: the file's 11 blocks
DK_BM           equ   0x7810                ; bank 7: the used-block bitmap (180)
DK_NBLK         equ   11
DK_LEN          equ   128 + 16 + PG_TOTAL   ; the file, its AMSDOS header included
DK_RECS         equ   (DK_LEN + 127) / 128
        assert DK_NBLK * 1024 >= DK_LEN && DK_RECS <= 128 && DK_IMG + DK_LEN <= DK_DIR
; RAM (0xBE50-0xBE7E: free since SAVE-PLAN removed the passwords)
DK_TRK          equ   0xBE50                ; the head's track (0xFF unknown)
DK_ST           equ   0xBE51                ; the last result phase (7 bytes)
DK_ACT          equ   0xBE58                ; the action
DK_ENT          equ   0xBE59                ; word: the file's directory entry (0)
DK_FREE         equ   0xBE5B                ; word: a free directory entry (0)
DK_SUM          equ   0xBE5D                ; word: the data's byte sum
DK_CMD          equ   0xBE5F                ; the transfer command (0x45 / 0x46)
DK_MUS          equ   0xBE60                ; the restored music track
DK_RMR          equ   0xBE61                ; dsk_go: the caller's RMR2
DK_RV           equ   0xBE62                ; dsk_go: the opcode's result var
DK_N            equ   0xBE63                ; a counter
DK_TRY          equ   0xBE64                ; the retries left
        assert DK_TRY < 0xBE7F              ; RRFLAG

; SAVELOAD-BLANK (owner 2026-12-19): the whole screen black for a save /
; load - the transfer's interrupts-off stretches froze the splits (the room
; in the verbs' mode / inks or the reverse).  Inks 0-15 black now (the ASIC
; visible, interrupts off around the writes), RR_BLANK = 2: while the
; splits run, at_room keeps the room band's inks 0-3 black (RR_BLANK) and
; at_verbs the verbs band's (2).  The next pass's cam_pass unblanks
; (RR_BLANK is outside the saved ranges).  Called with cart bank 0 at
; 0x0000 (RMR2 0xA0: pgx_go, dsk_run); keeps the interrupt state.
; Clobbers AF BC HL.
sl_blank0:
        ld    a,i                   ; P/V = IFF2
        di
        push  af
        ld    bc,GA_PORT
        ld    a,0xB8                ; + the ASIC at 0x4000
        out   (c),a
        ld    hl,ASIC_PAL
        ld    b,32
slb_l:  ld    (hl),0
        inc   hl
        djnz  slb_l
        ld    a,2
        ld    (RR_BLANK),a
        ld    b,GA_PORT >> 8
        ld    a,0xA0
        out   (c),a
        pop   af
        ret   po                    ; interrupts were off: stay off
        ei
        ret

dsk_run:
        ld    a,c
        ld    (DK_ACT),a
        call  sl_blank0             ; SAVELOAD-BLANK
        ld    bc,FDC_MSR
        in    a,(c)
        and   0xC0
        cp    0x80                  ; an idle uPD765: RQM, not DIO
        jr    nz,dk_nofdc           ; no controller (open bus: 0xFF)
        ld    a,0xFF
        ld    (DK_TRK),a
        ld    bc,FDC_MOT
        ld    a,1
        out   (c),a                 ; the motor on
        ld    a,0x55                ; SAVELOAD-BLANK (owner): the border blue
        call  dk_bord               ; while the disk works (as the PicoGX's)
        ld    a,50
        call  dk_wait               ; 1 s to spin up
        ld    a,0x03                ; SPECIFY: step rate, head unload / load,
        call  dk_out                ; no DMA (as AMSDOS)
        ld    a,0xA1
        call  dk_out
        ld    a,0x03
        call  dk_out
        call  dk_recal              ; (may fail: an 80-track drive from far
        call  dk_recal              ; out - the second must reach track 0)
        jr    c,dk_nodisk
        jr    dk_ready
dk_nofdc:
        ld    a,0xFF
        ret
dk_ready:
        ld    a,0x04                ; SENSE DRIVE STATUS: ST3 bit 5 = ready
        call  dk_out
        xor   a
        call  dk_out
        call  dk_in
        and   0x20
        jr    z,dk_nodisk
        ld    a,0x4A                ; READ ID: the first sector's id
        call  dk_out
        xor   a
        call  dk_out
        call  dk_res
        ld    a,(DK_ST)
        and   0xC0
        jr    nz,dk_baddisk
        ld    a,(DK_ST+5)           ; R: 0xC1-0xC9 on a DATA disk
        and   0xF0
        cp    0xC0
        jr    nz,dk_notdata
        call  dk_rddir
        jr    c,dk_baddisk
        call  dk_scan
        ld    a,(DK_ACT)
        and   0xE0
        cp    0x40
        jp    z,dk_load
        jp    dk_save

; SAVE-MSG (owner 2026-12-20): a failure's result is its reason; the save
; screen's script 8 prints it at the top (tools/mkbundle.py SAVE_MSGS - the
; same codes), nothing at the bottom.  Since SAVE-NOSLOT a failed save goes
; back to the click wait as a saved one does, a failed load (not 3) stays on
; the screen.
SL_NODISK       equ   20
SL_DISKERR      equ   21
SL_FORMAT       equ   22
SL_FULL         equ   23
SL_NOSAVE       equ   8                     ; the original's line
SL_OTHER        equ   24
SL_NODEV        equ   25                    ; sl_none (src/zak.asm)
dk_nodisk:
        ld    a,SL_NODISK
        jr    dk_fail
dk_baddisk:
        ld    a,SL_DISKERR
        jr    dk_fail
dk_notdata:
        ld    a,SL_FORMAT
; A = the reason: NC - carry is "restored" to dsk_go (dk_recal fails with
; carry set: kept, it took the restore path - a pass restarted on nothing)
dk_fail:
        or    a
; A = the result: the motor off (A, F kept)
dk_off:
        push  af
        ld    a,0x54                ; SAVELOAD-BLANK: the border black again
        call  dk_bord
        ld    bc,FDC_MOT
        xor   a
        out   (c),a
        pop   af
        ret

; A = a hardware colour -> the border (GA pen 16, as pgxsave's pg_bord);
; BC kept
dk_bord:
        push  bc
        ld    bc,GA_PORT
        push  af
        ld    a,0x10
        out   (c),a
        pop   af
        out   (c),a
        pop   bc
        ret

; A = frames to wait (SPR_FRM, 50 a second; interrupts on)
dk_wait:
        ld    b,a
        ld    a,(SPR_FRM)
        ld    c,a
dkw_l:  ld    a,(SPR_FRM)
        sub   c
        cp    b
        jr    c,dkw_l
        ret

; ---- the FDC: a command byte out, a result byte in, the result phase
dk_out: push  bc
        push  af
        ld    bc,FDC_MSR
dko_w:  in    a,(c)
        and   0xC0
        cp    0x80                  ; RQM, the CPU writes
        jr    nz,dko_w
        pop   af
        inc   c
        out   (c),a
        pop   bc
        ret
dk_in:  push  bc
        ld    bc,FDC_MSR
dki_w:  in    a,(c)
        and   0xC0
        cp    0xC0                  ; RQM, the CPU reads
        jr    nz,dki_w
        inc   c
        in    a,(c)
        pop   bc
        ret
dk_res: ld    hl,DK_ST              ; the 7-byte result phase
        ld    b,7
dkr_l:  call  dk_in
        ld    (hl),a
        inc   hl
        djnz  dkr_l
        ret

; SENSE INTERRUPT until the seek / recalibrate ends -> carry = failed
dk_sense:
        ld    a,0x08
        call  dk_out
        call  dk_in                 ; ST0
        cp    0x80                  ; "invalid": nothing pending yet
        jr    z,dk_sense
        ld    b,a
        call  dk_in                 ; the cylinder
        bit   5,b                   ; SE: seek end
        jr    z,dk_sense
        ld    a,b
        and   0xD0                  ; abnormal / EC
        ret   z
        scf
        ret
dk_recal:
        ld    a,0x07
        call  dk_out
        xor   a
        call  dk_out
        call  dk_sense
        ret   c
        xor   a
        ld    (DK_TRK),a
        ret
; A = the track: seek there (carry = failed)
dk_seek:
        ld    hl,DK_TRK
        cp    (hl)
        ret   z
        ld    (hl),a
        push  af
        ld    a,0x0F
        call  dk_out
        xor   a
        call  dk_out
        pop   af
        call  dk_out
        call  dk_sense
        ret   nc
        ld    a,0xFF
        ld    (DK_TRK),a
        scf
        ret

; one sector: A = the command (0x45 write, 0x46 read), D = the track, E =
; the sector id, HL = its 512 bytes in bank 7 -> carry = failed (3 tries)
dk_xfer:
        ld    (DK_CMD),a
        ld    a,3
        ld    (DK_TRY),a
dkx_try:
        push  hl
        push  de
        ld    a,d
        call  dk_seek
        pop   de
        pop   hl
        ret   c
        push  hl
        di
        ld    a,0xC7                ; bank 7 at 0x4000
        call  cfg_set
        ld    a,(DK_CMD)
        call  dk_out
        xor   a
        call  dk_out                ; drive 0, head 0
        ld    a,d
        call  dk_out                ; C
        xor   a
        call  dk_out                ; H
        ld    a,e
        call  dk_out                ; R
        ld    a,2
        call  dk_out                ; N: 512 bytes
        ld    a,e
        call  dk_out                ; EOT: this sector only
        ld    a,0x2A
        call  dk_out                ; GPL
        ld    a,0xFF
        call  dk_out                ; DTL
        ld    bc,FDC_MSR
        ld    a,(DK_CMD)
        cp    0x46
        jr    nz,dkx_w
dkx_r:  in    a,(c)                 ; read: a byte each time RQM shows
        jp    p,dkx_r
        and   0x20                  ; EXM gone: the transfer ended
        jr    z,dkx_end
        inc   c
        in    a,(c)
        ld    (hl),a
        inc   hl
        dec   c
        jr    dkx_r
dkx_w:  in    a,(c)                 ; write
        jp    p,dkx_w
        and   0x20
        jr    z,dkx_end
        inc   c
        ld    a,(hl)
        out   (c),a
        inc   hl
        dec   c
        jr    dkx_w
dkx_end:
        push  de
        call  dk_res
        pop   de
        ld    a,0xC5
        call  cfg_set
        ei
        pop   hl
        ld    a,(DK_ST)             ; no TC on the CPC: "end of cylinder"
        and   0xC0                  ; (ST0 0x40, ST1 0x80, ST2 0) is the
        jr    z,dkx_ok              ; normal end of a one-sector transfer
        cp    0x40
        jr    nz,dkx_bad
        ld    a,(DK_ST+1)
        cp    0x80
        jr    nz,dkx_bad
        ld    a,(DK_ST+2)
        or    a
        jr    nz,dkx_bad
dkx_ok: or    a
        ret
dkx_bad:
        ld    a,(DK_ST+1)
        and   0x02                  ; NW: write-protected - no retry
        jr    nz,dkx_fail
        ld    a,(DK_TRY)
        dec   a
        ld    (DK_TRY),a
        jr    z,dkx_fail
        push  hl
        push  de
        call  dk_recal              ; a fresh seek, then again
        pop   de
        pop   hl
        jp    dkx_try
dkx_fail:
        scf
        ret

; block A, half B (0 / 1) -> D = the track, E = the sector id
dk_bts: ld    l,a
        ld    h,0
        add   hl,hl
        ld    a,l
        add   a,b
        ld    l,a                   ; HL = the logical sector (< 360)
        jr    nc,dkb_1
        inc   h
dkb_1:  ld    d,0
        ld    bc,-9
dkb_l:  add   hl,bc
        jr    nc,dkb_e
        inc   d
        jr    dkb_l
dkb_e:  ld    a,l
        add   a,9 + 0xC1
        ld    e,a
        ret

; one block (1 KB): A = the block, HL = bank 7, (DK_CMD) the command ->
; carry = failed; HL past it
dk_block:
        ld    (DK_BK),a
        push  hl
        ld    b,0
        call  dk_bts                ; D, E (HL, BC clobbered)
        pop   hl
        ld    a,(DK_CMD)
        call  dk_xfer               ; (keeps HL)
        ret   c
        inc   h
        inc   h                     ; + 512
        push  hl
        ld    a,(DK_BK)
        ld    b,1
        call  dk_bts
        pop   hl
        ld    a,(DK_CMD)
        call  dk_xfer
        ret   c
        inc   h
        inc   h
        ret

; the directory (blocks 0, 1) -> DK_DIR
dk_rddir:
        ld    a,0x46
        ld    (DK_CMD),a
        ld    hl,DK_DIR
        xor   a
        call  dk_block
        ret   c
        ld    a,1
        jp    dk_block

; the directory scanned (interrupts off, bank 7): DK_ENT = ZAKSAVE.SAV's
; entry (user 0, extent 0) or 0, DK_FREE = the first free entry or 0, DK_BM
; = the blocks in use (0, 1 and every file's)
dk_scan:
        push  ix                    ; (the script's pc)
        di
        ld    a,0xC7
        call  cfg_set
        ld    hl,0
        ld    (DK_ENT),hl
        ld    (DK_FREE),hl
        ld    hl,DK_BM
        ld    b,23
dks_c:  ld    (hl),0
        inc   hl
        djnz  dks_c
        ld    a,0x03
        ld    (DK_BM),a             ; blocks 0, 1: the directory
        ld    ix,DK_DIR
        ld    a,64
        ld    (DK_N),a
dks_l:  ld    a,(ix+0)
        cp    0xE5
        jr    nz,dks_used
        ld    hl,(DK_FREE)
        ld    a,h
        or    l
        jr    nz,dks_nx
        ld    (DK_FREE),ix
        jr    dks_nx
dks_used:
        cp    16
        jr    nc,dks_nx             ; not a file entry
        push  ix
        pop   hl
        ld    de,16
        add   hl,de
        ld    b,16
dks_b:  ld    a,(hl)
        or    a
        call  nz,dk_bmset
        inc   hl
        djnz  dks_b
        ld    a,(ix+0)
        or    a
        jr    nz,dks_nx
        ld    a,(ix+12)
        or    a
        jr    nz,dks_nx             ; a later extent
        push  ix
        pop   hl
        inc   hl
        ld    de,dk_name
        ld    b,11
dks_n:  ld    a,(de)
        xor   (hl)
        and   0x7F                  ; (the attribute bits)
        jr    nz,dks_nx
        inc   hl
        inc   de
        djnz  dks_n
        ld    (DK_ENT),ix
dks_nx: ld    de,32
        add   ix,de
        ld    a,(DK_N)
        dec   a
        ld    (DK_N),a
        jr    nz,dks_l
        ld    a,0xC5
        call  cfg_set
        ei
        pop   ix
        ret
; A = a block: its bitmap bit set (keeps HL, B)
dk_bmset:
        cp    180
        ret   nc
        push  hl
        push  bc
        ld    c,a
        srl   a
        srl   a
        srl   a
        ld    l,a
        ld    h,0
        ld    de,DK_BM
        add   hl,de
        ld    a,c
        and   7
        ld    b,a
        ld    a,1
        jr    z,dkm_s
dkm_l:  add   a,a
        djnz  dkm_l
dkm_s:  or    (hl)
        ld    (hl),a
        pop   bc
        pop   hl
        ret

; ---- save
dk_save:
        push  ix                    ; the resume pc: past this 3-byte opcode
        pop   de                    ; (pg_save's rule)
        inc   de
        inc   de
        inc   de
        ld    hl,(CURSLOT)
        inc   hl
        ld    (hl),e
        inc   hl
        ld    (hl),d
        call  dk_build              ; the file image in bank 7
        call  dk_alloc              ; its blocks -> DK_BL; carry = disk full
        jr    nc,dks_go
        ld    a,SL_FULL
        jp    dk_fail
dks_go: ld    a,0x45
        ld    (DK_CMD),a
        ld    hl,DK_IMG
        ld    a,DK_NBLK
        ld    (DK_N),a
        ld    de,DK_BL
dksv_l: push  de
        di                          ; the block number (bank 7)
        ld    a,0xC7
        call  cfg_set
        ld    a,(de)
        push  af
        ld    a,0xC5
        call  cfg_set
        ei
        pop   af
        call  dk_block
        pop   de
        jp    c,dk_baddisk
        inc   de
        ld    a,(DK_N)
        dec   a
        ld    (DK_N),a
        jr    nz,dksv_l
        call  dk_entry              ; the directory entry; HL = its sector
        ld    a,0x45
        ld    (DK_CMD),a
        ld    de,DK_DIR             ; sector index = (entry - DK_DIR) / 512
        or    a
        sbc   hl,de
        ld    a,h
        srl   a                     ; 0-3
        ld    l,0
        add   a,a
        add   a,DK_DIR >> 8
        ld    h,a                   ; HL = that sector's 512 bytes
        rrca
        and   3                     ; (DK_DIR is 0x7000: the index again)
        add   a,0xC1
        ld    e,a
        ld    d,0                   ; track 0
        ld    a,0x45
        call  dk_xfer
        jp    c,dk_baddisk
        xor   a                     ; saved
        jp    dk_off

; the file image: the AMSDOS header, the ZKSV header, the ranges (the sum)
dk_build:
        di
        ld    a,0xC7
        call  cfg_set
        ld    hl,DK_IMG             ; the AMSDOS header: zeros, then fields
        ld    b,128 + 16
dkh_z:  ld    (hl),0
        inc   hl
        djnz  dkh_z
        ld    hl,dk_name
        ld    de,DK_IMG + 1
        ld    bc,11
        ldir
        ld    a,2
        ld    (DK_IMG + 18),a       ; binary
        ld    hl,0x4000
        ld    (DK_IMG + 21),hl      ; load address
        ld    hl,DK_LEN - 128
        ld    (DK_IMG + 24),hl      ; logical length
        ld    (DK_IMG + 64),hl      ; the real length (24 bits)
        ld    hl,DK_IMG             ; its checksum: bytes 0-66
        ld    de,0
        ld    b,67
dkh_s:  ld    a,(hl)
        add   a,e
        ld    e,a
        jr    nc,dkh_n
        inc   d
dkh_n:  inc   hl
        djnz  dkh_s
        ld    (DK_IMG + 67),de
        ld    hl,dk_magic           ; ZKSV, version, BUILD_ID
        ld    de,DK_IMG + 128
        ld    bc,7
        ldir
        ld    a,(GM_TRACK)
        ld    (DK_IMG + 128 + 7),a
        ld    hl,(CURSLOT)
        ld    (DK_IMG + 128 + 8),hl
        ld    hl,PG_TOTAL
        ld    (DK_IMG + 128 + 10),hl
        ld    hl,0
        ld    (DK_SUM),hl
        push  ix                    ; (the script's pc)
        ld    hl,DK_IMG + 144       ; the ranges, through the ACT_TILE bounce
        ld    (DK_IP),hl
        ld    hl,dk_tab
dkbr_l: ld    a,(hl)
        or    a
        jr    z,dkbr_e
        ld    (DK_N),a              ; the range's config
        inc   hl
        ld    c,(hl)
        inc   hl
        ld    b,(hl)                ; BC = the source
        inc   hl
        ld    e,(hl)
        inc   hl
        ld    d,(hl)                ; DE = the length
        inc   hl
        push  hl
        push  de
        pop   ix                    ; IX = the bytes left
dkbr_c: call  dk_chunk              ; DK_CH = min(256, left); Z = none left
        jr    z,dkbr_nx
        ld    a,(DK_N)
        call  cfg_set
        ld    h,b
        ld    l,c
        ld    de,ACT_TILE
        ld    bc,(DK_CH)
        ldir                        ; -> the bounce
        ld    (DK_TMPH),hl          ; the next source
        ld    a,0xC7
        call  cfg_set
        ld    de,(DK_IP)
        ld    hl,ACT_TILE
        ld    bc,(DK_CH)
dkbr_s: ld    a,(hl)                ; -> the image, summed
        ld    (de),a
        push  hl
        ld    hl,(DK_SUM)
        add   a,l
        ld    l,a
        jr    nc,dkbr_2
        inc   h
dkbr_2: ld    (DK_SUM),hl
        pop   hl
        inc   hl
        inc   de
        dec   bc
        ld    a,b
        or    c
        jr    nz,dkbr_s
        ld    (DK_IP),de
        call  dk_left               ; IX -= DK_CH
        ld    bc,(DK_TMPH)
        jr    dkbr_c
dkbr_nx:
        pop   hl                    ; the next table entry
        jr    dkbr_l
dkbr_e: pop   ix
        ld    hl,(DK_SUM)
        ld    (DK_IMG + 128 + 12),hl
        ld    a,0xC5
        call  cfg_set
        ei
        ret
; IX = the bytes left -> DK_CH = min(256, IX); Z = nothing left
dk_chunk:
        push  ix
        pop   hl
        ld    a,h
        or    l
        ret   z
        ld    a,h
        or    a
        jr    z,dkch_s
        ld    hl,256
dkch_s: ld    (DK_CH),hl
        or    1                     ; NZ
        ret
; IX -= DK_CH
dk_left:
        push  ix
        pop   hl
        push  bc
        ld    bc,(DK_CH)
        or    a
        sbc   hl,bc
        pop   bc
        push  hl
        pop   ix
        ret

; the file's blocks -> DK_BL: its own (an entry with 11 blocks), else 11
; free ones and a free entry.  Carry = no room.  (Interrupts off, bank 7.)
dk_alloc:
        di
        ld    a,0xC7
        call  cfg_set
        ld    hl,(DK_ENT)
        ld    a,h
        or    l
        jr    z,dka_new
        ld    de,16 + DK_NBLK - 1
        add   hl,de
        ld    a,(hl)                ; its 11th block
        or    a
        jr    z,dka_new             ; too short: a fresh file
        ld    hl,(DK_ENT)
        ld    de,16
        add   hl,de
        ld    de,DK_BL
        ld    bc,DK_NBLK
        ldir
        jr    dka_ok
dka_new:
        ld    hl,(DK_ENT)           ; a short file of ours: its entry reused
        ld    a,h
        or    l
        jr    nz,dka_ent
        ld    hl,(DK_FREE)
        ld    a,h
        or    l
        jr    z,dka_full
        ld    (DK_ENT),hl
dka_ent:
        ld    de,DK_BL              ; 11 free blocks from block 2
        ld    c,2
        ld    b,DK_NBLK
dka_f:  ld    a,c
        cp    180
        jr    nc,dka_full
        push  bc
        push  de
        call  dk_bmtst              ; Z = free
        pop   de
        pop   bc
        jr    nz,dka_n
        ld    a,c
        ld    (de),a
        inc   de
        dec   b
        jr    z,dka_ok
dka_n:  inc   c
        jr    dka_f
dka_ok: ld    a,0xC5
        call  cfg_set
        ei
        or    a
        ret
dka_full:
        ld    a,0xC5
        call  cfg_set
        ei
        scf
        ret
; A = a block -> Z = free (its bitmap bit clear)
dk_bmtst:
        ld    c,a
        srl   a
        srl   a
        srl   a
        ld    l,a
        ld    h,0
        ld    de,DK_BM
        add   hl,de
        ld    a,c
        and   7
        ld    b,a
        ld    a,1
        jr    z,dkt_s
dkt_l:  add   a,a
        djnz  dkt_l
dkt_s:  and   (hl)
        ret

; the directory entry filled (bank 7): user 0, the name, extent 0, the
; records, the blocks -> HL = the entry
dk_entry:
        di
        ld    a,0xC7
        call  cfg_set
        ld    hl,(DK_ENT)
        push  hl
        ld    b,32
dke_z:  ld    (hl),0
        inc   hl
        djnz  dke_z
        pop   hl
        push  hl
        inc   hl
        ex    de,hl
        ld    hl,dk_name
        ld    bc,11
        ldir                        ; DE = +12
        ld    hl,3
        add   hl,de
        ld    (hl),DK_RECS          ; +15
        inc   hl
        ex    de,hl
        ld    hl,DK_BL
        ld    bc,DK_NBLK
        ldir                        ; +16..
        pop   hl
        ld    a,0xC5
        call  cfg_set
        ei
        ret

; ---- load
dk_load:
        ld    hl,(DK_ENT)
        ld    a,h
        or    l
        jr    nz,dkl_go
        ld    a,SL_NOSAVE
        jp    dk_fail
dkl_go: di                          ; its blocks (bank 7)
        ld    a,0xC7
        call  cfg_set
        ld    de,16
        add   hl,de
        ld    de,DK_BL
        ld    bc,DK_NBLK
        ldir
        ld    a,0xC5
        call  cfg_set
        ei
        ld    a,0x46
        ld    (DK_CMD),a
        ld    hl,DK_IMG
        ld    a,DK_NBLK
        ld    (DK_N),a
        ld    de,DK_BL
dkl_l:  push  de
        di
        ld    a,0xC7
        call  cfg_set
        ld    a,(de)
        push  af
        ld    a,0xC5
        call  cfg_set
        ei
        pop   af
        or    a
        jr    z,dkl_bad0            ; a short file
        call  dk_block
        pop   de
        jp    c,dk_baddisk
        inc   de
        ld    a,(DK_N)
        dec   a
        ld    (DK_N),a
        jr    nz,dkl_l
        call  dk_check              ; header, build, slot, length, sum
        jr    nc,dkl_ok
dkl_bad:
        ld    a,SL_OTHER
        jp    dk_fail
dkl_bad0:
        pop   de
        jr    dkl_bad
dkl_ok: call  dk_restore
        xor   a
        call  dk_off
        scf                         ; restored
        ret

; the image's ZKSV header and sum -> carry = refused (bank 7, interrupts off)
dk_check:
        di
        ld    a,0xC7
        call  cfg_set
        ld    hl,DK_IMG + 128
        ld    de,dk_magic
        ld    b,7
dkc_m:  ld    a,(de)
        cp    (hl)
        jr    nz,dkc_no
        inc   hl
        inc   de
        djnz  dkc_m
        ld    hl,(DK_IMG + 128 + 8) ; SAVELOAD-FRESH: no slot rule - the saved
        ld    (SL_SLOT),hl          ; script's slot, for sl_rst
        or    a
        ld    hl,(DK_IMG + 128 + 10)
        ld    de,PG_TOTAL
        sbc   hl,de
        jr    nz,dkc_no
        ld    a,(DK_IMG + 128 + 7)
        ld    (DK_MUS),a
        ld    hl,DK_IMG + 144
        ld    bc,PG_TOTAL
        ld    de,0
dkc_s:  ld    a,(hl)
        add   a,e
        ld    e,a
        jr    nc,dkc_n
        inc   d
dkc_n:  inc   hl
        dec   bc
        ld    a,b
        or    c
        jr    nz,dkc_s
        ld    hl,(DK_IMG + 128 + 12)
        or    a
        sbc   hl,de
        jr    nz,dkc_no
        ld    a,0xC5
        call  cfg_set
        ei
        or    a
        ret
dkc_no: ld    a,0xC5
        call  cfg_set
        ei
        scf
        ret

; the ranges back from the image (interrupts off throughout: the state is
; whole again before an interrupt sees it)
dk_restore:
        push  ix
        di
        ld    hl,DK_IMG + 144
        ld    (DK_IP),hl
        ld    hl,dk_tab
dkrs_l: ld    a,(hl)
        or    a
        jr    z,dkrs_e
        ld    (DK_N),a
        inc   hl
        ld    c,(hl)
        inc   hl
        ld    b,(hl)                ; BC = the destination
        inc   hl
        ld    e,(hl)
        inc   hl
        ld    d,(hl)
        inc   hl
        push  hl
        push  de
        pop   ix                    ; IX = the bytes left
dkrs_c: call  dk_chunk
        jr    z,dkrs_nx
        ld    a,0xC7
        call  cfg_set
        push  bc
        ld    hl,(DK_IP)
        ld    de,ACT_TILE
        ld    bc,(DK_CH)
        ldir                        ; the image -> the bounce
        ld    (DK_IP),hl
        ld    a,(DK_N)
        call  cfg_set
        pop   de                    ; the destination
        ld    hl,ACT_TILE
        ld    bc,(DK_CH)
        ldir
        ld    b,d
        ld    c,e                   ; the next destination
        call  dk_left
        jr    dkrs_c
dkrs_nx:
        pop   hl
        jr    dkrs_l
dkrs_e: ld    a,0xC5
        call  cfg_set
        ei
        pop   ix
        ret

DK_TMPH         equ   0xBE65                ; word: dk_build's next source
SL_SLOT         equ   DK_TMPH               ; word: a load's saved CURSLOT (sl_rst)
DK_BK           equ   0xBE67                ; dk_block's block
DK_CH           equ   0xBE68                ; word: the chunk's length
DK_IP           equ   0xBE6A                ; word: the image position
        assert DK_IP + 2 <= 0xBE7F          ; (RRFLAG)

; the ranges: src/pgxsave.inc pg_tab's (config, start, length)
dk_tab: defb  0xC5
        defw  0x6000, 0x0D00
        defb  0xC0
        defw  0x6B00, 0x1100
        defb  0xC0
        defw  0x9000, 0x06B0
        defb  0xC0
        defw  0x9B60, 0x0310
        defb  0xC0
        defw  0xA800, 0x0010
        defb  0xC0
        defw  0xB2A0, 0x0160
        defb  0
        assert 0x0D00 + 0x1100 + 0x06B0 + 0x0310 + 0x0010 + 0x0160 == PG_TOTAL
dk_magic:
        defb  "ZKSV", 1
        defw  BUILD_ID
dk_name:
        defb  "ZAKSAVE SAV"
