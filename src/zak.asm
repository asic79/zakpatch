; SPDX-FileCopyrightText: 2026 asic79
; SPDX-License-Identifier: GPL-3.0-or-later
; Zak McKracken CPC 6128+ - merged cartridge: interpreter + room renderer
;
; Step 3 of the handover: one cartridge that runs the verified boot scripts and
; displays what they load.  Cartridge bank 0 holds the boot code, the ROM data
; and two relocated blocks; bank 1 holds the script bundle followed by the room
; resource.  The interpreter is src/v2interp.asm's verified code; the renderer
; is src/room_render.asm's verified code.  Only the addresses moved and the
; call was added - the logic is unchanged on both sides.
;
; Why the scripts moved out of 0xC000: in the video-less interpreter cartridge
; the bundle lived at 0xC000, inside what is now screen RAM.  The renderer
; writes every displayed byte, so the bundle now copies to 0x9740 in static RAM
; (block 2, identical in every RAM configuration), and the dispatch bounds
; check follows it.
;
; RAM map (0x8000-0xBFFF is block 2, stable across every GA configuration):
;
;   0x8000-0x8FD0  interpreter (relocated)      0xA000-0xA7FF  charMap (2048)
;   0x8FE0-0x8FF3  interpreter flags            0xA800-0xB1FF  (free: SCROLL-ROOMS 2b)
;   0x9000-0x91FF  variables (256 x 16 bit)     bank 4 0x5E00  picMap + colorMap (2 x 1920)
;   0x9200-0x921F  slot table (8 x 4)           0xB2A0-0xB2FF  COMMON/SCRB/FR/FL
;   0x9220-0x923F  delay countdowns (8 x 4)     0xB380-0xB4FF  object image buffer
;   0x9300-0x93FF  object state bits            0xB500-0xBE90  renderer (relocated)
;   0x9400-0x94FF  object owners                0xBD60-0xBD85  render scratch
;   0x9500-0x951F  actor costumes               0xBEA0-0xBEDF  banking-test output
;   0x9540-0x973F  dispatch trace (255 x 2)     0xBF00         stack
;   0x9740-0x9FFF  script bundle window
;
; The interrupt vector at 0x0038 jumps straight to the relocated split
; handler's RAM address.  Interrupts stay disabled until the first room render
; arms the raster split, and the render routine brackets itself with di/ei so
; the staging states (which hide the cart window the vector lives in) are never
; interruptible.

 ifndef VISA_CHECK
VISA_CHECK      equ   0                   ; VISA-CODES: 1 (VISA=1 ./build_playable.sh)
 endif                                    ; keeps the airports' visa-code check
; E2E-PCR (2026-12-01): the E2E cart runs on ScummVM fast mode's clock -
; var 25 jiffies a pass for script delays (pace_late's real-time credit
; off) and var 25 x 5 / 6 frames a pass for sounds (snd_age, SND_PCR) - as
; the reference does (ZAK_FAST), so jiffy- and music-timed events agree
; pass for pass (the intro's music cues, the plane's v248 errand; HYPOTHESES
; PLANE-WINDOW, E2E-PASSCLOCK2).  Release and playable carts keep real time.
 ifdef  E2E_HOOKS
 ifndef SND_PASSCLOCK
        define SND_PASSCLOCK
 endif
 endif
        include "build/bank1_layout.inc"

        org   0x0000

GA_PORT         equ   0x7F00
ASIC_PAL        equ   0x6400
ASIC_BORDER     equ   0x6420
ASIC_PRI        equ   0x6800
ASIC_IVR        equ   0x6805              ; bit 0 = 0: DMA IRQs auto-cleared
ASIC_DMA0       equ   0x6C00              ; DMA 0 address (lo, hi), prescaler +2
ASIC_DMA1       equ   0x6C04              ; DMA 1 address (lo, hi), prescaler +2
ASIC_DCSR       equ   0x6C0F              ; DMA control / status
ASIC_SPRRAM     equ   0x4000              ; sprite RAM: one nibble per pixel
ASIC_SPR        equ   0x6000              ; sprite ch: X(word) Y(word) ctrl at +4
ASIC_SPRPAL     equ   0x6422              ; sprite pen 1 (pen 0 = the border)
SCREEN          equ   0xC000
ROOM_SCR        equ   0x0000              ; SCROLL-ROOMS 2a: the room band's video RAM -
                                          ; base block 0 (under the cart ROM: reads see
                                          ; ROM, writes and the CRTC the RAM), shown
                                          ; through the Plus split (lines 16-143)
ASIC_SPLT       equ   0x6801              ; the split line
CAM_X           equ   0xA800              ; SCROLL-ROOMS 2c: the camera - the room cell
                                          ; at the band's left edge (rule (a))
CAM_CUR         equ   0xA801              ; SCROLL-ROOMS 3: camera._cur.x / 8 (the centre)
CAM_DEST        equ   0xA802              ; camera._dest.x / 8
CAM_MODE        equ   0xA803              ; 0 normal, 1 follow actor, 2 panning
CAM_FOLL        equ   0xA804              ; camera._follows (the actor)
CAM_MTA         equ   0xA805              ; camera._movingToActor
CAM_W           equ   0xA806              ; the room's width in cells (startScene)
SPR_FRM         equ   0xA807              ; frame counter (the bottom-border interrupt)
USTATE          equ   0xA808              ; USERSTATE: ScummVM v2 _userState's interface
                                          ; bits (0x20 sentence, 0x40 inventory, 0x80
                                          ; verbs) - rule (a)
CUT_UST         equ   0xA809              ; USERSTATE: the cutscene's saved USTATE (a)
CUT_V21         equ   0xA80B              ; F5-ONCE: VAR_CURSORSTATE saved by a cutscene (word,
                                          ; o2_cutscene's cutSceneData[1]), rule (a)
RD_SHOWN        equ   0xA80A              ; USERSTATE-COST: the bands that may hold
                                          ; text (RD_DIRTY's bits) - rule (a)
CAMCODE         equ   0xA810              ; the camera block (RAM code, rule (b): block 2
                                          ; freed by 2b; copied from ROM at boot)
ASIC_SSA        equ   0x6802              ; the split's start address (hi, lo)

; --- interpreter (relocated block and RAM) -------------------------------
; Two layouts, selected by RENDER_EN:
;   1 = the full cartridge (renderer at 0xB500, decode buffers 0xA000+):
;       the live set (slots, delays, state, trace, bundle) fits 0x9200-0x9FFF.
;   0 = the intro-replay harness (RENDER stubbed): the renderer's 7K is free,
;       so the interpreter code can grow past 0x8FE0 and everything moves up.
; The scheduler/opcode code is identical under both; only the equ values and
; the RENDER call differ.  Every layout is assert-guarded at the bottom.
; Stage D (2026-11-16): the actor/box/walk/message/object-script model and the
; intro opcode set are compiled ONLY under RENDER_EN=0 (the harness build).
; The build scripts pass the layout explicitly: build_interp.sh assembles with
; -DRENDER_EN=1 (the full cartridge), build_intro.sh with -DRENDER_EN=0.

MAIN            equ   0x8000
STACK           equ   0xC000              ; PLANE-CRASH (2026-11-25): was 0xBF00 - 128
                                          ; bytes; the split interrupt on top of a
                                          ; room entry overflowed onto RRFLAG.  Now
                                          ; 0xBE90-0xBFFF (0xBF00-0xBFFF write-watched
                                          ; free over the owner's path), rule (a)
STK_CANARY      equ   0xBE80              ; 16 bytes 0x5A at boot: the stack's floor -
STK_CANARY_N    equ   16                  ; a replay reads them (any other value = an
                                          ; overflow reached RRFLAG's neighbourhood)
NUM_SLOTS       equ   80                  ; script.h NUM_SCRIPT_SLOT
WHERE_ROOM      equ   0x80                ; status bit 7: room-local slot
FROZEN          equ   0x40                ; status bit 6: freezeScripts' 0x80
MBS_LEFT        equ   0x80                ; _mouseAndKeyboardStat's left click
                                    ; (0x8000, the low byte of the machine's
                                    ; 16-bit stat)
; CURSOR_TEST was folded away: the full cart's cursor is always on (Stage G).
 if     RENDER_EN
DONE_FLAG       equ   0x8FE0
TICKS           equ   0x8FE2
RMR2_LIVE       equ   0x8FE4              ; the RMR2 value in force now (rm_set)
SCHED_I         equ   0x98B0              ; the schedule walk index, word (RAM
                                          ; rule (a); the freed script window)
TIMEACC         equ   0x98B2              ; word: pacing time, 1/300 s units
                                          ; (+6 per frame - PASS-PACING)
PACE_ON         equ   0x98B4              ; nonzero once the frame interrupt runs
DCSR_SH         equ   0x98B5              ; IRQ-DISPATCH: the DMA enables (the
                                          ; DCSR read loses them after an ack)
DCSR_LAST       equ   0x98B6              ; the DCSR read at this interrupt
DMA_IRQ_N       equ   0x98B7              ; word: DMA 1 interrupts (DMA_IRQ_TEST)
DMAT_ARM        equ   0x98BD              ; DMA_IRQ_TEST: arm DMA 1 at the next at_room
DMA_TLIST       equ   0x98BE              ; DMA_IRQ_TEST: channel 1's list (12 B, GATE3-IRQ: + lead)
DMA_TLOOPS      equ   0x98CA              ; word: its INTs since the last arm
; MUSIC-DMA in the game (2026-11-20): the 300 Hz player (src/aymus.inc,
; bank 5) fills a DMA ring (src/aymusdma.inc, bank 5) that DMA 0 plays; the
; music lives in cart pages 8+ (tools/mkmusbanks.py, the upper-ROM window).
MRER_LIVE       equ   0x98CC              ; the mrer value in force (mode bits)
UROM_LIVE       equ   0x9480              ; GATE B: the upper-ROM page select in
                                          ; force (0x80 + the current room's
                                          ; cart page), rule (a); gm_ctx_out
                                          ; puts it back after a music read
ENTRY_PC        equ   0x9482              ; GATE B: the window address of the
                                          ; ENCD/EXCD run_entry starts (word,
                                          ; 0 = none), rule (a)
OBJ_REDRAW      equ   0x9488              ; GFX-GLITCH step 2: 1 = a script changed
                                          ; a current-room object's state - the
                                          ; band is redrawn at the pass end (a)
; DARK-ROOMS step B (2026-12-20): the flashlight / lighter window (ScummVM
; drawFlashlight) - its state in the free bytes after OBJ_REDRAW (inside the
; save's 0x9000 range); FW_RD in the free bytes after FLASHL, FW_NEW after
; DIRTY2 (LIGHT-OPT O1)
FW_ST           equ   0x9489              ; bit 0: the window is on; bit 1: a
                                          ; render drew window cells (mask due)
FW_CAM          equ   0x948A              ; the window as drawn: CAM_X,
FW_BX           equ   0x948B              ; its first band byte (0-79),
FW_BW           equ   0x948C              ; its width in bytes (xStrips * 2),
FW_Y            equ   0x948D              ; its first line (0-127),
FW_H            equ   0x948E              ; its height in lines (yStrips * 8)
RB_X0           equ   0x94E0              ; GFX-GLITCH step 2b: render_band/obj_pass
RB_X1           equ   0x94E1              ; cell window (columns X0..X1-1, rows
RB_Y0           equ   0x94E2              ; Y0..Y1-1); rb_full sets the room's
RB_Y1           equ   0x94E3              ; whole band, rule (a)
DIRTY_X0        equ   0x94E4              ; the pending redraw rectangle (cells),
DIRTY_X1        equ   0x94E5              ; valid while OBJ_REDRAW = 1
DIRTY_Y0        equ   0x94E6
DIRTY_Y1        equ   0x94E7
DIRTY2_X0       equ   0x94F6              ; CLOCK-REDRAW: a second rectangle (X0, X1,
                                          ; Y0, Y1) for a change disjoint from the
                                          ; first - rule (a)
RB_ROW0         equ   0x94E8              ; word: ROW_BASE of the window's first row
VNAMES          equ   0x9500              ; VERB-PICK: 16 slots x 16 B - each live
VPOOL           equ   0x9600              ; CREDITS: 3 x 42 B - a verb name longer
VPOOL_SZ        equ   42                  ; than 15 chars, whole (rule (a): the
VPOOL_N         equ   0x967F              ; OBJ-775 free span); the last buffer used
VNAME_SZ        equ   16                  ; verb's drawn name (verbOps copies it:
                                          ; the names change at runtime), (a);
                                          ; 256-aligned: name = 0x95 : 16*slot
KS_SEEN         equ   0x94EA              ; INPUT: bit 0 left / bit 1 right
                                          ; button seen in THIS scan
KS_DIRS         equ   0x94EB              ; bit 0 up, 1 right, 2 down, 3 left
KS_PREV         equ   0x94EC              ; KS_SEEN of the previous scan (edges)
KS_RUSED        equ   0x94ED              ; 1 = button 2 moved the cursor during
                                          ; this hold (no right click), rule (a)
KS_AX           equ   0x94EE              ; PER-FRAME INPUT: the cursor's sub-
KS_AY           equ   0x94EF              ; pixel fractions (8.8 movement)
KS_SX           equ   0x94F0              ; word: this frame's X speed (8.8 px)
KS_SY           equ   0x94F2              ; word: this frame's Y speed, rule (a)
SPAGE_CUR       equ   0x9484              ; GATE B step 4: the script page mapped
BF_PAGE         equ   0x9485              ; bundle_find's result page
SPAGE_TAB       equ   0x9490              ; NUM_SLOTS bytes: slot -> its script
                                          ; page (0 = a window script), rule (a)
SPAGE_END       equ   0x003E              ; every script page's end word (mkbank1)
CFG_LIVE        equ   0x98CD              ; the RAM config in force (0xC0 / 0xC5)
NEXT_HALF       equ   0x98CE              ; the ring half the next DMA 0 INT asks for
GM_TRACK        equ   0x98CF              ; the track playing (0xFF = none)
BLOOPS          equ   0x98D0              ; word: ring passes (4,096 -> re-arm)
GM_POLLCNT      equ   0x98D2              ; mus_pollc's countdown (decode loops)
GM_RRMR2        equ   0x98D3              ; the RMR2 a render poll restores
GM_TBBLK        equ   0x98D4              ; 3: a base block for the track table
GM_RCFG         equ   0x98D7              ; the RAM config a render poll restores
DMA_VARS        equ   0x9AE0              ; src/aymusdma.inc's state (18 B; GATE3-IRQ H12: after the ring)
MUS_RAM         equ   0x98E0              ; src/aymus.inc's state (186 B: SEEK-KEEP)
GM_ARM          equ   0x999B              ; GATE3-IRQ H8: 1 = arm DMA 0 at the next at_verbs,
                                          ; 2 = the 4,096-pass wrap (re-arm + refill B)
GM_SKIP         equ   0x999C              ; NO-DMA-INT: 1 = the first at_verbs after
                                          ; an arm (no half has ended yet)
DMA_LEAD        equ   0x999E              ; the lead-in PAUSE before the ring (word)
DMA_RING        equ   0x99A0              ; the DMA ring - BASE RAM (318 B, rule (c))
DMA_LEAD_LINES  equ   300                 ; NO-DMA-INT: armed in at_verbs, each half
                                          ; ends 300+1 = -11 lines (mod 312) from it
        define DMA_RING_NOINT     ; the game's ring has no INT (aymusdma.inc; a DEFINE - sjasmplus ifndef tests defines, not equ)
        define AY_WR_KEEPS_BC     ; REFILL-BUDGET: dma_ay_wr preserves BC (aymus.inc skips the save)
        define MUS_TICK_EXT       ; HOLD-UNROLL: mus_tick in page 0 (below; aymus.inc's not assembled)
        define MUS_KEEP           ; SEEK-KEEP: each stream's reader kept between calls (aymus.inc)
        define MUS_ITEM_DE        ; ITEM-DE: a change's item shadows through DE', IY not kept (aymus.inc)
        define MUS_AY_APP         ; AY-APP: mc_reg's writes call daw_fill (fill mode only, never R7; aymusdma.inc)
MUS_SCR         equ   0x9AF2              ; SEEK-KEEP: mus_init's 13-byte scratch (rule (a)), after DMA_VARS
; REFILL-BUDGET (2026-11-21): the player's sequential reader (src/aymus.inc).
; The reader lives in the ALTERNATE registers (nothing else in the game
; uses them): HL' = the upper-ROM window address, C' = the page select
; value (0x80 + page), B' = 0xDF.  MUS_NEXT steps past 0xFFFF into the
; next page (mus_wrap); MUS_JUMP moves the window by the position change
; when the target stays in the page, else seeks.
        macro MUS_NEXT
        exx
        ld    a,(hl)
        inc   hl
        bit   7,h
        call  z,mus_wrap
        exx
        endm
        macro MUS_JUMP
        or    a
        sbc   hl,de               ; HL = the change
        push  hl
        add   hl,de               ; HL = the new position again
        exx
        pop   de
        add   hl,de               ; the window moved by the change
        ld    a,h
        cp    0xC0                ; still inside 0xC000-0xFFFF = the same page
        exx
        call  c,mus_seek
        endm
; REDRAW-ON-CHANGE (2026-11-20, src/redraw.inc): base RAM after DMA_VARS
RD_DIRTY        equ   0x9B00              ; 1 sentence / 2 verbs / 4 inventory
RD_SIGS         equ   0x9B01              ; 6: vars 26-28 as last drawn
RD_SIGV         equ   0x9B07              ; 33: the verb image as last drawn
RD_SIGI         equ   0x9B28              ; 10: the inventory image as last drawn
RD_IMGV         equ   0x9B32              ; 33: this pass's verb image
RD_IMGI         equ   0x9B53              ; 10: this pass's inventory image
RD_CC           equ   0x9B5D              ; the cursor cell (col, row)
RD_CR           equ   0x9B5E
RR_BLANK        equ   0x9B5F              ; PLAY-GLITCH: 1 = the room band is black
                                          ; (a render is drawing it)
MUS_PAGE0       equ   8                   ; the music blob's first cart page
FX_PAGE         equ   7                   ; SFX-DOS: the effect player's cart page
FXP_TRK         equ   12                  ; FX-PRERENDER: the first pre-rendered effect's
                                          ; music track (tools/mkmusbanks.py); fxp_map
FXR_START       equ   0xC800              ; (tools/mkfxrom.py FX_OFF 0x0800: its
FXR_FILL        equ   0xC803              ; entry points through the window)
SCHED_T         equ   SCHED_OFF           ; the input schedule, read IN PLACE
                                          ; from cart bank 1 (ROM first)
RMR2_BASE       equ   0x8FE5              ; the normal mapping between switches
B0_CNT          equ   0x8FE6              ; b0_in / b0_out nesting depth
B0_SAVE         equ   0x8FE7              ; the mapping b0_in replaced
CURSLOT         equ   0x8FE8
TRACEN          equ   0x8FEA
TRPAGE          equ   0x8FEB              ; active trace page (0/1)
TRREADY         equ   0x8FEC              ; filled page waiting for the drain
TRPAGES         equ   0x8FED              ; pages completed so far
CURST           equ   0x8FEE              ; the engine's _cursor.state (0 = off)
MX              equ   0x8FF0              ; _mouse.x, word (the cursor, 0..319)
MY              equ   0x8FF2              ; _mouse.y, word (0..199)
KEYHIT          equ   0x8FF4              ; the pending key's code (0 = none)
USERPUT         equ   0x8FF5              ; the engine's _userPut (cursor on)
LBTN            equ   0x8FF6              ; the left button (bit 1 = click pulse)
RBTN            equ   0x8FF7              ; the right button (bit 1 = click pulse)
STAT            equ   0x8FF8              ; _mouseAndKeyboardStat, word LE
VARS            equ   0x9000
SLOTS           equ   0x9200              ; 80 x [id, status, pc_lo, pc_hi]
DELAYS          equ   0x9340              ; 80 x 32-bit countdowns (LE)
                                          ; 0x9480-0x967F: FREE since OBJ-775 (the
                                          ; old 256-entry OBJSTATE/OBJOWNER)
OBJTAB          equ   0x9B60              ; OBJ-775: 775 packed bytes (owner low
                                          ; nibble, state high nibble - 00.LFL's
                                          ; format), the freed window, rule (a)
COSTUMES        equ   0x9680              ; actor costume table (32 bytes)
ELEV            equ   COSTUMES+16         ; ELEVATION: actors 1-12's signed elevation
PREPO           equ   ELEV+13             ; OBJ-PREP: id word, 0x80 | prep (0 = none)
                                          ; (COSTUMES' spare half: zeroed with it, saved)
FLASHL          equ   0x96A0              ; flashlight strips (xStrips, yStrips)
FW_RD           equ   FLASHL + 2          ; DARK-B: 13 B, the block-0 mask helper
                                          ; (copied from ROM by fw_mask; LIGHT-OPT
                                          ; O1: a pair of bytes, was one - 8 B)
FW_NEW          equ   0x94FA              ; DARK-B: 5 B, the window this pass
                                          ; (FW_CAM .. FW_H's layout; LIGHT-OPT
                                          ; O1: moved from FLASHL + 10 - free, past
                                          ; DIRTY2, before VNAMES)
FW_STG          equ   FLASHL + 15         ; DARK-B-GLITCH-2 H6: fw_addr's rows - 0
                                          ; the band, 32 the staging (fw_rowtab_s)
TRACE           equ   0x96B0              ; two 127-entry trace pages
SCRIPT          equ   0x98B0              ; FREE since 2026-11-20 (1,872 B):
SCRIPT_TOP      equ   0xA000              ; the bundle no longer copies here
; TICKET-INV (2026-11-23): PLAYABLE builds write no trace (trace_de returns
; at once), so the TRACE area holds an inventory object's OBCD copy (its
; verb script runs from it - the engine's Inventory resource copy), the name
; buffer and the lookup's state.  Rule (a).
ON_BUF          equ   TRACE               ; 22 B: an inventory object's name
IBUF            equ   ON_BUF + 22         ; 471 B: an inventory OBCD copy
IBUF_LEN        equ   471                 ; (the largest OBCD; mkinvhome)
IV_ID           equ   IBUF + IBUF_LEN     ; word: the object looked up
IV_VERB         equ   IV_ID + 2           ; the verb (= get_verb_entry's gve_verb)
; TERMINAL-TICKET-LINE H4 (2026-11-24): a print's code-4 number, formatted at
; print time (pr2_fmt) - digits, an optional space, NUL; +8 the code byte.
; Rule (a): PLAYABLE builds write no trace (the trace area's tail).
DLG_NUM         equ   IV_VERB + 1         ; 16 B
; PICOGX-SAVE (2026-11-24): the PicoGX present (1), absent (0), not yet
; tested (0xFF, the boot) - detected at the first save / load (pgxsave.inc).
; Rule (a).
PG_ON           equ   DLG_NUM + 10
; TEXT-WETSUIT (2026-12-05): a print's code-6 object, read at print time
; (pr2_fmt), named by the drawer (c47_6).  Rule (a).
DLG_OBJ         equ   DLG_NUM + 12        ; word
INV_HOME        equ   0xF000 + 0x400      ; the home-slot table (page 31)
SBASE           equ   BUNDLE_OFF          ; the bundle is read IN PLACE from
                                          ; cart bank 1 (the normal mapping)
 else
DONE_FLAG       equ   0xBD50              ; the harness flags live ABOVE the code
TICKS           equ   0xBD52              ; region now - the bundle's bytecode
CURSLOT         equ   0xBD58              ; is read in place from cartridge
TRACEN          equ   0xBD5A              ; bank 1, so the code may use the
TRPAGE          equ   0xBD5B              ; whole 0x8000-0x9FFF span
TRREADY         equ   0xBD5C
TRPAGES         equ   0xBD5D
BUNDLE_BASE     equ   BUNDLE_OFF          ; the bundle follows bank 1's 0x40-byte
SBASE           equ   BUNDLE_BASE         ; reserved block (the IM1 vector stub)
FMAIN           equ   0xA8C0              ; the Stage F code block - the RAM
XMAIN           equ   0x4000              ; the fx_code block (base RAM; the
                                          ; harness keeps the ASIC page hidden)
                                          ; the RAM bundle copy used to occupy
VARS            equ   0xA000
SLOTS           equ   0xA200              ; 80 x [id, status, pc_lo, pc_hi]
DELAYS          equ   0xA340              ; 80 x 32-bit countdowns (LE)
                                          ; 0xA480-0xA67F: FREE since OBJ-775
OBJTAB          equ   0x9100              ; OBJ-775: 775 packed bytes (after
                                          ; main_end; VARS start at 0xA000)
COSTUMES        equ   0xA680              ; actor costume table (32 bytes)
ELEV            equ   COSTUMES+16         ; ELEVATION: actors 1-12's signed elevation
PREPO           equ   ELEV+13             ; OBJ-PREP: id word, 0x80 | prep (0 = none)
                                          ; (COSTUMES' spare half: zeroed with it, saved)
FLASHL          equ   0xA6A0              ; flashlight strips (xStrips, yStrips)
TRACE           equ   0xA6C0              ; two 127-entry trace pages
SCRIPT          equ   0xA8C0              ; the bundle copies here
SCRIPT_TOP      equ   0xB900
STAT            equ   0xBD00              ; _mouseAndKeyboardStat, word LE
MX              equ   0xBD02              ; _mouse.x, word (the cursor)
MY              equ   0xBD04              ; _mouse.y, word
KEYHIT          equ   0xBD06              ; the pending key's code (0 = none)
USERPUT         equ   0xBD07              ; the engine's _userPut
CURST           equ   0xBD08              ; the engine's _cursor.state
LBTN            equ   0xBD09              ; the left button state (bit1 = click)
RBTN            equ   0xBD0A              ; the right button state (bit1 = click)
SCHED_I         equ   0xBD0B              ; the schedule walk index, word
SCHED_T         equ   0xBD10              ; the baked input schedule (50 bytes)
KBDROW          equ   0xBD70              ; the keyboard scan's row scratch
OBJID           equ   0xBD80              ; OBJMAX bytes: slot -> object id low byte
 endif
; The live object table's capacity (2026-11-20, OBJTAB-CAPACITY): the largest
; room of the game is room 1 with 33 objects (rooms 2/11: 30); the old 32-slot
; OBJXY/OBJID let room 1's 33rd object overrun OBJCNT and OBJID's end.
; tools/mkbank1.py refuses a shipped room with more objects than this.
OBJMAX          equ   35
 if     RENDER_EN
MRER_M0         equ   0x80                ; GATE B: mode 0, lower ROM on, the
MRER_M1         equ   0x81                ; upper-ROM window ON (the room data
 else                                     ; is read in place at 0xC000); mode 1
MRER_M0         equ   0x88                ; the harness: upper ROM off
MRER_M1         equ   0x89
 endif
EVQ_P           equ   0x6C7E              ; ACTOR-DRAW S3b: the event ring's
EVQ             equ   0x6C80              ; next-entry pointer (word) and its
EVQ_N           equ   32                  ; 32 x 3 bytes (bank 5, after OBJIDH)
OBJIDH          equ   OBJID+OBJMAX        ; OBJ-775: OBJMAX bytes, slot -> the
                                          ; object id's HIGH byte
OBJ_N           equ   775                 ; _numGlobalObjects (00.LFL)
; --- Stage F interaction tables --------------------------------------------
; RENDER_EN=1 pages them into the spare extra bank (config 5 -> 0x4000-0x7FFF,
; ASIC hidden via RMR2 0xA0); RENDER_EN=0 keeps them in the harness's free
; 0xB900+ region.  The input-schedule tables (SCHED_*/KBDROW/OBJID) stay
; harness-only further below.
 if     RENDER_EN
IBANK           equ   0x4000              ; the bank-5 window base (config 5)
SD_CODE         equ   0x5000              ; the Stage D model code, bank 5
SD_DATA         equ   0x6000              ; the Stage D state/scratch/tables, bank 5
FRFLAGS         equ   0x6800              ; 80 slots x [bit0 frozen, bit1 fr]
VERBTAB         equ   0x6860              ; 16 slots x 8: verbid key curmode
VERBTAB_LEN     equ   128                 ;  saveid left top right bottom
OBJLOOK         equ   0x68E0              ; 256: id low byte -> OBJXY slot + 1
RESMAP          equ   0x69E0              ; 128: pseudoRoom's _resourceMapper
; INV-80 (2026-11-27, found by E2E): the inventory list holds 80 ids like
; ScummVM's (_numInventory; v2 errors past it) - 16 dropped Zak's hat and
; glasses at Lou's (22 items by then).  OBJXY / OBJID / OBJIDH packed up
; behind it, SENTQ moved to SD_DATA's free tail; all inside the saved
; 0x6000-0x6CFF range and the boot clear (from SENTQ).
INV_MAX         equ   80
SENTQ           equ   0x67CF              ; 8 x [verb objA(2) objB(2)] = 48
SENTQC          equ   0x67FF              ; the queue's count
INVTAB          equ   0x6A60              ; the inventory list (INV_MAX ids)
INVCNT          equ   INVTAB+2*INV_MAX    ; the list's length (0x6B00)
OBJXY           equ   INVCNT+1            ; OBJMAX slots x [x(2) y(2) wx(2) wy(2)]
OBJCNT          equ   OBJXY+OBJMAX*8      ; the live object count (after OBJXY)
OBJID           equ   OBJCNT+1            ; OBJMAX bytes: slot -> object id low byte
SD_DISP         equ   0x6D00              ; the dispatch routing table, bank 5
 else
FRFLAGS         equ   0xB900              ; 80 slots x [bit0 frozen, bit1 fr]
VERBTAB         equ   0xB960              ; 16 slots x 8: verbid key curmode
VERBTAB_LEN     equ   128                 ;  saveid left top right bottom
OBJLOOK         equ   0xB9E0              ; 256: id low byte -> OBJXY slot + 1
RESMAP          equ   0xBAE0              ; 128: pseudoRoom's _resourceMapper
INV_MAX         equ   16                  ; the harness keeps 16 (no room)
INVTAB          equ   0xBB60              ; the inventory list (INV_MAX ids)
INVCNT          equ   0xBB80              ; the list's length
OBJXY           equ   0xBBA0              ; OBJMAX slots x [x(2) y(2) wx(2) wy(2)]
OBJCNT          equ   OBJXY+OBJMAX*8      ; the live object count (after OBJXY)
SENTQ           equ   0xBCC0              ; 8 x [verb objA(2) objB(2)] = 48
SENTQC          equ   0xBCF0              ; the queue's count
 endif


; --- renderer (relocated block and RAM) ----------------------------------
RENDER          equ   0xB500
RES             equ   0x4000        ; resource staging: physical bank 4, paged
                                     ; into 0x4000-0x7FFF by RAM config 4 with the
                                     ; ASIC hidden (RMR2 0xA0)
CHARMAP         equ   0xA000        ; 2048 bytes
PICMAP          equ   0x5E00        ; SCROLL-ROOMS 2b: RAM BANK 4 (the staging state), 1920 B = the widest room
COLMAP          equ   0x6580        ; SCROLL-ROOMS 2b: RAM BANK 4, 1920 B (120 columns x 16)
COMMON          equ   0xB2A0        ; 4 common colours
SCRB            equ   0xB2B0        ; byte assembly scratch
RBT             equ   0xB2D0        ; RB-FAST: the 16-entry nibble table (0xB2D0-0xB2DF)
RBT_K           equ   0xB2E0        ; RB-FAST: its key, FL+3 / FR+3 (2 bytes)
RBT_V           equ   0xB2E2        ; RB-FAST: 1 = the table is built for this call
FR              equ   0xB2C0        ; rtab[pen(selector)] for selectors 0-3
FL              equ   0xB2F0        ; ltab[pen(selector)] for selectors 0-3
MASKMAP         equ   0x6D00        ; ACTOR-MASK (2026-11-22): RAM BANK 4, the room's
                                      ; mask map (one byte per cell, <= 1,920 B)
MASKCHR         equ   0x7480        ; ACTOR-MASK: RAM BANK 4, the mask characters
MASKCHR_MAX     equ   0x0380        ; (8 B each; mkbank1 refuses more)
OBJ_TMP         equ   0x7800        ; object image decode buffer: RAM BANK 4
                                      ; (the staging state's 0x4000 window), 4 KB
                                      ; - was 0xB380/384 B, which the room-58
                                      ; title object (594 B) overran into the
                                      ; render code (FULLF-DIV10384, 2026-11-20)
OBJ_TMP_MAX     equ   0x07F6        ; mkbank1 refuses larger decoded objects
                                      ; (PERF-DEC: was 0x800; the largest is 1,092 B)
; PERF-DEC (2026-12-07): OBJ_TMP keeps two decoded images - slot A from
; OBJ_TMP up, slot B ending at OC_TOP - tagged by the record's slot
; (obj_i; 0xFF = empty); obj_dec decodes only on a miss.  The tags: bank 4's
; last 10 bytes (the staging state, as OBJ_TMP); room_unpack empties them.
OC_TOP          equ   OBJ_TMP + OBJ_TMP_MAX
OC_SA           equ   OC_TOP        ; slot A's tag (byte; +1 spare)
OC_SB           equ   OC_TOP + 2    ; slot B's tag (byte; +1 spare)
OC_EA           equ   OC_TOP + 4    ; slot A's end (word)
OC_BB           equ   OC_TOP + 6    ; slot B's base (word)
OC_BASE         equ   OC_TOP + 8    ; the drawn image's base (word), for obj_pass
; ACTOR-SYS (2026-11-22): the actor system (src/actor_b2.inc, actor_b1.inc,
; actor_slot.inc; docs/ACTOR-SLOT.md).  Rule (a) throughout - 0xB300-0xB4FF
; and base RAM block 1 audited free (HYPOTHESES.md ACTOR-SYS step 2 H1).
ACT_PAGE        equ   31            ; the cart page carrying its code
ACT_B2          equ   0xB300        ; the always-mapped helpers (block 2)
ACT_READY       equ   0xB3FF        ; 1 = the boot found the actor page
OQ_ROOM         equ   0xB3F6        ; DREAM-ARM: the draw queue (drawObject'd
OQ_N            equ   0xB3F7        ; records, drawn on top after obj_pass's
OQ_PH           equ   0xB3F8        ; loop - ScummVM processDrawQue): room,
OQ_Q            equ   0xB3F9        ; count, phase (0 = the loop), 6 ranks
OQ_CAP          equ   6             ; (n - slot).  0xB3F6-0xB3FE: ACT_B2's
                                    ; audited-free tail, rule (a); one pass
ACT_TILE        equ   0xB400        ; the 256-byte bounce (block 2)
; S1 SPRITE-BORDER (2026-12-15; brought back by ACTOR-COMMIT 2026-12-16): the
; actor core's register image (15 x [X lo, X hi, Y lo, Y hi, ctrl], then the
; sprite pens 2-15), published by ac_regs_out and committed to the ASIC by
; the bottom-border split (spr_commit) when SPR_RDY = 1.  Rule (a): mutable
; state the split handler reads with any bank at 0x4000 - block 2, the free
; 0xBCC9-0xBDFF above the render block (its bound asserted below SPR_IMG).
SPR_IMG         equ   0xBD80        ; 103 B (0xBD80-0xBDE6)
SPR_RDY         equ   0xBDE7        ; 1 = SPR_IMG waits for the bottom border
VRB_FRM         equ   0xBDE8        ; ACTOR-COMMIT H2: at_verbs' frame count (the
                                    ; beam below the band: ac_commit's start)
; P0-GATE (2026-11-25): an opcode handled in cart page 0 - the instruction's
; first 8 bytes copied here before page 0 hides the script page, and the
; handlers' scratch.  Transient within one opcode (rule (a)): ACT_TILE's
; tail, which only the pass tail's bounce users touch (no opcode runs then).
GATE_OP         equ   ACT_TILE + 0xF8     ; 8 B: the instruction
P0_TMP          equ   ACT_TILE + 0xF0     ; 8 B: the page-0 handlers' scratch
BB_COVER        equ   0xB3E8        ; INTRO-SYNC H4: 1 = a drawn object covers
                                    ; the frozen redraw (render_band skipped)
OM_N            equ   0xB3E9        ; DEPTH-OBJMASK: om_stub's temporaries
OM_COL          equ   0xB3EA        ; (rule (a); 0xB3E9-0xB3EF)
OM_ROW          equ   0xB3EB
OM_WC           equ   0xB3EC
OM_HC           equ   0xB3ED
OM_PL           equ   0xB3EE        ; word
DM_ID           equ   0xB3F0        ; DREAM-POS: drawObject's id (word), new col,
DM_X            equ   0xB3F2        ; row (cells; 0xFF = not moved), then the
DM_Y            equ   0xB3F3        ; record's rectangle back (x, y, w, h cells)
DM_W            equ   0xB3F4        ; - ACT_B2's audited-free tail, rule (a)
DM_H            equ   0xB3F5
RC_ON           equ   0xB3C5        ; ROOM-COLOR: 1 = a room colour is in force
RC_1            equ   0xB3C6        ; (the engine's _roomPalette[0] = 255): the
RC_2            equ   0xB3C7        ; new C64 colours 1 and 2 (persist: rule (a))
PAL_RAM         equ   0xB3C8        ; ROOM-COLOR: the room palette's RAM copy
                                    ; (32 B; ACT_B2's audited-free tail, (a))
ACT_SNAP_LEN    equ   4 + 12*8      ; act_pass_b2's snapshot
ACT_CORE        equ   0x4000        ; base block 1: the core
SLOT_BASE       equ   0x5000        ; base block 1: the costume slot's code
AC_MASKMAP      equ   0x6000        ; base block 1: the room mask, copied
AC_MASKCHR      equ   AC_MASKMAP + (MASKCHR - MASKMAP)
AC_SNAP         equ   0x7900        ; the core's variables (0x7900-0x7AEF; ACTOR-DRAW
                                    ; S4: 0x7A00 until ACT_PIC grew to 80 rows)
AL_SZ           equ   12            ; per actor: valid x y cam ch nt ax ay pi w h
AL_VALID        equ   0
AL_X            equ   1
AL_Y            equ   2
AL_CAM          equ   3
AL_CH           equ   4
AL_NT           equ   5
AL_AX           equ   6
AL_AY           equ   7
AL_PI           equ   8             ; ACT-PACE: built position-independent
AL_W            equ   9
AL_H            equ   10
AC_LAST         equ   AC_SNAP + ACT_SNAP_LEN          ; 12 x AL_SZ
AC_PH           equ   AC_LAST + 12*AL_SZ              ; 12: walk phase counters
AC_FIRSTA       equ   AC_PH + 12                      ; 12: first call since a room change
AC_LIST         equ   AC_FIRSTA + 12                  ; 12: the drawable actors, by y
AC_N            equ   AC_LIST + 12
AC_ROOM         equ   AC_N + 1
AC_INIT         equ   AC_N + 2
AC_CH           equ   AC_N + 3
AC_PALP         equ   AC_N + 4
AC_LEFT         equ   AC_N + 6
AC_TOP          equ   AC_N + 8
AC_CAM8         equ   AC_N + 10
AC_K            equ   AC_N + 12
AC_MASKON       equ   AC_N + 13
AC_ACT          equ   AC_N + 14
AC_COST         equ   AC_N + 15
AC_STATE        equ   AC_N + 16
AC_NT           equ   AC_N + 17
AC_ROW          equ   AC_N + 18
AC_BIT          equ   AC_N + 19
AC_SX           equ   AC_N + 20
AC_CY           equ   AC_N + 22
AC_LY           equ   AC_N + 23
AC_PI           equ   AC_N + 24             ; ACT-PACE: the picture is position-independent
AC_CX0          equ   AC_N + 25             ; ACT-PACE H3: ac_rectclear's cell bounds
AC_CX1          equ   AC_N + 26
AC_CY0          equ   AC_N + 27
AC_CY1          equ   AC_N + 28
AC_EVP          equ   AC_N + 29             ; PERF-EVQ: the event ring's pointer last copied (word)
AC_REGS         equ   AC_N + 32             ; 15 x [X(2) Y(2) ctrl]
AC_CLEARB       equ   AC_REGS + 80          ; ACT-PACE H3: 128 bits, mask char clear
AC_MB           equ   AC_CLEARB + 16        ; ACT-PACE H4: a row's 5 mask bytes
AC_SH           equ   AC_MB + 5             ; the first pixel's bit (rx0 & 7)
AC_MMB          equ   AC_SH + 1             ; &MASKMAP[cx0 * 16] (word)
AC_INS          equ   AC_MMB + 2            ; the picture is wholly inside
AC_OSIG         equ   AC_INS + 1            ; OM-SIG: 128 bits, plane record i drawn (16)
        assert AC_OSIG + 16 <= ACT_HDR
ACT_HDR         equ   0x7AF0        ; the slot's output: width height ax ay
ACT_PIC         equ   0x7B00        ; the slot's output: 16 x 80 pens (S4: the
                                    ; tall costumes 29 / 33 / 35, up to 77 lines)
                                      ; (ACTOR-MASK: 2 KB - the largest of the 58
                                      ; rooms' objects decodes to 1,092 B)
STAGE           equ   0xBE00        ; boot-stage probe byte, read by Lua
SPLIT_STATE     equ   0xBE01
RB_LC           equ   0xBE02        ; PERF-BAND: render_band's last cell colour (was
                                    ; ROW_BASE, word - 0xBE03 free)
SPTR            equ   0xBE04        ; screen write pointer, word
CHPTR           equ   0xBE06        ; char row pointer, word
CXCTR           equ   0xBE08
CYCTR           equ   0xBE09
DV_SRC          equ   0xBE0A        ; word
DV_DST          equ   0xBE0C        ; word
DV_REM          equ   0xBE0E        ; word
DV_CTL          equ   0xBE10
DV_CNT          equ   0xBE11
obj_i           equ   0xBE12        ; slot counter (reverse order)
obj_col         equ   0xBE13        ; band byte column = record byte 7
obj_row         equ   0xBE14        ; band cell row = record byte 8 & 0x7F
obj_wc          equ   0xBE15        ; width in cells = record byte 9
obj_hc          equ   0xBE16        ; height in cells = (record byte 13 & 0xF8) >> 3
obj_line        equ   0xBE17        ; base line of the current cell
obj_cb          equ   0xBE18        ; byte column of the current cell
obj_stp         equ   0xBE19        ; strip counter
obj_cyc         equ   0xBE1A        ; cell row counter
obj_c           equ   0xBE1B        ; obj_strip's cy1, the window's last cell row
                                    ; + 1 in the strip (DARK-B-GLITCH-2; PERF-ROWS
                                    ; freed it: was obj_rows' char row byte)
obj_n           equ   0xBE1C        ; slot count
obj_pp          equ   0xBE1D        ; picture-plane pointer (word)
obj_cp          equ   0xBE1F        ; colour-plane pointer (word)
obj_cpb         equ   0xBE21        ; colour-plane base (word)
;
; --- per-room selection scratch (written by h_loadroom/pick_room) -------
RENDSLOT        equ   0xBE24        ; slot of the room being rendered
ENTRY_ID        equ   0xBE25        ; bundle id of the room's entry script
P_ROOMOFF       equ   0xBE26        ; word - cart offset of the resource
P_ROOMLEN       equ   0xBE28        ; word - resource length
P_DLG           equ   0xBE2A        ; word - dialogue band (ROM)
P_PENFOR        equ   0xBE2C        ; word - pen_for table (ROM)
P_PAL           equ   0xBE2E        ; word - room palette (ROM)
WIDE            equ   0xBE30        ; nonzero = 40-cell room: two screen
                                      ; bytes per art cell
ART_BANK        equ   0xBE31        ; the cart bank of the room's band /
                                      ; pen_for / palette (ROOM-ART-BANK; 0 =
                                      ; room 46's set in bank 0)
RB_C            equ   0xBE32        ; render_band's char row byte
RB_R            equ   0xBE33        ; render_band's row counter (BC holds
                                      ; the COLMAP pointer across rows)
DT_STR          equ   0xBE34        ; draw_text: string pointer, word
DT_MH           equ   0xBE36        ; draw_text: pen high mask (0x0F or 0)
DT_ML           equ   0xBE37        ; draw_text: pen low mask (0xF0 or 0)
DT_BASE         equ   0xBE38        ; draw_text: rowoff + col*2, word
VR_CC           equ   0xBE3A        ; verb_render: cell column (MX>>3)
VR_CR           equ   0xBE3B        ; verb_render: cell row (MY>>3)
VR_COL          equ   0xBE3C        ; verb_render: current verb column
VR_ROW          equ   0xBE3D        ; verb_render: current verb row
VR_LEN          equ   0xBE3E        ; verb_render: the name's length
VR_NAME         equ   0xBE3F        ; verb_render: name pointer, word
VR_TAB          equ   0xBE41        ; verb_render: table pointer, word
VR_CNT          equ   0xBE43        ; verb_render: entries left
SR_COL          equ   0xBE44        ; sentence_render: the object column
ON_CNT          equ   0xBE45        ; obj_name: the directory scan counter
INV_COL         equ   0xBE46        ; inv_render: the box column (cells)
INV_ROW         equ   0xBE47        ; inv_render: the box row (cells)
INV_POS         equ   0xBE48        ; inv_render: position-table pointer, word
INV_BOX         equ   0xBE4A        ; inv_render: box number 1..4
RES_BANK        equ   0xBE4B        ; the cart bank of the room's resource (ROOM-RES-BANK)
; 0xBE50-0xBE7D: free (the password scratch until SAVE-PLAN, 2026-11-26)
AC_RESYNC       equ   0xBE6C        ; SAVELOAD-RESYNC: set by sl_rst after a
                                    ; restore, cleared by act_core (not saved)
MBOX            equ   0xBE70        ; E2E-3: a test driver's posted command (6 B; the
                                    ; disk save's scratch ends at 0xBE6B)
RRFLAG          equ   0xBE7F        ; FREE (was the password load's re-render flag)
; --- room-music state (SOUND-MUSIC PoC) ----------------------------------
; The replayer reads compact AY frames straight from cartridge banks 2/3
; (RMR2 0xBA/0xBB), using the blob offset 0x0000-0x7FFF; bit 14 selects the
; bank.  MUSIC_PTR = 0 means "no track playing" (the tick is a no-op).
; Lives in the 0xBE80-0xBE9F gap (between the renderer scratch RRFLAG 0xBE7F
; and the banking-test output TBOUT 0xBEA0) - verified free by write tap.

LINE_ROOM       equ   16
LINE_VERBS      equ   142
; SPLIT-FIX (2026-11-20): the room band is lines 16-143, the verbs band
; 144-199.  PRI n interrupts just after line n's HSYNC; a mode write takes
; effect at the next HSYNC - so each split fires 4 lines before its band,
; writes the mode during line band-2 / band-1 and the band's inks 0-3 in
; line band-1's right border (split_handler, timed by SF_D1 / SF_D2).
PRI_ROOM        equ   10                  ; SPLIT-SYNC: band-6 (the preparation ends
PRI_SPR         equ   212                 ; SPRITE-TEAR: below the display (199) + the sprite (16)
PRI_VERBS       equ   138                 ; in HALT ~80 us before line band-2's trigger)
SF_SYNC         equ   0x94F4              ; SPLIT-SYNC: 1 = the next interrupt is the
                                          ; HALT resync (rule (a))
SYNC_ROOM       equ   14                  ; SPLIT-SYNC: the resync lines (band-2)
SYNC_VERBS      equ   142
SF_D            equ   5                   ; the verbs split: resync -> the mode in
                                          ; line 143's right border (x 4 us)
SF_DM           equ   1                   ; the room split: resync -> the mode, mid
SF_DI           equ   4                   ; line 15; then -> the ink pushes (x 4 us)

        jp    entry
        ds    0x0038-$,0x00
 if     RENDER_EN
        jp    split_handler
 else
        reti                      ; the harness never enables interrupts
 endif

entry:
        di
        im    1                   ; IM0-BOOT (2026-11-20): IM 1 from reset - an
                                  ; interrupt taken in IM 0 executes the ASIC's
                                  ; vector byte from the bus (emulator- and
                                  ; layout-dependent: AceDL ran wild)
        ld    sp,STACK
        ld    hl,STK_CANARY       ; PLANE-CRASH: the stack's canary
        ld    b,STK_CANARY_N
stk_can:
        ld    (hl),0x5A
        inc   hl
        djnz  stk_can
        xor   a                   ; SG-BREAK (2026-11-21): the harness's done
        ld    (DONE_FLAG),a       ; flag valid from power-on (MAME fills RAM
                                  ; with 0xFF; the boot's screen clear made the
                                  ; probes see "done" before main zeroed it)
        dec   a                   ; POWERON-CURSLOT: the trace handshake too -
        ld    (TRREADY),a         ; 0xFF = drained (any other power-on value
                                  ; looked like a ready page to the capture)

; --- unlock the ASIC, then clear its control registers
        ld    bc,0xBC00
        ld    a,0x01
        out   (c),a
        xor   a
        out   (c),a
        ld    hl,asic_unlock
        ld    d,15
unlock:
        ld    a,(hl)
        inc   hl
        ld    bc,0xBC00
        out   (c),a
        dec   d
        jr    nz,unlock

        ld    hl,0x6800
        ld    b,8
zero_asic:
        ld    (hl),0
        inc   hl
        djnz  zero_asic
        ld    hl,0x6C00
        ld    b,16
zero_dma:
        ld    (hl),0
        inc   hl
        djnz  zero_dma

        ld    a,0x88               ; mrer: mode 0, lower ROM on (cart window),
        ld    bc,GA_PORT           ; upper ROM off - 0x80 would shadow 0xE000+ RAM
        out   (c),a
        ld    a,0xB8               ; RMR2: cartridge bank 0 at 0x0000
        ld    bc,GA_PORT
        out   (c),a
 if     RENDER_EN
        ; SCREEN-GLITCH (2026-11-21): a clean screen from power-on - the
        ; render's CRTC values, every ink + the border black (the ASIC page is
        ; visible: RMR2 0xB8), screen RAM cleared - instead of power-on CRTC
        ; defaults over uninitialised RAM until the first room render
        ld    hl,boot_crtc
        ld    d,10
bcr_lp:
        ld    a,(hl)
        inc   hl
        ld    bc,0xBC00
        out   (c),a                ; the register
        ld    a,(hl)
        inc   hl
        inc   b
        out   (c),a                ; its value
        dec   d
        jr    nz,bcr_lp
        ld    hl,ASIC_PAL
        ld    b,34                 ; 16 inks + the border, 2 bytes each
bpal_lp:
        ld    (hl),0
        inc   hl
        djnz  bpal_lp
        ld    hl,0xC000            ; the screen (the upper ROM is off)
        ld    de,0xC001
        ld    bc,0x3FFF
        ld    (hl),0
        ldir
 endif

; --- relocate both blocks: interpreter to 0x8000, renderer to 0xB500
        ld    hl,main_src
        ld    de,MAIN
        ld    bc,main_len
        ldir
 if     RENDER_EN
        ld    hl,render_src
        ld    de,RENDER
        ld    bc,render_len
        ldir
        ld    hl,cam_src          ; SCROLL-ROOMS 3: the camera block
        ld    de,CAMCODE
        ld    bc,cam_len
        ldir
 else
        ; the Stage F block: its own relocation, into the RAM the bundle's
        ; copy used (bank 0 is still selected, so the ROM source is readable)
        ld    hl,fsrc_code
        ld    de,FMAIN
        ld    bc,flen
        ldir
        ; the dispatch routing table: relocated after fsrc (before FRFLAGS)
        ld    hl,route_src
        ld    de,fend
        ld    bc,route_len
        ldir
        ; the fx_code block -> XMAIN (0x4000).  Its image ships in cart
        ; BANK 2 (tools/split_xsrc.py cuts it off this bank 0 image - bank 0
        ; was full, 2026-11-20), so the copy runs from RAM: xcopy lives in
        ; the fsrc block, which is already at FMAIN.
        call  xcopy
 endif
 if     RENDER_EN
        xor   a                  ; the input state starts clear: power-on RAM
        ld    (KEYHIT),a         ; could hold a key or a right-click pulse
        ld    (LBTN),a           ; (a phantom ESC - HYPOTHESES 2026-11-20 H2)
        ld    (RBTN),a
        ld    (KS_PREV),a        ; INPUT: no button held before the first scan
        ld    (KS_RUSED),a
        ld    (KS_AX),a          ; PER-FRAME INPUT: no fraction yet
        ld    (KS_AY),a
        xor   a                  ; USERPUT-RESTORE (2026-12-01): the cursor
        ld    (CURST),a          ; and _userPut start off, as the engine's
 ifdef  PLAYABLE
        ld    (FW_ST),a          ; DARK-B: no flashlight window (power-on RAM)
 endif
        ld    (USERPUT),a        ; (scumm.cpp: _cursor.state = _userPut = 0) -
                                  ; the game's own cursorCommand turns them on
                                  ; (script 108 after the intro); was 1, so
                                  ; the cart took input in scripted pauses
 ifdef  E2E_HOOKS
        xor   a
        ld    (MBOX),a           ; E2E-3: no posted sentence (power-on RAM)
 endif
 ifdef  PLAYABLE
        ld    a,0xFF
        ld    (PG_ON),a          ; PICOGX-SAVE: not tested yet
        ld    hl,0
        ld    (OQ_N),hl          ; DREAM-ARM: the draw queue empty, phase 0
        ld    (CUT_V21),hl       ; F5-ONCE: no cutscene's saved var 21 yet
 endif
        ld    hl,160             ; start centred in the room band
        ld    (MX),hl
        ld    hl,100
        ld    (MY),hl
 endif
 if     RENDER_EN
        ; init the 8255 PPI (there is no firmware): port A = output (the AY
        ; data bus), port B = input, port C = output.
        ld    a,0x82
        ld    bc,0xF700           ; the PPI control register (r1r0 = 11)
        out   (c),a
        ; init the AY-3-8912 for the keyboard: register 7 bit 6 = 0 (Port A
        ; input), then select register 14 (Port A = the keyboard columns).
        ld    a,7                 ; select AY register 7
        ld    bc,0xF40E
        out   (c),a
        ld    a,0xC0              ; Port C: select PSG register
        ld    bc,0xF600
        out   (c),a
        ld    a,0x3E              ; reg 7 = Port A input (bit 6 = 0)
        ld    bc,0xF40E
        out   (c),a
        ld    a,0x80              ; Port C: write PSG register
        ld    bc,0xF600
        out   (c),a
        ; A Port A write re-runs update_psg() with the CURRENT PSG function;
        ; after Port C = 0x80 the function is "write", so the Port A = 14
        ; below would spuriously data_w(14) into register 7.  Select "inactive"
        ; first (the CPC firmware pattern) so the Port A write is a no-op.
        ld    a,0x00              ; Port C: PSG inactive (BDIR=0, BC1=0)
        ld    bc,0xF600
        out   (c),a
        ld    a,14                ; select AY register 14 (Port A)
        ld    bc,0xF40E
        out   (c),a
        ld    a,0xC0
        ld    bc,0xF600
        out   (c),a
        ; switch Port A to input so the Z80 reads the AY Port A = the keyboard
        ld    a,0x92
        ld    bc,0xF700
        out   (c),a
 endif
        jp    MAIN

; --------------------------------------------------------------------- data
; Everything the relocated blocks read must sit ahead of them, so the labels
; keep their ROM addresses.
 if     RENDER_EN
boot_crtc:                         ; SCREEN-GLITCH: render_room's CRTC values
        defb  0,63, 1,40, 2,46, 3,0x8E, 4,38, 5,0, 6,25, 7,30, 9,7, 12,SCREEN>>10
 endif
asic_unlock:
        defb  0xFF,0x77,0xB3,0x51,0xA8,0xD4,0x62,0x39,0x9C,0x46,0x2B,0x15,0x8A,0xCD,0xEE
boot_state:
        incbin "build/boot_state_cart.bin"  ; the engine's initial state, dumped at
                                        ; script 1's start (tools/mkbootstate.py),
                                        ; WITHOUT the object owner/state records
                                        ; (SPLIT1-IRQ H2: obj_init holds them)
obj_init:                               ; OBJ-775: the 775 packed object bytes
        incbin "build/obj_init.bin"     ; (owner lo / state hi nibble, 00.LFL;
                                        ; tools/mkobjinit.py), copied to OBJTAB
 if     RENDER_EN
; ==================== INPUT (2026-11-21): the keyboard / pad scan, IN ROM - it
; runs only inside keyboard_scan's b0_in / b0_out (cart bank 0 mapped for
; KMAP), so it executes in place here (ROM first; frees the main block).
keyboard_scan_b:
        xor   a                   ; INPUT: the scan only COLLECTS - what is
        ld    (KS_SEEN),a         ; held this scan; ks_post acts on it once
        ld    (KS_DIRS),a
        ; KS-FAST (SPEED-PLAN, 2026-11-26): PSG register 14 selected ONCE a
        ; scan, then one read a row.  (KC-INPUT re-selected it and read every
        ; row twice against a DMA music write moving the PSG latch - HW-34:
        ; the real ASIC's DMA leaves the CPU's selection; konCePCja matches
        ; since its patch.  The scan runs inside split_handler, interrupts
        ; off, so no CPU write interleaves.)  ~7% of the CPU before.
        ld    bc,0xF782           ; PPI control: port A output
        out   (c),c
        ld    bc,0xF40E
        ld    a,14
        out   (c),a               ; port A = register number 14
        ld    bc,0xF6C0
        out   (c),c               ; port C: select register
        ld    bc,0xF600
        out   (c),c               ; inactive
        ld    bc,0xF792           ; port A input
        out   (c),c
        ld    e,0                 ; row 0
ks_row:
        ld    a,0x40              ; read PSG | the row
        or    e
        ld    bc,0xF600
        out   (c),a
        ld    b,0xF4
        in    a,(c)               ; the row's columns (active low)
        ld    b,0xF6
        out   (c),c               ; inactive (C = 0)
        cpl
        ld    d,a                 ; D = the pressed columns (active high)
        or    a
        jr    z,ks_nextrow
        ld    b,0                 ; the column counter
ks_col:
        srl   d                   ; column B's bit -> carry
        jr    nc,ks_coladv
        push  de
        push  bc
        ld    a,e                 ; KMAP[row*8 + column]
        add   a,a
        add   a,a
        add   a,a
        add   a,b
        ld    hl,KMAP
        ld    c,a
        ld    b,0
        add   hl,bc
        ld    a,(hl)              ; the action code
        call  ks_do
        pop   bc
        pop   de
ks_coladv:
        inc   b
        ld    a,b
        cp    8
        jr    nz,ks_col
ks_nextrow:
        inc   e
        ld    a,e
        cp    10
        jr    c,ks_row
        jp    ks_post

; --- dispatch one action (A = the KMAP code)
ks_do:
        or    a
        ret   z                   ; 0 = unmapped
        cp    5
        jr    c,ks_dir            ; 1-4 = a cursor direction
        jr    z,ks_lbtn           ; 5 = left click
        cp    6
        jr    z,ks_rbtn           ; 6 = right click
        cp    7
        jr    z,ks_menu           ; 7 = the menu ('P')
        ld    (KEYHIT),a          ; 8+ = the key's code
        ret
ks_dir:                           ; A = 1 up, 2 right, 3 down, 4 left -> its
        ld    b,a                 ; bit in KS_DIRS (applied once, ks_post)
        ld    a,1
ksd_sh:
        dec   b
        jr    z,ksd_set
        add   a,a
        jr    ksd_sh
ksd_set:
        ld    hl,KS_DIRS
        or    (hl)
        ld    (hl),a
        ret
ks_lbtn:
        ld    hl,KS_SEEN
        set   0,(hl)              ; button 1 / A held this scan
        ret
ks_rbtn:
        ld    hl,KS_SEEN
        set   1,(hl)              ; button 2 / S held this scan
        ret
ks_menu:
        ld    a,5                 ; SAVE-KEY (owner 2026-11-25): P - the GX4000's
        ld    (KEYHIT),a          ; console Pause button - sends the original's F5
        ret                       ; (var 39 = 5: scripts 4 / 122 open the save /
                                  ; load screen; no script tests the old 80)

; INPUT / PER-FRAME INPUT (2026-11-21): act on what the scan collected, once
; per FRAME (input_tick, from the verbs split's interrupt).
; - the cursor moves in 8.8 fixed point: X 0.8, Y 0.4 px per frame (the
;   measured per-pass speed, 4 / 2 px per ~5 frames), x4 while button 2 is
;   held; an axis starting from rest gets half a pixel at once; clamped to
;   0..319 / 0..199 every frame (the sprite follows per frame);
; - button 1: ONE left click per press (its press edge);
; - button 2: held while the cursor moves = the speed modifier; pressed and
;   released WITHOUT moving = the right click (ESC), on the release.
ks_post:
        ld    a,(KS_SEEN)
        and   2
        ld    hl,205              ; X 0.8 px/frame
        ld    de,102              ; Y 0.4 px/frame
        jr    z,kp_spd
        ld    hl,819              ; x4 with button 2: X 3.2
        ld    de,410              ; Y 1.6
kp_spd:
        ld    (KS_SX),hl
        ld    (KS_SY),de
        ld    a,(KS_DIRS)         ; X: right (bit 1) / left (bit 3)
        and   0x0A
        jr    nz,kp_xm
        ld    a,0x80              ; at rest: the next start moves at once
        ld    (KS_AX),a
        jr    kp_y
kp_xm:
        ld    a,(KS_AX)
        ld    l,a
        ld    h,0
        ld    de,(KS_SX)
        add   hl,de
        ld    a,l
        ld    (KS_AX),a           ; the fraction stays
        ld    e,h
        ld    d,0                 ; DE = the whole pixels of this frame
        ld    a,(KS_DIRS)
        bit   1,a
        ld    hl,(MX)
        jr    z,kp_xl
        add   hl,de
        jr    kp_xs
kp_xl:
        or    a
        sbc   hl,de
kp_xs:
        ld    (MX),hl
kp_y:
        ld    a,(KS_DIRS)         ; Y: down (bit 2) / up (bit 0)
        and   0x05
        jr    nz,kp_ym
        ld    a,0x80
        ld    (KS_AY),a
        jr    kp_clip
kp_ym:
        ld    a,(KS_AY)
        ld    l,a
        ld    h,0
        ld    de,(KS_SY)
        add   hl,de
        ld    a,l
        ld    (KS_AY),a
        ld    e,h
        ld    d,0
        ld    a,(KS_DIRS)
        bit   2,a
        ld    hl,(MY)
        jr    z,kp_yu
        add   hl,de
        jr    kp_ys
kp_yu:
        or    a
        sbc   hl,de
kp_ys:
        ld    (MY),hl
kp_clip:
        ld    hl,(MX)             ; MX into 0..319
        bit   7,h
        jr    z,kp_c1
        ld    hl,0
kp_c1:
        ld    de,320
        or    a
        sbc   hl,de
        jr    c,kp_c2
        ld    hl,319
        ld    (MX),hl
        jr    kp_c3
kp_c2:
        add   hl,de
        ld    (MX),hl
kp_c3:
        ld    hl,(MY)             ; MY into 0..199
        bit   7,h
        jr    z,kp_c4
        ld    hl,0
kp_c4:
        ld    de,200
        or    a
        sbc   hl,de
        jr    c,kp_c5
        ld    hl,199
        ld    (MY),hl
        jr    kp_n3
kp_c5:
        add   hl,de
        ld    (MY),hl
kp_n3:
        ld    a,(KS_SEEN)         ; button 2
        and   2
        jr    z,kp_rup
        ld    a,(KS_DIRS)
        or    a
        jr    z,kp_left           ; held, the cursor still: maybe a click
        ld    a,1
        ld    (KS_RUSED),a        ; held AND moving: the speed modifier
        jr    kp_left
kp_rup:
        ld    a,(KS_PREV)
        and   2
        jr    z,kp_left           ; not held before either
        ld    a,(KS_RUSED)        ; released now
        or    a
        jr    nz,kp_rclr          ; it moved the cursor: no click
        ld    a,(RBTN)
        or    0x03                ; a tap: the right click on the release
        ld    (RBTN),a
kp_rclr:
        xor   a
        ld    (KS_RUSED),a
kp_left:
        ld    a,(KS_PREV)         ; button 1: the press edge only
        and   1
        jr    nz,kp_prev
        ld    a,(KS_SEEN)
        and   1
        jr    z,kp_prev
        ld    a,(LBTN)
        or    0x03
        ld    (LBTN),a
kp_prev:
        ld    a,(KS_SEEN)
        ld    (KS_PREV),a
        ret

; ==================== GFX-GLITCH step 2b: the redraw window's helpers, IN ROM
; (IRQ-2B, ROM first): they run only in the render's staging state (RMR2
; 0xA0 = cart bank 0 at 0x0000) - render_room, obj_pass, rr_objredraw - so
; they execute in place here instead of taking RAM-block space.
; The room's whole band as the window: columns 0..80 (40 for a 40-cell
; room), rows 0..16, ROW_BASE 160.  A, HL clobbered.
rb_full:
        xor   a
        ld    (RB_Y0),a
        ld    a,16
        ld    (RB_Y1),a
        ld    hl,0                 ; SCROLL-ROOMS 2a: the band's own block -
        ld    (RB_ROW0),hl         ; row 0 at its start (was 160 at 0xC000)
        ld    a,(CAM_X)            ; SCROLL-ROOMS 2c: the camera's 40 cells,
        ld    (RB_X0),a            ; clipped to the room's width
        add   a,40
        ld    hl,WIDE
        cp    (hl)
        jr    c,rbf_x
        ld    a,(hl)
rbf_x:
        ld    (RB_X1),a
        ret
; GFX-GLITCH step 2b: carry = the current object lies wholly outside the
; RB_* window (obj_pass skips it before decoding).  A, HL clobbered.
obj_overlap:
        ld    a,(obj_col)
        ld    hl,RB_X1
        cp    (hl)
        ccf
        ret   c                    ; col >= X1
        ld    hl,obj_wc
        add   a,(hl)
        dec   a                    ; the last column
        ld    hl,RB_X0
        cp    (hl)
        ret   c                    ; ... < X0
        ld    a,(obj_row)
        ld    hl,RB_Y1
        cp    (hl)
        ccf
        ret   c
        ld    hl,obj_hc
        add   a,(hl)
        dec   a
        ld    hl,RB_Y0
        cp    (hl)
        ret
 ifdef  PLAYABLE
; RRO-LIST (2026-12-12): carry = record obj_i is not drawn - its object not
; intrinsic (OBJTAB bit 7, obj_ent's bound: an id >= OBJ_N is not), or its
; parent's intrinsic bit differs from its recorded parent-state (the parent
; id unbounded, as obj_pass's check was).  From the room page's record list
; (tools/mkbank1.py: [n x (id lo, id hi, parent | state << 7)] below the
; plane list, record i at ROOM_OFF - 11 - 3m - 3(n - i)), read through the
; upper window as sg_stub reads it - no RES access, no field reads.  Staging
; state only (obj_pass).  HL = record 0's entry (ol_base); A, BC, DE
; clobbered, HL kept.
; WALK-STEP (2026-12-14): in the loop phase (OQ_PH = 0) ol_chk walks the
; list itself from record obj_i down - a running entry pointer, i in E -
; and returns NC with obj_i = the first drawable record, or C with obj_i =
; 0 when record 0 is not drawn either (obj_next then takes the queue); a
; rejected record no longer goes round obj_skip / obj_next / obj_slot.
; The queue phase checks its one record (olc_one, the RRO-LIST check).
; HL is not kept (obj_slot / obj_next reload it).
ol_chk:                            ; HL = record 0's entry (olb_hl, below)
        ld    a,(OQ_PH)
        or    a
        jr    nz,olc_one           ; the queue: one record
        ld    a,(obj_i)
        ld    e,a                  ; E = i
        ld    c,a
        ld    b,0
        add   hl,bc
        add   hl,bc
        add   hl,bc                ; record i's entry
olw_l:  ld    c,(hl)
        inc   hl
        ld    b,(hl)               ; BC = the id; HL = entry + 1
        ld    a,b
        cp    (OBJ_N-1) >> 8
        jr    nc,olw_big           ; id >= 0x300
olw_tab:
        push  hl
        ld    hl,OBJTAB
        add   hl,bc
        bit   7,(hl)
        pop   hl
        jr    z,olw_rej            ; not intrinsic: not drawn
        inc   hl
        ld    a,(hl)               ; parent | parent-state << 7
        and   0x7F
        jr    z,olw_yes            ; no parent: drawn
        ld    d,(hl)               ; D = the parent byte
        dec   a
        ld    c,a
        ld    b,0
        push  hl
        ld    hl,(olb_hl+1)        ; record 0's entry
        add   hl,bc
        add   hl,bc
        add   hl,bc                ; the parent's entry
        ld    a,(hl)
        inc   hl
        ld    h,(hl)
        ld    l,a                  ; its id (unbounded, as before)
        ld    bc,OBJTAB
        add   hl,bc
        ld    a,(hl)
        xor   d
        rla                        ; carry = the two bits differ
        pop   hl
        jr    nc,olw_yes
        dec   hl                   ; HL = entry + 1
olw_rej:
        ld    a,e
        or    a
        jr    z,olw_end            ; record 0: the loop is over
        dec   e
        ld    bc,-4
        add   hl,bc                ; record i - 1's entry
        jr    olw_l
olw_big:
        jr    nz,olw_rej           ; >= 0x400: >= OBJ_N
        ld    a,c
        cp    OBJ_N & 0xFF
        jr    nc,olw_rej           ; 0x307 - 0x3FF: >= OBJ_N
        jr    olw_tab
olw_yes:
        push  hl                   ; RECT-EARLY: the record's fields, guards
        ld    a,e                  ; and window (ol_rect) - a rejected one
        call  ol_rect              ; steps to the next record here
        pop   hl
        jr    c,olw_out
        ld    a,e
        ld    (obj_i),a
        jr    ol_acc               ; drawn: one cell or the general path
olw_out:
        dec   hl                   ; HL = entry + 1
        jr    olw_rej
olw_end:
        xor   a
        ld    (obj_i),a
        scf
        ret
olc_one:
        ld    a,(obj_i)
        ld    c,a
        ld    b,0
        push  hl
        add   hl,bc
        add   hl,bc
        add   hl,bc                ; record i's entry
        ld    c,(hl)
        inc   hl
        ld    b,(hl)               ; BC = the object id
        inc   hl
        ld    e,(hl)               ; E = parent | parent-state << 7
        ld    hl,OBJ_N-1           ; obj_ent's bound, inline: an id >=
        or    a                    ; OBJ_N reads its dummy (0) - not drawn
        sbc   hl,bc
        jr    c,olc_no
        ld    hl,OBJTAB
        add   hl,bc
        bit   7,(hl)
        jr    z,olc_no             ; not intrinsic: not drawn
        pop   hl
        ld    a,e
        and   0x7F
        jr    z,olc_rect           ; no parent: drawn, if ol_rect agrees
        dec   a
        ld    c,a
        ld    b,0
        add   hl,bc
        add   hl,bc
        add   hl,bc                ; the parent's entry
        ld    a,(hl)
        inc   hl
        ld    h,(hl)
        ld    l,a                  ; its id
        ld    bc,OBJTAB
        add   hl,bc
        ld    a,(hl)
        xor   e
        rla                        ; carry = the two bits differ: not drawn
        ret   c
olc_rect:
        ld    a,(obj_i)            ; RECT-EARLY: the fields, guards, window
        call  ol_rect
        ret   c
; ONE-CELL (2026-12-14): ol_chk's accept (stack top = obj_slot's return).
; A one-cell record (wc = hc = 1) drops that return and is drawn by
; ob_one; any other returns NC to obj_slot's general path.
ol_acc:
        ld    hl,(obj_wc)          ; L = wc, H = hc
        dec   l
        jr    nz,ola_gen
        dec   h
        jr    nz,ola_gen
        pop   hl                   ; obj_slot's return: not taken
        jr    ob_one
ola_gen:
        or    a                    ; NC: drawn, the general path
        ret
olc_no: pop   hl
        scf
        ret
; ONE-CELL: obj_pass's drawn path for one cell, after ol_rect (which has
; tested the cell against the window - for wc = hc = 1 its overlap test
; is PERF-STRIP's column test and obj_clip's).  obj_pass's own steps in
; order: the image (res_word, obj_dec, size 3), the cell's colour-3 pens
; (obj_cy), CHPTR, obj_cb (obj_strip's), obj_line = row * 8, obj_rows;
; then obj_skip.  obj_line / obj_stp / obj_cyc / obj_pp / obj_cp / obj_cpb
; are left as they are (each written before read on obj_pass's paths).
ob_one:
        ld    bc,3                 ; 3 x wc x hc
        ld    hl,RES+28
        ld    a,(obj_i)
        call  res_word             ; HL = the staged image (BC kept)
        call  obj_dec              ; OC_BASE = its decoded copy
        ld    hl,(OC_BASE)
        ld    c,(hl)               ; C = the picture byte
        inc   hl
        ld    a,(hl)               ; the colour byte
        and   0x07
        ld    e,a
        ld    d,0
        ld    hl,zakmap
        add   hl,de                ; Zak EGA map, then the pen
        ld    e,(hl)
        ld    hl,(P_PENFOR)
        add   hl,de
        call  pf_rd                ; (BC kept)
        ld    e,a
        ld    d,0
        ld    hl,ltab
        add   hl,de
        ld    a,(hl)
        ld    (FL+3),a
        ld    hl,rtab
        add   hl,de
        ld    a,(hl)
        ld    (FR+3),a
        ld    l,c
        ld    h,d                  ; (D = 0)
        add   hl,hl
        add   hl,hl
        add   hl,hl
        ld    de,CHARMAP
        add   hl,de
        ld    (CHPTR),hl
        ld    a,(WIDE)
        or    a
        ld    a,(obj_col)
        jr    z,obo_nw
        add   a,a                  ; a wide room: two bytes per cell
obo_nw: ld    (obj_cb),a
        ld    a,(obj_row)
        add   a,a
        add   a,a
        add   a,a
        ld    (obj_line),a         ; row * 8: the band's line
        call  obj_rows
        jp    obj_skip
        assert obj_hc == obj_wc + 1
; RECT-EARLY (2026-12-14): record A's fields from the staged record (rec_at:
; RES + 28 + 2n + 2i holds its offset; +7 col, +8 row & 0x7F, +9 wc, +13 &
; 0xF8 >> 3 hc - the bytes dm_stub patches, so a moved record is read as it
; stands), obj_slot's guards (col >= 120, row >= 16, wc = 0, hc = 0) and
; obj_overlap's four window tests (the same mod-256 sums).  Carry = not
; drawn; NC = drawn, obj_col / obj_row / obj_wc / obj_hc stored (obj_hc
; always).  BC, D, HL clobbered; E kept.  Staging state only.
ol_rect:
        add   a,a
        ld    c,a
        ld    a,(obj_n)
        add   a,a
        add   a,low (RES+28)       ; (RES = 0x4000: no carry, n < 100)
        ld    l,a
        ld    h,high (RES+28)
        ld    b,0
        add   hl,bc
        ld    a,(hl)
        inc   hl
        ld    h,(hl)
        ld    l,a
        set   6,h                  ; HL = &res[co]
        ld    bc,7
        add   hl,bc
        ld    a,(hl)               ; col
        cp    120                  ; BUS H5: the widest room
        ccf
        ret   c
        ld    d,a
        inc   hl
        ld    a,(hl)
        and   0x7F                 ; row
        cp    16
        ccf
        ret   c
        ld    c,a
        inc   hl
        ld    a,(hl)               ; wc
        or    a
        scf
        ret   z                    ; zero-size: nothing drawn
        ld    b,a
        inc   hl
        inc   hl
        inc   hl
        inc   hl
        ld    a,(hl)               ; height px
        and   0xF8
        scf
        ret   z
        rrca
        rrca
        rrca                       ; hc
        ld    (obj_hc),a
        dec   a
        add   a,c                  ; the last row
        ld    hl,RB_Y0
        cp    (hl)
        ret   c                    ; ... < Y0
        inc   l                    ; RB_Y1
        ld    a,c
        cp    (hl)
        ccf
        ret   c                    ; row >= Y1
        ld    l,low RB_X1
        ld    a,d
        cp    (hl)
        ccf
        ret   c                    ; col >= X1
        dec   l                    ; RB_X0
        add   a,b
        dec   a                    ; the last column
        cp    (hl)
        ret   c                    ; ... < X0
        ld    hl,obj_col           ; drawn (NC)
        ld    (hl),d
        inc   l
        ld    (hl),c               ; obj_row
        inc   l
        ld    (hl),b               ; obj_wc
        ret
        assert RB_Y1 == RB_Y0 + 1 && RB_X0 == RB_X1 - 1 && (RB_X1 >> 8) == (RB_Y0 >> 8)
        assert obj_row == obj_col + 1 && obj_wc == obj_col + 2 && (obj_col & 0xFF) < 0xFE
; ONE-ROW (2026-12-14): render_band's entry (reached by its jp; RBT-ROOM:
; RBT_V kept) - RB_LC = 0xFF (no cell colour yet: a cell's is 0-7), CXCTR =
; X0; a window of more than one cell row goes on in the general walk
; (cx_loop, render_band's RAM block).  A window one cell row tall (Y1 = Y0 +
; 1, every lobby call) walks its columns here: the first column's SPTR /
; COLMAP / PICMAP as cx_loop computes them, then a column's next by SPTR +
; 1 (+ 2 wide), COLMAP / PICMAP + 16.  CYCTR ends Y1 and the registers A /
; F / HL as the general walk leaves them; SPTR ends at the last cell's (the
; walk's: + 80 - written before read by render_band and obj_rows), BC / DE
; differ (obj_pass, every caller's next, reads neither).  Staging state.
; DARK-B (2026-12-20): with the flashlight window on (FW_ST bit 0) the walk
; is a call: then every cell of the RB_* window outside the light's cells
; is black (pen 0), and RB_* narrows to the light's cells for obj_pass -
; each caller's next - so no render, scroll or object redraw lights the
; dark room.
rb_ent:
        ld    a,(FW_ST)
        rrca
        jp    c,rb_fw
rb_walk:
        ld    a,0xFF
        ld    (RB_LC),a
        ld    a,(RB_X0)
        ld    (CXCTR),a
        ld    a,(RB_Y0)
        inc   a
        ld    hl,RB_Y1
        cp    (hl)
        jp    nz,cx_loop           ; more rows (or none): the general walk
rb_one:
        ld    (CYCTR),a            ; = Y1, the general walk's end value
        ld    a,(WIDE)
        or    a
        ld    a,(CXCTR)
        jr    z,ro_nw
        add   a,a                  ; the cell owns two bytes
ro_nw:  ld    hl,(RB_ROW0)
        add   a,l
        ld    l,a
        jr    nc,ro_nc
        inc   h
ro_nc:  ld    a,h
        add   a,ROOM_SCR>>8
        ld    h,a
        ld    (SPTR),hl
        ld    a,(CXCTR)
        ld    l,a
        ld    h,0
        add   hl,hl
        add   hl,hl
        add   hl,hl
        add   hl,hl
        ld    a,(RB_Y0)
        ld    e,a
        ld    d,0
        add   hl,de
        push  hl
        ld    de,COLMAP
        add   hl,de
        ld    b,h
        ld    c,l                  ; BC = the cell's COLMAP byte
        pop   hl
        ld    de,PICMAP
        add   hl,de
        ex    de,hl                ; DE = its PICMAP byte
ro_cell:
        ld    a,(bc)               ; the colour (render_band's cy_loop)
        and   0x07
        ld    hl,RB_LC
        cp    (hl)
        jr    z,ro_pens
        ld    (hl),a
        push  de
        ld    e,a
        ld    d,0
        ld    hl,zakmap
        add   hl,de
        ld    a,(hl)
        ld    e,a
        ld    d,0
        ld    hl,(P_PENFOR)
        add   hl,de
        call  pf_rd
        push  af
        ld    e,a
        ld    d,0
        ld    hl,ltab
        add   hl,de
        ld    a,(hl)
        ld    (FL+3),a
        pop   af
        ld    e,a
        ld    d,0
        ld    hl,rtab
        add   hl,de
        ld    a,(hl)
        ld    (FR+3),a
        pop   de
ro_pens:
        ld    a,(de)               ; char index
        ld    l,a
        ld    h,CHARMAP >> 11
        add   hl,hl
        add   hl,hl
        add   hl,hl
        ld    (CHPTR),hl
        call  rbf_cell             ; (BC, DE kept)
        ld    hl,(SPTR)            ; the next column's cell
        inc   hl
        ld    a,(WIDE)
        or    a
        jr    z,ro_s1
        inc   hl
ro_s1:  ld    (SPTR),hl
        ld    hl,16
        add   hl,bc
        ld    b,h
        ld    c,l
        ld    hl,16
        add   hl,de
        ex    de,hl
        ld    hl,CXCTR
        inc   (hl)
        ld    a,(hl)
        ld    hl,RB_X1
        cp    (hl)
        jp    nz,ro_cell
        ret
        assert (CHARMAP & 0x7FF) == 0

; ==================== DARK-ROOMS step B (2026-12-20): the flashlight window
; ScummVM drawFlashlight (Zak): with VAR_CURRENT_LIGHTS (var 12) having the
; flashlight (4) and not the room lights (2), the room is black but for a
; window xStrips * 8 x yStrips * 8 around the pointer - x = (mouse.x & ~7) -
; w / 2, y = ((mouse.y - 16) & ~1) - h / 2, clipped to the 320 x 128 view -
; drawn from the background each pass, its corners rounded by the v1 curve
; tables.  Here: the band's bytes (a cell = 2 bytes x 8 lines, line +0x800,
; cell (x, row) at 80 row + 2 x); the light's cells are redrawn when the
; window moves (render_band + obj_pass, narrowed by rb_fw), then fw_mask
; blacks their lines outside it and rounds its corners.  Cart page 0; the
; staging state (rro_rect2's end, every pass the actor core arms it).

; render_band's walk, then the cells outside the light black, RB_* narrowed
rb_fw:
        call  rb_walk
        push  ix
        call  fw_cells              ; D = c0, E = c1, B = r0, C = r1
        push  bc
        push  de
        ld    ix,0
        add   ix,sp                 ; (ix+0) c1, (ix+1) c0, (ix+2) r1, (ix+3) r0
        ld    a,(RB_Y0)
        ld    b,a
rfw_y:  ld    a,b
        ld    hl,RB_Y1
        cp    (hl)
        jr    nc,rfw_done
        ld    a,(RB_X0)
        ld    c,a
rfw_x:  ld    a,c
        ld    hl,RB_X1
        cp    (hl)
        jr    nc,rfw_ny
        ld    a,b
        cp    (ix+3)
        jr    c,rfw_out             ; row < r0
        cp    (ix+2)
        jr    nc,rfw_out            ; row >= r1
        ld    a,c
        cp    (ix+1)
        jr    c,rfw_out             ; col < c0
        cp    (ix+0)
        jr    nc,rfw_out            ; col >= c1
        ld    hl,FW_ST              ; a light cell drawn: its mask is due
        set   1,(hl)
        jr    rfw_nx
rfw_out:
        push  bc
        ld    a,b
        ld    e,c
        call  fw_addr
        call  fw_zc
        pop   bc
rfw_nx: inc   c
        jr    rfw_x
rfw_ny: inc   b
        jr    rfw_y
rfw_done:
        ld    hl,RB_X0              ; RB_* = RB_* n the light's cells
        ld    a,(ix+1)
        cp    (hl)
        jr    c,rfi_1
        ld    (hl),a                ; X0 = max(X0, c0)
rfi_1:  inc   hl
        ld    a,(ix+0)
        cp    (hl)
        jr    nc,rfi_2
        ld    (hl),a                ; X1 = min(X1, c1)
rfi_2:  inc   hl
        ld    a,(ix+3)
        cp    (hl)
        jr    c,rfi_3
        ld    (hl),a                ; Y0 = max(Y0, r0)
rfi_3:  inc   hl
        ld    a,(ix+2)
        cp    (hl)
        jr    nc,rfi_4
        ld    (hl),a                ; Y1 = min(Y1, r1)
rfi_4:  pop   de
        pop   bc
        pop   ix
        ret
        assert RB_X1 == RB_X0 + 1 && RB_Y0 == RB_X0 + 2 && RB_Y1 == RB_X0 + 3

; the light's cells from FW_*: D = c0, E = c1 (room cells), B = r0, C = r1
; (rows); none (all 0) when it is empty.  A, HL clobbered.
fw_cells:
        ld    a,(FW_BW)
        or    a
        jr    z,fwc_none
        ld    a,(FW_H)
        or    a
        jr    z,fwc_none
        ld    a,(FW_BX)
        srl   a
        ld    hl,FW_CAM
        add   a,(hl)
        ld    d,a
        ld    a,(FW_BX)
        ld    hl,FW_BW
        add   a,(hl)
        inc   a
        srl   a
        ld    hl,FW_CAM
        add   a,(hl)
        ld    e,a
        ld    a,(FW_Y)
        rrca
        rrca
        rrca
        and   0x1F
        ld    b,a
        ld    a,(FW_Y)
        ld    hl,FW_H
        add   a,(hl)
        add   a,7
        rrca
        rrca
        rrca
        and   0x1F
        ld    c,a
        ret
fwc_none:
        ld    de,0
        ld    b,d
        ld    c,d
        ret

; A = row, E = room cell -> HL = 80 row + 2 cell (the cell's first byte,
; line 0) - in the staging when FW_STG = 32 (H6: + 0xC0A0, fw_rowtab_s).
; A, D, E clobbered.
fw_addr:
        ld    d,e
        add   a,a
        ld    l,a
        ld    a,(FW_STG)
        add   a,l
        ld    l,a
        ld    h,0
        push  de
        ld    de,fw_rowtab
        add   hl,de
        ld    e,(hl)
        inc   hl
        ld    d,(hl)
        ex    de,hl
        pop   de
        ld    e,d
        ld    d,0
        add   hl,de
        add   hl,de
        ret
fw_rowtab:
        dw    0, 80, 160, 240, 320, 400, 480, 560
        dw    640, 720, 800, 880, 960, 1040, 1120, 1200
; DARK-B-GLITCH-2 H6: the staging - the main screen's rows 2-17 (0xC0A0 +
; 80 row), under the room band's split: never shown, the band's layout
fw_rowtab_s:
        dw    0xC0A0, 0xC0F0, 0xC140, 0xC190, 0xC1E0, 0xC230, 0xC280, 0xC2D0
        dw    0xC320, 0xC370, 0xC3C0, 0xC410, 0xC460, 0xC4B0, 0xC500, 0xC550
        assert fw_rowtab_s == fw_rowtab + 32
FW_STG_OFF      equ   0xC0A0          ; the staging's offset from the band

; HL = a cell's first byte -> its 8 lines x 2 bytes black.  A, B, HL clobbered.
fw_zc:
        ld    b,8
fwzc_l: ld    (hl),0
        inc   hl
        ld    (hl),0
        dec   hl
        ld    a,h
        add   a,8
        ld    h,a
        djnz  fwzc_l
        ret

; D = x0, E = x1 (room cells), B = y0, C = y1 (rows) -> those cells black
; (an empty rectangle: nothing).  A, HL clobbered; BC, DE kept.
fw_zrect:
        ld    a,d
        cp    e
        ret   nc
        ld    a,b
        cp    c
        ret   nc
        push  bc
fzr_y:  ld    a,d
fzr_x:  push  af
        push  bc
        push  de
        ld    e,a
        ld    a,b
        call  fw_addr
        call  fw_zc
        pop   de
        pop   bc
        pop   af
        inc   a
        cp    e
        jr    c,fzr_x
        inc   b
        ld    a,b
        cp    c
        jr    c,fzr_y
        pop   bc
        ret

; the window this pass -> FW_NEW (CAM_X, first byte, width, first line,
; height); empty (0s) without strips.  A, BC, DE, HL clobbered.
fw_calc:
        ld    a,(CAM_X)
        ld    (FW_NEW),a
        ld    de,(FLASHL)           ; E = xStrips, D = yStrips
        ld    a,e
        or    a
        jr    z,fwk_none
        ld    a,d
        or    a
        jr    nz,fwk_x
fwk_none:
        ld    hl,FW_NEW+1
        ld    b,4
fwk_z:  ld    (hl),0
        inc   hl
        djnz  fwk_z
        ret
fwk_x:  ld    hl,(MX)               ; x = (mouse.x & ~7) - w / 2
        ld    a,l
        and   0xF8
        ld    l,a
        ld    a,e
        add   a,a
        add   a,a                   ; xStrips * 4 = w / 2
        ld    c,a
        ld    b,0
        or    a
        sbc   hl,bc
        bit   7,h
        jr    z,fwk_x0
        ld    hl,0                  ; clipped at the left
fwk_x0: ld    a,c
        add   a,a
        ld    c,a                   ; BC = w
        push  hl
        add   hl,bc                 ; x + w
        ex    de,hl
        ld    hl,320
        or    a
        sbc   hl,de                 ; 320 - (x + w)
        pop   hl
        jr    nc,fwk_x1
        ld    hl,320                ; clipped at the right: 320 - w
        or    a
        sbc   hl,bc
fwk_x1: srl   h                     ; the band byte = x / 4
        rr    l
        srl   h
        rr    l
        ld    a,l
        ld    (FW_NEW+1),a
        ld    a,c
        rrca
        rrca
        and   0x3F
        ld    (FW_NEW+2),a          ; w / 4 bytes
        ld    hl,(MY)               ; y = ((mouse.y - 16) & ~1) - h / 2
        ld    de,-16
        add   hl,de
        res   0,l
        ld    a,(FLASHL+1)
        add   a,a
        add   a,a                   ; yStrips * 4 = h / 2
        ld    c,a
        ld    b,0
        or    a
        sbc   hl,bc
        bit   7,h
        jr    z,fwk_y0
        ld    hl,0                  ; clipped at the top
fwk_y0: ld    a,c
        add   a,a
        ld    c,a                   ; C = h
        ld    a,l
        add   a,c
        jr    c,fwk_yc
        cp    129
        ld    a,l
        jr    c,fwk_y1
fwk_yc: ld    a,128                 ; clipped at the bottom: 128 - h
        sub   c
fwk_y1: ld    (FW_NEW+3),a
        ld    a,c
        ld    (FW_NEW+4),a
        ret

; the end of every redraw pass (rro_rect2): both rectangles consumed - left
; empty, so a pass run for the window alone (bb_objredraw: FW_ST nonzero)
; redraws nothing else; the window kept with the lights.  FW_ST: bit 0 on,
; bit 1 a render drew light cells (the mask due), bit 2 a lights change
; (h_lights) to check.
fw_pass:
        xor   a                     ; H6: fw_addr on the band (fwi_flush's
        ld    (FW_STG),a            ; staging is never left on)
        ld    hl,0x00FF             ; (X0, X1) = (0xFF, 0): empty
        ld    (DIRTY_X0),hl
        ld    (DIRTY_Y0),hl
        ld    (DIRTY2_X0),hl
        ld    (DIRTY2_X0+2),hl
        ld    hl,FW_ST
        res   2,(hl)                ; the lights change: checked now
        ld    a,(VARS+24)
        and   6
        cp    4
        jr    z,fwp_on
        ld    a,(FW_ST)             ; no flashlight: once off, the band lit again
        or    a
        ret   z
        xor   a
        ld    (FW_ST),a
        call  rb_full
        call  render_band
        jp    obj_pass
fwp_on: call  fw_calc
        ld    a,(FW_ST)
        rrca
        jr    nc,fwp_enter
        ld    hl,FW_NEW
        ld    de,FW_CAM
        ld    b,5
fwp_cmp:
        ld    a,(de)
        cp    (hl)
        jr    nz,fwp_chg
        inc   hl
        inc   de
        djnz  fwp_cmp
        ld    a,(FW_ST)
        and   2
        ret   z                     ; the same window, nothing drew over it
        jr    fwp_mask
fwp_chg:
        ld    a,(FW_CAM)            ; the camera kept: only what changes
        ld    hl,FW_NEW
        cp    (hl)
        jp    z,fwp_inc
fwp_move:
        call  fw_cells              ; the old light's cells black
        call  fw_zrect
        call  fw_store
        call  fw_cells              ; the new one's drawn
        ld    a,d
        ld    (RB_X0),a
        ld    a,e
        ld    (RB_X1),a
        ld    a,b
        ld    (RB_Y0),a
        ld    a,c
        ld    (RB_Y1),a
        ld    a,d
        cp    e
        jr    nc,fwp_mask           ; (no light: nothing to draw)
        ld    a,b
        cp    c
        jr    nc,fwp_mask
        ld    a,b                   ; RB_ROW0 = 80 Y0 (render_band's walk)
        ld    e,0
        call  fw_addr
        ld    (RB_ROW0),hl
        call  render_band
        call  obj_pass
        jr    fwp_mask
fwp_enter:
        call  fw_store
        ld    hl,FW_ST
        ld    (hl),1
        call  rb_full               ; the whole band: black but the light
        call  render_band
        call  obj_pass
fwp_mask:
        call  fw_mask
        ld    hl,FW_ST
        res   1,(hl)
        jp    rb_full
fw_store:
        ld    hl,FW_NEW
        ld    de,FW_CAM
        ld    bc,5
        ldir
        ret
        assert FW_BX == FW_CAM + 1 && FW_BW == FW_CAM + 2 && FW_Y == FW_CAM + 3 && FW_H == FW_CAM + 4

; DARK-B-GLITCH (2026-12-21): a move with the camera kept - drawn so no
; stage of it shows the whole window: row by row the new light's cells that
; gain a lit pixel (fwi_need) are redrawn in runs and the row masked at
; once; the cells the light keeps are left as they are (the mask only
; darkens); the old light's cells outside the new one go black last.
; Frame (IX): +0 Oc0, +1 Oc1, +2 OY, +3 OY + OH (the old light), +4 NY,
; +5 NY + NH (the new), +6 the row, +7 the run's first cell (0xFF: none),
; +8 Nc0, +9 Nc1, +10 Nr1, +11 the cell, +12 Nr0, +13 Or1, +14 Owx0, +15
; Owx1 (the old window's bytes, room: it starts and ends at half a cell),
; +16 .. +19 the pending rectangle's c0, c1, r0, r1 (LIGHT-OPT O2; +16 0xFF:
; none).
fwp_inc:
        push  ix
        call  fw_cells              ; the old light: D = c0, E = c1
        ld    a,(FW_Y)
        ld    c,a
        ld    a,(FW_H)
        add   a,c
        ld    b,a
        ld    hl,-20
        add   hl,sp
        ld    sp,hl
        ld    ix,0
        add   ix,sp
        ld    (ix+16),0xFF          ; O2: no pending rectangle
        ld    (ix+0),d
        ld    (ix+1),e
        ld    (ix+2),c
        ld    (ix+3),b
        ld    a,(FW_CAM)            ; the old window's bytes (room): wx0, wx1
        add   a,a
        ld    hl,FW_BX
        add   a,(hl)
        ld    (ix+14),a
        ld    hl,FW_BW
        add   a,(hl)
        ld    (ix+15),a
        call  fw_store
        call  fw_cells              ; the new: D = c0, E = c1, B = r0, C = r1
        ld    (ix+8),d
        ld    (ix+9),e
        ld    (ix+10),c
        ld    (ix+12),b
        ld    (ix+6),b
        ld    a,(FW_Y)
        ld    (ix+4),a
        ld    hl,FW_H
        add   a,(hl)
        ld    (ix+5),a
fwi_r:  ld    a,(ix+6)              ; the new light's rows
        cp    (ix+10)
        jr    nc,fwi_old
        ld    (ix+7),0xFF
        ld    a,(ix+8)
        ld    (ix+11),a
fwi_c:  ld    a,(ix+11)
        cp    (ix+9)
        jr    nc,fwi_eor
        call  fwi_need
        jr    nc,fwi_skip
        ld    a,(ix+7)
        inc   a
        jr    nz,fwi_nx             ; a run open
        ld    a,(ix+11)
        ld    (ix+7),a
        jr    fwi_nx
fwi_skip:
        call  fwi_flush
fwi_nx: inc   (ix+11)
        jr    fwi_c
fwi_eor:
        call  fwi_flush
        ld    a,(ix+6)
        call  fw_mask_row           ; (IX kept)
        inc   (ix+6)
        jr    fwi_r
fwi_old:                            ; the old light's cells outside the new: black
        call  fwi_pend              ; (O2: the last rectangle drawn first)
        ld    a,(ix+3)
        add   a,7
        rrca
        rrca
        rrca
        and   0x1F
        ld    (ix+13),a             ; Or1
        ld    a,(ix+2)
        rrca
        rrca
        rrca
        and   0x1F
        ld    (ix+6),a              ; Or0
fwo_r:  ld    a,(ix+6)
        cp    (ix+13)
        jr    nc,fwi_end
        ld    a,(ix+0)
        ld    (ix+11),a
fwo_c:  ld    a,(ix+11)
        cp    (ix+1)
        jr    nc,fwo_nr
        cp    (ix+8)
        jr    c,fwo_z               ; left of the new light
        cp    (ix+9)
        jr    nc,fwo_z              ; right of it
        ld    a,(ix+6)
        cp    (ix+12)
        jr    c,fwo_z               ; above it
        cp    (ix+10)
        jr    c,fwo_nc              ; in it: masked already
fwo_z:  ld    a,(ix+6)
        ld    e,(ix+11)
        call  fw_addr
        call  fw_zc
fwo_nc: inc   (ix+11)
        jr    fwo_c
fwo_nr: inc   (ix+6)
        jr    fwo_r
fwi_end:
        ld    hl,20
        add   hl,sp
        ld    sp,hl
        pop   ix
        ld    hl,FW_ST
        res   1,(hl)
        jp    rb_full
; the run [+7, +11) of row +6, if one is open: closed.  LIGHT-OPT O2: a run
; with the pending rectangle's cells, in the row below it, makes it one row
; taller; another run has the pending one drawn (fwi_pend) and becomes the
; pending one.  IX kept.
; ZOOM-SWAP shares the staging: bb_freeze shows those rows (split_room
; patched) around rr_objredraw, whose end runs fw_pass - while the view is
; frozen the run is drawn in place at once (H5), the row's mask follows.
fwi_flush:
        ld    a,(ix+7)
        cp    0xFF
        ret   z
        ld    d,a                   ; D = the run's first cell
        ld    (ix+7),0xFF
        ld    a,(spr_hi+1)
        cp    ROOM_SCR>>10 & 0x30
        jr    nz,fwi_dir
        ld    a,(ix+16)
        cp    d
        jr    nz,fwi_new
        ld    a,(ix+17)
        cp    (ix+11)
        jr    nz,fwi_new
        ld    a,(ix+19)
        cp    (ix+6)
        jr    nz,fwi_new
        inc   (ix+19)               ; the same cells, the next row: merged
        ret
fwi_new:
        push  de
        call  fwi_pend
        pop   de
        ld    (ix+16),d
        ld    a,(ix+11)
        ld    (ix+17),a
        ld    a,(ix+6)
        ld    (ix+18),a
        inc   a
        ld    (ix+19),a
        ret
fwi_dir:
        ld    a,d
        ld    (RB_X0),a
        ld    a,(ix+11)
        ld    (RB_X1),a
        ld    a,(ix+6)
        ld    (RB_Y0),a
        inc   a
        ld    (RB_Y1),a
        dec   a
        ld    e,0
        call  fw_addr               ; (FW_STG = 0: the band)
        ld    (RB_ROW0),hl
        push  ix
        call  render_band
        call  obj_pass
        pop   ix
        ret
; the pending rectangle (+16 .. +19), if any: drawn (render_band + obj_pass,
; narrowed to it) in the staging (H6: FW_STG = 32 - fw_addr's rows, RB_ROW0;
; obj_rows' row table orw_tab), masked there (fw_mask_run), then copied to
; the band a row at a time (fw_cpy) - no stage of it is shown; none after.
; IX kept.
fwi_pend:
        ld    a,(ix+16)
        cp    0xFF
        ret   z
        ld    (RB_X0),a
        ld    a,(ix+17)
        ld    (RB_X1),a
        ld    a,(ix+18)
        ld    (RB_Y0),a
        ld    a,(ix+19)
        ld    (RB_Y1),a
        ld    a,32
        ld    (FW_STG),a
        ld    hl,fw_rowtab_s
        ld    (orw_tab+1),hl
        ld    a,(ix+18)
        ld    e,0
        call  fw_addr
        ld    (RB_ROW0),hl
        push  ix
        call  render_band
        call  obj_pass
        pop   ix
        ld    b,(ix+18)
        ld    c,(ix+19)
        ld    d,(ix+16)
        ld    e,(ix+17)
        call  fw_mask_run           ; (IX kept)
        xor   a
        ld    (FW_STG),a
        ld    hl,ROW80
        ld    (orw_tab+1),hl
fwp_cl: ld    a,(ix+18)             ; a row at a time
        ld    d,(ix+16)
        ld    e,(ix+17)
        call  fw_cpy
        inc   (ix+18)
        ld    a,(ix+18)
        cp    (ix+19)
        jr    c,fwp_cl
        ld    (ix+16),0xFF
        ret

; H6: A = row, D = c0, E = c1 (room cells) -> those cells' 8 lines copied
; from the staging (+ FW_STG_OFF) to the band.  H6c: the split handler's
; mode switch (sf_switch_r) writes MRER_LIVE / the Gate Array itself - the
; upper ROM back on mid copy, the rest of it read from the cart (H6's garbage
; line) - so each chunk (<= 16 bytes, ~1.5 lines under DI; the splits'
; resyncs allow 4) is read with the upper ROM off under DI, MRER_LIVE read
; fresh and never written (as bb_freeze's copy).  A, BC, DE, HL clobbered.
fw_cpy:
        ld    c,a
        ld    a,e
        sub   d
        ret   z
        ret   c
        add   a,a
        ld    b,a                   ; the run's bytes a line
        ld    a,c
        ld    e,d
        push  bc
        call  fw_addr               ; HL = the band's byte (FW_STG = 0)
        pop   bc
        ex    de,hl                 ; DE = the band
        ld    hl,FW_STG_OFF
        add   hl,de                 ; HL = the staging
        ld    c,8
fcp_l:  push  bc                    ; B = the bytes a line, C = lines left
        push  hl
        push  de
        ld    a,b                   ; the line's bytes left
fcp_c:  ld    c,16
        cp    c
        jr    nc,fcp_n
        ld    c,a
fcp_n:  sub   c
        push  af                    ; left after this chunk (Z: none)
        ld    a,(MRER_LIVE)
        or    0x08                  ; the upper ROM off: 0xC000 reads RAM
        ld    b,GA_PORT >> 8
        di
        out   (c),a
        ld    b,0                   ; BC = the chunk
        ldir
        ld    a,(MRER_LIVE)
        ld    b,GA_PORT >> 8
        out   (c),a
        ei
        pop   af
        jr    nz,fcp_c
        pop   de
        pop   hl
        ld    a,h
        add   a,8
        ld    h,a
        ld    a,d
        add   a,8
        ld    d,a
        pop   bc
        dec   c
        jr    nz,fcp_l
        ret
; cell +11 of row +6: CF = it gains a lit pixel - a byte of it outside the
; old window's bytes, or the new light's lines in the row past the old
; light's full lines (its corner lines not full where a byte is one of the
; window's first two or last two: fw_corner).  A, BC, DE clobbered.
fwi_need:
        ld    b,(ix+2)              ; [B, C): the old light's full lines
        ld    c,(ix+3)
        ld    a,(ix+11)
        add   a,a
        ld    e,a                   ; the cell's first byte (room)
        sub   (ix+14)
        jr    c,fwn_yes             ; before wx0
        ld    d,a
        ld    a,(ix+15)
        sub   e
        jr    c,fwn_yes
        cp    2
        jr    c,fwn_yes             ; its second byte at wx1 or past
        cp    4
        jr    c,fwn_edge            ; a byte in the last two
        ld    a,d
        cp    2
        jr    nc,fwn_rows           ; none in the first two
fwn_edge:
        ld    a,b                   ; a first or last column: not its corners
        add   a,8
        ld    b,a
        ld    a,c
        sub   8
        ld    c,a
fwn_rows:
        ld    a,(ix+6)
        add   a,a
        add   a,a
        add   a,a
        ld    e,a                   ; 8 row
        cp    (ix+4)
        jr    nc,fwn_n0
        ld    a,(ix+4)              ; n0 = max(NY, 8 row)
fwn_n0: cp    b
        ret   c                     ; n0 < the first full line
        ld    a,e
        add   a,8
        cp    (ix+5)
        jr    c,fwn_n1
        ld    a,(ix+5)              ; n1 = min(NY + NH, 8 row + 8)
fwn_n1: ld    d,a
        ld    a,c
        cp    d                     ; CF: the last full line + 1 < n1
        ret
fwn_yes:
        scf
        ret

; the light's cells, line by line: black outside the window's lines and
; bytes, its corners rounded (the v1 curve tables: one mode-0 pixel a value -
; 0xAA a byte's left pixel, 0x55 its right).  The reads go through FW_RD
; (RAM: the lower ROM off for one byte - block 0 lies under this page).
; Frame (IX): +0 lb0, +1 lb1 (the cells' bytes, room bytes), +2 wx0, +3 wx1
; (the window's), +4 Y, +5 Y + H, +6 the line, +7 the cells' last line + 1,
; +8 / +9 the line's row base (LIGHT-OPT O1).
fw_mask:
        call  fw_rdcp
        call  fw_cells
        jr    fwm_go
; DARK-B-GLITCH-2 H6: rows [B, C), cells [D, E) only (a run, in the
; staging; LIGHT-OPT O2: rows [B, C), was row A)
fw_mask_run:
        push  de
        push  bc
        call  fw_rdcp
        pop   bc
        pop   de
        jr    fwm_go
; DARK-B-GLITCH: row A of the light only (a row of its cells)
fw_mask_row:
        push  af
        call  fw_rdcp
        call  fw_cells
        pop   af
        ld    b,a
        inc   a
        ld    c,a
fwm_go: ld    a,d
        cp    e
        ret   nc
        ld    a,b
        cp    c
        ret   nc
        push  ix
        push  hl                    ; +8, +9: the row's base (O1; set at its line 0)
        ld    a,c
        add   a,a
        add   a,a
        add   a,a
        ld    h,a                   ; +7: 8 r1
        ld    a,b
        add   a,a
        add   a,a
        add   a,a
        ld    l,a                   ; +6: 8 r0
        push  hl
        ld    a,(FW_Y)
        ld    l,a
        ld    a,(FW_H)
        add   a,l
        ld    h,a                   ; +5: Y + H, +4: Y
        push  hl
        ld    a,(FW_CAM)
        add   a,a
        ld    hl,FW_BX
        add   a,(hl)
        ld    c,a                   ; +2: wx0
        ld    hl,FW_BW
        add   a,(hl)
        ld    b,a                   ; +3: wx1
        push  bc
        ld    a,d
        add   a,a
        ld    c,a                   ; +0: lb0
        ld    a,e
        add   a,a
        ld    b,a                   ; +1: lb1
        push  bc
        ld    ix,0
        add   ix,sp
fwm_l:  ld    a,(ix+6)
        cp    (ix+7)
        jr    nc,fwm_end
        and   7                     ; LIGHT-OPT O1: the row's base once a row
        jr    nz,fwm_ln             ; (+6 starts at a row's line 0)
        ld    a,(ix+6)
        rrca
        rrca
        rrca
        and   0x1F
        ld    e,0
        call  fw_addr               ; HL = 80 row
        ld    (ix+8),l
        ld    (ix+9),h
        xor   a
fwm_ln: add   a,a
        add   a,a
        add   a,a                   ; + 0x800 a line
        add   a,(ix+9)
        ld    h,a
        ld    l,(ix+8)
        ld    a,(ix+6)
        cp    (ix+4)
        jr    c,fwm_all             ; above the window
        cp    (ix+5)
        jr    nc,fwm_all            ; below it
        ld    a,(ix+0)
        ld    c,(ix+2)
        call  fw_zr                 ; left of it
        ld    a,(ix+3)
        ld    c,(ix+1)
        call  fw_zr                 ; right of it
        ld    a,(ix+6)
        sub   (ix+4)                ; t = L - Y: the top corners' row
        cp    8
        jr    c,fwm_k
        ld    a,(ix+5)
        dec   a
        sub   (ix+6)                ; Y + H - 1 - L: the bottom corners' row
        cp    8
        jr    nc,fwm_nx
fwm_k:  call  fw_corner
        jr    fwm_nx
fwm_all:
        ld    a,(ix+0)
        ld    c,(ix+1)
        call  fw_zr
fwm_nx: inc   (ix+6)
        jr    fwm_l
fwm_end:
        pop   bc
        pop   bc
        pop   bc
        pop   bc
        pop   bc
        pop   ix
        ret

; HL = a line's base (the row's first byte + 0x800 line), A = from, C = to
; (room bytes) -> those bytes black.  HL, C kept; A, B, DE clobbered.
fw_zr:  cp    c
        ret   nc
        ld    e,a
        ld    a,c
        sub   e
        ld    b,a
        ld    d,0
        push  hl
        add   hl,de
fwzr_l: ld    (hl),0
        inc   hl
        djnz  fwzr_l
        pop   hl
        ret

; HL = the line's base, A = the corner row (0-7) -> the window's first two
; bytes AND fw_fwd's row, its last two AND fw_bkw's.  A, BC, DE, HL clobbered.
; LIGHT-OPT O1: a pair in one FW_RD call (was a call a byte, fw_and).
fw_corner:
        add   a,a
        push  af                    ; the row's offset in the tables
        push  hl                    ; the line's base
        ld    e,a
        ld    d,0
        ld    hl,fw_fwd
        add   hl,de
        ld    c,(hl)
        inc   hl
        ld    e,(hl)                ; C, E = the first two bytes' masks
        pop   hl
        push  hl
        ld    a,(ix+2)              ; wx0
        call  fwc_go
        pop   hl
        pop   af
        push  hl
        ld    e,a
        ld    d,0
        ld    hl,fw_bkw
        add   hl,de
        ld    c,(hl)
        inc   hl
        ld    e,(hl)                ; C, E = the last two bytes' masks
        pop   hl
        ld    a,(ix+3)
        sub   2                     ; wx1 - 2
; HL = the line's base, A = the first byte, C / E = the two bytes' masks ->
; both bytes masked (FW_RD returns to the caller).  A, B, D, HL clobbered.
fwc_go: add   a,l                   ; HL = the base + A
        ld    l,a
        jr    nc,fwc_nc
        inc   h
fwc_nc: ld    b,GA_PORT >> 8
        di                          ; H6c: MRER_LIVE read under DI (a split's
        ld    a,(MRER_LIVE)         ; mode switch rewrites it; FW_RD's ei
        ld    d,a                   ; ends the window)
        or    0x0C                  ; both ROMs off (H6: the staging, block 3)
        jp    FW_RD                 ; HL, HL + 1 AND C, E
fw_rdcp:                            ; the mask helper into RAM
        ld    hl,fw_rd_src
        ld    de,FW_RD
        ld    bc,fw_rd_len
        ldir
        ret
; the mask helper, copied to RAM (FW_RD), entered under DI: the ROMs off
; (A) for two bytes - HL AND C, HL + 1 AND E - then D (the mode) back.  C
; is free in out (c): the Gate Array decodes B only (B = 0x7F).
fw_rd_src:
        out   (c),a
        ld    a,(hl)
        and   c
        ld    (hl),a
        inc   hl
        ld    a,(hl)
        and   e
        ld    (hl),a
        out   (c),d
        ei
        ret
fw_rd_len       equ   $ - fw_rd_src
        assert fw_rd_len <= 13 && FW_RD + fw_rd_len <= FW_STG
; ScummVM v1FwdCurveData / v1BkwdCurveData as mode-0 byte masks: a row =
; the window's first (or last) two bytes; rows from the top (bottom: mirrored)
fw_fwd: defb  0x00,0x00, 0x00,0x55, 0x00,0xFF, 0x00,0xFF
        defb  0x55,0xFF, 0x55,0xFF, 0x55,0xFF, 0xFF,0xFF
fw_bkw: defb  0xAA,0x00, 0xFF,0x00, 0xFF,0x00, 0xFF,0xAA
        defb  0xFF,0xAA, 0xFF,0xAA, 0xFF,0xFF, 0xFF,0xFF
; RRO-LIST: obj_pass's entry - record 0's entry (&m - 3(m + n)) into
; obj_slot's ld hl (olb_hl+1, obj_pass's RAM block), once a pass over the
; records.  A, DE, HL clobbered.
ol_base:
        or    a                    ; R47-GUARD: n = 0 (room 47) - no records:
        jr    nz,olb_on            ; obj_pass ends here (its return dropped;
        pop   hl                   ; obj_done pops obj_pass's own af, ei,
        jp    obj_done             ; ret), not a walk of 256 indices
olb_on:
        push  af                   ; RRO-FIX: A (obj_n) is obj_pass's i = n-1
        ld    hl,(P_ROOMOFF)
        ld    de,0xC000-11
        add   hl,de                ; HL = &m (SG-LIST's plane count)
        ld    a,(hl)
        inc   a
        jr    nz,olb_m
        inc   a                    ; 0xFF (no plane list): m = 0
olb_m:  dec   a
        ld    e,a
        ld    a,(obj_n)
        add   a,e
        ld    e,a
        ld    d,0                  ; DE = m + n (m <= n <= OBJMAX 35)
        or    a
        sbc   hl,de
        sbc   hl,de
        sbc   hl,de
        ld    (olb_hl+1),hl
        pop   af
        ret
 endif
; REFILL-BUDGET / CLOCK-REDRAW (2026-11-21), IN ROM (ROM first; the main
; block is full): the music reader runs only inside the refill / the track
; start, after gm_ctx_in (RMR2 0xA0 = cart bank 0 at 0x0000); rro_rect
; only inside rr_objredraw's staging state (the same).
; The player's storage: A = the byte at stream position HL - linear L =
; (IX+MS_BASE) + HL, cart page MUS_PAGE0 + (L >> 14) selected into the
; upper-ROM window (gm_ctx_in turned it on), read at 0xC000 + (L & 0x3FFF).
; Preserves BC, DE, HL, IX, IY.
mus_rd:
        ; GATE3-IRQ H12: no DE / BC pushes - the page bits wait in the
        ; ALTERNATE C (the game uses no alternate registers: checked
        ; 2026-11-20; anything that starts using them must save them here)
        push  hl
        ld    a,l
        add   a,(ix+MS_BASE)
        ld    l,a
        ld    a,h
        adc   a,(ix+MS_BASE+1)
        ld    h,a                 ; HL = L bits 0-15
        ld    a,(ix+MS_BASE+2)
        adc   a,0                 ; L bits 16-23
        add   a,a
        add   a,a
        exx
        ld    c,a                 ; C' = (L >> 16) << 2
        exx
        ld    a,h
        rlca
        rlca
        and   3                   ; L bits 14-15
        exx
        or    c                   ; L >> 14
        add   a,0x80 + MUS_PAGE0
        ld    b,0xDF              ; the ROM select port (0xDFxx)
        out   (c),a
        exx
        ld    a,h
        or    0xC0
        ld    h,a
        ld    a,(hl)
        pop   hl
        ret

; REFILL-BUDGET: mus_seek - HL = a stream position, IX = the stream: the
; page selected, the reader (HL' / C' / B') at it.  Preserves BC, HL;
; clobbers A, DE (and the alternate set).
mus_seek:
        ld    a,(ix+MS_BASE)
        add   a,l
        ld    e,a
        ld    a,(ix+MS_BASE+1)
        adc   a,h
        ld    d,a                 ; DE = L bits 0-15
        ld    a,(ix+MS_BASE+2)
        adc   a,0                 ; L bits 16-23
        add   a,a
        add   a,a
        exx
        ld    c,a                 ; C' = (L >> 16) << 2
        exx
        ld    a,d
        rlca
        rlca
        and   3                   ; L bits 14-15
        exx
        or    c
        add   a,0x80 + MUS_PAGE0
        ld    c,a                 ; C' = the page select value
        ld    b,0xDF
        out   (c),c
        exx
        ld    a,d
        or    0xC0
        ld    d,a                 ; DE = the window address
        push  de
        exx
        pop   hl                  ; HL' = the reader
        exx
        ret
; MUS_NEXT's page step (called in the alternate set): the next page at
; 0xC000.
mus_wrap:
        inc   c
        out   (c),c
        ld    h,0xC0
        ret
; HOLD-UNROLL (2026-12-14): aymus.inc's mus_tick (MUS_TICK_EXT), its walk
; over the four stream blocks unrolled - per stream in order (IX = its
; block): HOLD > 0 counts down, HOLD 0 tail-jumps to ms_tick (ms_tick reads
; no other register of the walk's; its return is the stream's).  One 300
; Hz frame; clobbers AF, BC, DE, HL, IX, IY.  Page 0: mapped whenever the
; player runs (the refill / the track start, after gm_ctx_in), as mus_seek.
; (36 bytes: the e2e cart's page 0 has no room for a fixed-address unroll.)
mus_tick:
        ld    ix,MUS_ST
        call  mu_one
        ld    ix,MUS_ST + MS_SIZE
        call  mu_one
        ld    ix,MUS_ST + 2 * MS_SIZE
        call  mu_one
        ld    ix,MUS_ST + 3 * MS_SIZE
mu_one:
        ld    a,(ix+MS_HOLD)
        or    a
        jp    z,ms_tick            ; HOLD 0: a token (ms_tick returns for it)
        dec   (ix+MS_HOLD)
        ret

; one rectangle (DIRTY_*): clamped to the band, the background then the
; objects.  Empty: nothing.
rro_rect:
        call  rb_full              ; the bounds to clamp to
        ld    a,(DIRTY_X1)
        ld    hl,RB_X1
        cp    (hl)
        jr    c,rro_x1
        ld    a,(hl)
rro_x1:
        ld    (hl),a               ; X1 = min(DIRTY_X1, the band's width)
        ld    a,(DIRTY_Y1)
        cp    16
        jr    c,rro_y1
        ld    a,16
rro_y1:
        ld    (RB_Y1),a
        ld    a,(DIRTY_X0)         ; X0 = max(DIRTY_X0, the camera's left)
        ld    hl,RB_X0
        cp    (hl)
        jr    c,rro_x0
        ld    (hl),a
rro_x0:
        ld    a,(hl)
        ld    hl,RB_X1
        cp    (hl)
        ret   nc                   ; empty: nothing to draw
        ld    a,(DIRTY_Y0)
        ld    (RB_Y0),a
        ld    hl,RB_Y1
        cp    (hl)
        ret   nc
        ld    l,a                  ; RB_ROW0 = 80 * Y0 (SCROLL-ROOMS 2a: the
        ld    h,0                  ; band's own block, row 0 at its start)
        ld    d,h
        ld    e,l
        add   hl,hl
        add   hl,hl
        add   hl,de                ; 5 * Y0
        add   hl,hl
        add   hl,hl
        add   hl,hl
        add   hl,hl                ; 80 * Y0
        ld    (RB_ROW0),hl
 ifdef  PLAYABLE
        ld    a,(BB_COVER)         ; INTRO-SYNC H4: an opaque object covers
        or    a                    ; the whole frozen window - no background
        call  z,render_band
 else
        call  render_band
 endif
        jp    obj_pass

 ifdef  PLAYABLE
; INV-ONEWALK (2026-12-13, IN ROM: SD_CODE / SD_DATA are full): the pass
; tail's inventory image (RD_IMGI: VAR_EGO, the ego's item count, boxes
; 1-4) in ONE find_inventory walk of INVTAB - was ivo_count's full walk
; plus four ivo_find walks (box k = the (k + INVOFF)-th owned item), 5.6
; ms a lobby pass (BANDS-MAP).  Box 1 is a find_inventory call; each next
; box resumes the same walk past the match (fi_idx + 1 into fi_n1, its
; own count-and-step); after box 4 the walk goes on with idx 0 (never a
; match) to the end; a box not found is the end already.  The count is
; fi_n - 1, as ivo_count's.  From rd_inventory between b0_in / b0_out:
; everything read is outside 0x0000-0x3FFF (INVTAB / INVOFF /
; find_inventory in bank 5, OBJTAB / VARS / RD_IMGI in main RAM).
ivo_walk:
        ld    hl,RD_DIRTY          ; INV-GEN: this walk takes the inputs'
        res   3,(hl)               ; mark (bit 3)
        ld    hl,RD_IMGI+2
        ld    b,8
ivw_z:  ld    (hl),0              ; the boxes: 0 until found
        inc   hl
        djnz  ivw_z
        ld    a,1
        ld    (fi_n),a            ; the empty list returns before setting it
        ld    a,(VARS)
        ld    (RD_IMGI),a         ; VAR_EGO (the image's first byte)
        ld    c,a                 ; the owner (find_inventory reads C only)
        ld    a,(INVOFF)
        inc   a
        ld    e,a                 ; box 1: the (INVOFF + 1)-th owned item
        call  find_inventory
        ld    de,RD_IMGI+2
        ld    b,4
ivw_box:
        ld    a,h
        or    l
        jr    z,ivw_cnt           ; not found: the walk is at the end
        ex    de,hl
        ld    (hl),e
        inc   hl
        ld    (hl),d
        inc   hl
        ex    de,hl               ; DE = the next box
        ld    hl,fi_idx
        dec   b
        jr    z,ivw_last
        inc   (hl)                ; the next owned item
        push  bc
        push  de
        call  fi_n1               ; the walk resumed past this match
        pop   de
        pop   bc
        jr    ivw_box
ivw_last:
        ld    (hl),0              ; idx 0: to the end, counting
        call  fi_n1
ivw_cnt:
        ld    a,(fi_n)
        dec   a
        ld    (RD_IMGI+1),a       ; the ego's item count
        ret
 endif

; SCROLL-ROOMS 2c (in ROM: the decode runs with cart bank 0 mapped): BC =
; a room map's size = its width in cells (WIDE) x 16 rows.  A clobbered.
map_len:
        ld    a,(WIDE)
        ld    c,a
        ld    b,0
        sla   c
        rl    b
        sla   c
        rl    b
        sla   c
        rl    b
        sla   c
        rl    b
        ret

; (obj_clip, GFX-GLITCH step 2b's per-cell window test, went with
; DARK-B-GLITCH-2 H5: obj_strip walks only the window's columns - PERF-STRIP
; - and, in them, only its cell rows, so no cell it reaches lies outside.)

 endif
 if     RENDER_EN
; --- render-only data: the harness layout ships label placeholders so the
; room directory's defw entries resolve; the content is never read there.
pal_room:
        incbin "build/pal_room.bin"
pal_iface:
        incbin "build/pal_iface.bin"
zakmap:
        defb 0x00, 0x0F, 0x04, 0x03, 0x05, 0x02, 0x01, 0x0E
        defb 0x0C, 0x06, 0x0D, 0x08, 0x07, 0x0A, 0x09, 0x07
pen_for:
        incbin "build/pen_for.bin"   ; EGA index -> ASIC palette entry
ltab:
        incbin "build/ltab.bin"      ; left pixel of a mode-0 byte
rtab:
        incbin "build/rtab.bin"      ; right pixel of a mode-0 byte
; --- the keyboard/joystick action map (Stage G): 10 rows x 8 columns.  0 =
; unmapped, 1-4 = cursor up/right/down/left, 5 = left click (key A / joy1 B1),
; 6 = right click (key S / joy1 B2), 7 = menu (key P), else the key's code.
KMAP:
        defb 1,2,3,9,6,0,13,46      ; row 0: UP RIGHT DOWN f9 f6 - Ret .
        defb 4,0,7,8,5,0,0,0        ; row 1: LEFT - f7 f8 f5 - - -
        defb 8,91,13,93,0,0,92,0    ; row 2: Del [ Ret ] - - \ -
        defb 94,45,64,7,59,58,47,46 ; row 3: ^ - @ P(menu) ; : / .
        defb 48,57,111,105,108,107,109,44   ; row 4: 0 9 o i l k m ,
        defb 56,55,117,121,104,106,110,32   ; row 5: 8 7 u y h j n space
        defb 54,53,114,116,103,102,98,118   ; row 6: 6 5 r t g f b v
        defb 52,51,101,119,6,100,99,120     ; row 7: 4 3 e w S(rclick) d c x
        defb 49,50,27,113,9,5,0,122         ; row 8: 1 2 Esc q Tab A(lclick) - z
        defb 1,3,4,2,5,6,0,8       ; row 9: joy U D L R B1 B2 - Del
; PAGE0-SPACE (2026-12-19): band_dlg (room 46's dialogue band, 1,280 B)
; is in the art bank too (tools/mkbank1.py: band_dlg_46)
; PAGE0-ROOM (2026-11-24): in the art bank (cart page 5) at this offset
; (tools/mkbank1.py BAND_VERBS_B5) - 4,480 B of page 0 freed.  Every
; rendering build since CART-COMPRESS (2026-11-26: page 0 needs the room
; unpacker; the other builds were the PLAYABLE ones' layout minus this).
band_verbs      equ   0x2C00
; FONT-OUT (2026-12-22): font8 (the game's 8x8 font, 96 glyphs, draw_text)
; is in the art bank too (tools/mkbank1.py: font8 / FONT_PAGE, rooms_art.inc)
 if     RENDER_EN
; CART-COMPRESS (2026-11-26; HYPOTHESES CART-COMPRESS): the room load.  HL =
; the room's packed resource in the window (ROOM_OFF), DE = RES (bank 4 at
; 0x4000, writable).  Unpacks it (src/unzxp.inc) - the in-place parts
; (OBCDs, ENCD, EXCD, boxes) zeroed in the stream - then copies those parts
; in from their raw copies in the window: the copy list after the stream,
; [count][RES address(2) len(2) window(2)] x count (tools/mkbank1.py
; room_chunk; RES = 0x4000 there).  RES = the resource byte for byte.
; Destroys AF BC DE HL.  (Page 0 is full in the non-PLAYABLE builds: keep
; this small.)
        assert RES == 0x4000        ; tools/mkbank1.py room_chunk's RES
room_unpack:
        call  unzxp               ; HL = the copy list
        ld    b,(hl)
        inc   hl
ru_cp:
        push  bc
        ld    e,(hl)
        inc   hl
        ld    d,(hl)              ; DE = the part's RES address
        inc   hl
        ld    c,(hl)
        inc   hl
        ld    b,(hl)              ; BC = its length
        inc   hl
        push  hl
        ld    a,(hl)
        inc   hl
        ld    h,(hl)
        ld    l,a                 ; HL = its window address
        ldir
        pop   hl
        inc   hl
        inc   hl
        pop   bc
        djnz  ru_cp
        ld    a,0xFF              ; PERF-DEC: a new RES - OBJ_TMP's decoded
        ld    (OC_SA),a           ; images are stale (both slots empty;
        ld    (OC_SB),a           ; the staging state maps bank 4 here)
        ld    hl,OBJ_TMP
        ld    (OC_EA),hl
        ld    hl,OC_TOP
        ld    (OC_BB),hl
        ret
        include "unzxp.inc"
; RB-FAST (SPEED-PLAN, 2026-11-26): one room-band cell's 8 pixel rows - two
; screen bytes a row (every room is wide: WIDE = its width in cells), each
; the room band's mode-0 byte for one nibble of the character row: FL[pen of
; its high selector] | FR[pen of its low selector] - through a 16-entry
; nibble table RBT, built from FL / FR and rebuilt only when the cell
; colour's pens (FL+3 / FR+3) differ from the last build (render_band's
; entry clears RBT_V: pen_lut sets the room's pens before it).  The old
; row loop recomputed both bytes from FL / FR for every row (~370 T-states a
; row; now ~130).  In: CHPTR = the cell's char rows, SPTR = its first screen
; byte (row + 0x800 each).  Keeps BC, DE.  Cart page 0: mapped at 0x0000
; whenever render_band runs (the room load's staging state, rro_rect).
        assert (RBT & 0x0F) == 0 && (FL >> 8) == (FR >> 8) && (RBT >> 8) == (FL >> 8)
rbf_cell:
        push  bc
        push  de
        ld    a,(RBT_V)
        or    a
        jr    z,rbf_build
        ld    hl,RBT_K
        ld    a,(FL+3)
        cp    (hl)
        jr    nz,rbf_build
        inc   l
        ld    a,(FR+3)
        cp    (hl)
        jr    z,rbf_go
rbf_build:
        ld    a,1
        ld    (RBT_V),a
        ld    a,(FL+3)
        ld    (RBT_K),a
        ld    a,(FR+3)
        ld    (RBT_K+1),a
        ld    de,RBT
        ld    c,0                 ; the nibble
rbf_bl:
        ld    a,c
        rrca
        rrca
        and   3
        or    FL & 0xFF
        ld    l,a
        ld    h,FL >> 8
        ld    b,(hl)              ; FL[pen of the high selector]
        ld    a,c
        and   3
        or    FR & 0xFF
        ld    l,a
        ld    a,(hl)              ; FR[pen of the low selector]
        or    b
        ld    (de),a
        inc   e
        inc   c
        bit   4,c
        jr    z,rbf_bl
rbf_go:
        ld    hl,(CHPTR)
        ld    de,(SPTR)
        ld    b,RBT >> 8
        dup   8
        ld    a,(hl)              ; the row: its low nibble -> the second byte
        and   0x0F
        or    RBT & 0xFF
        ld    c,a
        ld    a,(bc)
        inc   e
        ld    (de),a
        ld    a,(hl)              ; its high nibble -> the first byte
        rrca
        rrca
        rrca
        rrca
        and   0x0F
        or    RBT & 0xFF
        ld    c,a
        ld    a,(bc)
        dec   e
        ld    (de),a
        inc   hl
        ld    a,d                 ; the next pixel row: +0x800
        add   a,8
        ld    d,a
        edup
        pop   de
        pop   bc
        ret
rbf_end:                          ; ([rerender]: the page-0 helpers end here)
 ifdef  PLAYABLE
        include "dsksave.inc"     ; DISK-SAVE: the disk drive's save (page 0)
 endif
 endif
 ifdef  PLAYABLE
        include "build/buildid.inc"
        include "pgxsave.inc"      ; PICOGX-SAVE: the module (runs from IBUF)
 ifdef  SPEEDMETER
; SPEEDMETER (SOUND-SLOW, 2026-11-25; a test build only: SJFLAGS=-DSPEEDMETER):
; every 8 passes, the mean milliseconds a pass over them - frames counted by
; SPR_FRM (the bottom-border interrupt, 1/50 s) x 20 / 8 - drawn as "nnnms"
; on text row 24 (below the inventory), columns 0-4.  An 8-pass span over
; 255 frames (renders) wraps: that sample is wrong once.  Runs from cart
; page 0 (the main loop's b0_in / b0_out around the call); draw_text is
; bank 5 code: config 5 and the ASIC hidden here by hand, keeping cart
; bank 0 at 0x0000 (ibank_in would map the room's cart bank under us).
; RAM: SM_N, SM_F0 (0xA80D / 0xA80E, rule (a)): nothing in the game uses
; them - konCePCja, the owner's path from pass 152 to 3301 (rooms 1, 2, 16,
; 3, 0, 145 and their renders): 0x5A poked there stayed.  The boot's first
; render decompresses through them (written at power-on only): the first
; sample after boot may be wrong.
SM_N            equ   0xA80D
SM_F0           equ   0xA80E
sm_pass:
        ld    hl,SM_N
        inc   (hl)
        ld    a,(hl)
        cp    8
        ret   c
        ld    (hl),0
        ld    a,(SPR_FRM)
        ld    hl,SM_F0
        ld    c,(hl)
        ld    (hl),a
        sub   c                   ; A = frames in the 8 passes
        ld    l,a
        ld    h,0
        ld    d,h
        ld    e,l
        add   hl,hl
        add   hl,hl
        add   hl,de               ; x 5
        srl   h
        rr    l                   ; / 2 = ms a pass (0..637)
        push  ix
        ex    de,hl
        ld    hl,-6
        add   hl,sp
        ld    sp,hl               ; a 6-byte string on the stack (block 2)
        push  hl
        pop   ix
        ex    de,hl
        ld    de,100
        call  sm_dig
        ld    (ix+0),a
        ld    de,10
        call  sm_dig
        ld    (ix+1),a
        ld    a,l
        add   a,'0'
        ld    (ix+2),a
        ld    (ix+3),'m'
        ld    (ix+4),'s'
        ld    (ix+5),0
        ld    a,0xC5              ; bank 5 at 0x4000 (as ibank_in)
        ld    (CFG_LIVE),a
        ld    bc,GA_PORT
        out   (c),a
        ld    a,(RMR2_LIVE)       ; cart bank 0 (b0_in), the ASIC hidden
        push  af
        and   0xE7
        call  rm_set
        push  ix
        pop   hl
        ld    de,0x1800           ; row 24, column 0
        ld    c,1
        call  draw_text
        pop   af
        call  rm_set              ; the ASIC as it was
        ld    a,0xC0              ; config 0 (as ibank_out)
        ld    (CFG_LIVE),a
        ld    bc,GA_PORT
        out   (c),a
        ld    hl,6
        add   hl,sp
        ld    sp,hl
        pop   ix
        ret
sm_dig:                           ; HL / DE -> A = '0' + quotient, HL = rest
        ld    a,'0' - 1
smd_l:  inc   a
        or    a
        sbc   hl,de
        jr    nc,smd_l
        add   hl,de
        ret
 endif
        include "p0ops.inc"        ; P0-GATE: opcodes handled in cart page 0
 endif
; PERF-RECLIP (2026-12-08; every RENDER_EN build - the actor core is in
; the non-PLAYABLE carts too): a camera re-clip's newly hidden columns zeroed
; in place in sprite RAM (src/actor_clip.inc ac_reclip; HW-58: the GX4000
; reads and keeps sprite RAM).  Called from block 1 between b0_in / b0_out
; (cart page 0 here, the ASIC page hidden): HL = the first tile's sprite
; RAM address + the span's first column, C = its width (1-16), E = the
; tiles (consecutive channels).  Runs here, outside 0x4000-0x7FFF, so it
; can switch the ASIC page in over block 1 and out again.  Clobbers AF,
; BC, D, E, HL.
p0_sprz:
        ld    a,(RMR2_LIVE)
        or    0x18                  ; the ASIC page in (cart page 0 kept)
        call  rm_set
p0sz_t: ld    d,16                  ; a tile: 16 rows of the span
p0sz_r: ld    b,c
        xor   a
p0sz_b: ld    (hl),a
        inc   l
        djnz  p0sz_b
        ld    a,l                   ; the next row: +16 - width
        add   a,16
        sub   c
        ld    l,a
        dec   d
        jr    nz,p0sz_r
        inc   h                     ; the next tile (L back at the span)
        dec   e
        jr    nz,p0sz_t
        ld    a,(RMR2_LIVE)
        and   0xE7                  ; the ASIC page out
        jp    rm_set
; PERF-TILE H2 / H3 (2026-12-09; H3: 16 x LDI a pass, 38 bytes): the actor tiles' 256-byte copy (ACT_PIC ->
; ACT_TILE in block 1, ACT_TILE -> sprite RAM in b2_spr_copy), unrolled -
; ~4,637 T against LDIR's ~5,391.  It runs from the cart page at 0x0000,
; which then is the current SCRIPT page (RMR2_BASE = 0xB8 | 1/2/3/6/7):
; tools/extract_bank5.py writes these bytes at SP_COPY into every script
; page's IM1 head (0x00-0x37 free there).  HL -> DE, 256 bytes; A, BC changed.
SP_COPY         equ   0x0010
sp_copy_src:
        disp  SP_COPY
sp_copy:
        ld    a,16
spc_l:  ldi
        ldi
        ldi
        ldi
        ldi
        ldi
        ldi
        ldi
        ldi
        ldi
        ldi
        ldi
        ldi
        ldi
        ldi
        ldi
        dec   a
        jr    nz,spc_l
        ret
        ent
sp_copy_len     equ   $ - sp_copy_src
        assert SP_COPY + sp_copy_len <= 0x38
; (VERB-PICK, 2026-11-21: the fixed verb_tab and its names are gone - the
; verbs' names come from script 19's own verbOps, copied into VNAMES)
 else
pal_room:       defb 0
pal_iface:      defb 0
zakmap:         defb 0x00, 0x0F, 0x04, 0x03, 0x05, 0x02, 0x01, 0x0E
                defb 0x0C, 0x06, 0x0D, 0x08, 0x07, 0x0A, 0x09, 0x07
pen_for:        defb 0
ltab:           defb 0
rtab:           defb 0
band_dlg:       defb 0
band_verbs:     defb 0
 endif

BLK8:   defw 0x0000, 0x0800, 0x1000, 0x1800, 0x2000, 0x2800, 0x3000, 0x3800
ROW80:  defw 0, 80, 160, 240, 320, 400, 480, 560
        defw 640, 720, 800, 880, 960, 1040, 1120, 1200
        defw 1280, 1360, 1440, 1520, 1600, 1680, 1760, 1840
        defw 1920, 2000, 2080, 2160, 2240, 2320, 2400, 2480
        defw 640, 720, 800, 880, 960, 1040, 1120, 1200
        defw 1280, 1360, 1440, 1520

; --- per-room directory (tools/mkbank1.py): room -> slot, and per-slot the
; cart offset/length of the resource plus the per-room render tables.
; Room 46 is slot 0 and reads the legacy unsuffixed artifacts above; every
; additional room carries its own suffixed set through this include.
        include "build/rooms_art.inc"

; ============================================================== the renderer
; src/room_render.asm's verified main, made callable: h_loadroom calls it when
; script 1 loads room 46, it decodes the staged resource and renders the room
; band, then arms the three-band raster split and returns to the scheduler.
; Interrupts are held off for the whole sequence: the staging states hide the
; cartridge window the 0x0038 vector lives in.
; The harness layout (RENDER_EN=0) compiles none of it - the intro replay
; runs video-less and the 7K of code+data would overflow the bank.
 if     RENDER_EN
; MAIN-SPACE (2026-11-20): the boot's first part runs in place here, in ROM
; bank 0 (main calls it while bank 0 is still mapped at 0x0000) - nothing
; of it needs RAM.
boot_rom_init:
 if     RENDER_EN
        ; the RMR2 bookkeeping (FULLCART-SCRIPT-STORAGE gate 1): the normal
        ; mapping is CART BANK 1 + ASIC visible (0xB9) - bank 1 carries the
        ; IM1 vector stub; bank-0 data readers page bank 0 in (b0_in).  The
        ; boot still runs on bank 0 (0xB8) until its first base restore.
        ld    a,0xB8
        ld    (RMR2_LIVE),a
        ld    a,0xB9
        ld    (RMR2_BASE),a
        ld    a,1                 ; GATE B step 4: script page 1 is the one
        ld    (SPAGE_CUR),a       ; RMR2_BASE maps; no slot has a page yet
        ld    hl,SPAGE_TAB
        ld    b,NUM_SLOTS
spt_clr:
        ld    (hl),0
        inc   hl
        djnz  spt_clr
        xor   a
        ld    (B0_CNT),a
        ld    hl,0
        ld    (CURSLOT),hl        ; POWERON-CURSLOT: no slot yet (power-on RAM)
        ld    (SCHED_I),hl        ; the input schedule starts at its head
        ld    (TIMEACC),hl        ; PASS-PACING: no time yet, and no pacing
        ld    (DCSR_SH),a         ; IRQ-DISPATCH: no DMA channel enabled
        ld    (DCSR_LAST),a
        ld    (DMA_IRQ_N),hl
        ld    (DMA_VARS+3),a      ; MUSIC-DMA: aymusdma's DMA_MODE = 0
        ld    (NEXT_HALF),a
        ld    (BLOOPS),hl
        ld    (GM_TBBLK),hl       ; the table's base: offset 0
        ld    (GM_TBBLK+2),a
        ld    a,0xFF
        ld    (GM_TRACK),a        ; no track
        ld    a,MRER_M0
        ld    (MRER_LIVE),a
        ld    a,0x80              ; GATE B: the window shows cart page 0
        ld    (UROM_LIVE),a       ; until a room selects its own
        ld    a,0xC0
        ld    (CFG_LIVE),a
        ld    a,16
        ld    (GM_POLLCNT),a
        ld    a,0xA0
        ld    (GM_RRMR2),a
        ld    a,0xC4
        ld    (GM_RCFG),a
        ld    a,7
        ld    (RD_DIRTY),a        ; REDRAW-ON-CHANGE: draw all three first
        xor   a
        ld    (RR_BLANK),a        ; PLAY-GLITCH
        xor   a
        ld    (GM_ARM),a          ; GATE3-IRQ: no arm pending
        ld    (DMAT_ARM),a
        ld    (GM_SKIP),a         ; NO-DMA-INT
        ld    (PACE_ON),a         ; until the split interrupt runs (A = 0)
        ld    (SF_SYNC),a         ; SPLIT-SYNC (power-on RAM is random)
        ld    (REFILL_REST),a     ; REFILL-BUDGET (A = 0)
        ld    (CAM_X),a           ; SCROLL-ROOMS 2c: the camera at the left
 ifdef  PLAYABLE
        ld    (BB_COVER),a        ; INTRO-SYNC H4 (power-on RAM is random)
 endif
        ld    (CAM_W),a           ; SCROLL-ROOMS 3: no room yet, normal mode
        ld    (CAM_MODE),a
        ld    (CAM_MTA),a
        ld    (CAM_CUR),a
        ld    (USTATE),a          ; USERSTATE: the interface off (the engine's
        ld    (CUT_UST),a         ; _userState starts 0)
        ld    a,7                 ; USERSTATE-COST: the bands may hold text
        ld    (RD_SHOWN),a
        xor   a
 endif
        ld    hl,VARS
        ld    de,VARS+1
        ld    bc,511
        ld    (hl),0
        ldir
        ld    hl,SLOTS            ; slot records (80 x 4) and the delay
        ld    de,SLOTS+1          ; countdowns (80 x 4) are contiguous:
        ld    bc,639              ; zero both in one sweep
        ld    (hl),0
        ldir
        ld    hl,obj_init         ; OBJ-775: the object owner/state table
        ld    de,OBJTAB           ; from ROM (00.LFL's 775 packed bytes -
        ld    bc,OBJ_N            ; the boot state's tags 3/4 are the same
        ldir                      ; values for ids < 256, mkobjinit.py)
        ld    hl,COSTUMES
        ld    de,COSTUMES+1
        ld    bc,31
        ld    (hl),0
        ldir
        call  apply_boot_state      ; the engine's real initial state, dumped
                                    ; from the reference engine at script 1's
                                    ; start (tools/mkbootstate.py) - replaces
                                    ; the old hand-tuned pokes
        ret
        include "bootstate.inc"
 endif

 if     RENDER_EN
render_src:

        disp  RENDER

render_room:
rr_enter:                            ; ([pace]'s marker)
        push  ix                     ; the caller's script pc lives in IX
                                     ; NO-DMA-INT (2026-11-21): interrupts stay
                                     ; ON - the splits and the music's refill
                                     ; (at_verbs) run on; every bank switch
                                     ; below goes through rm_set / cfg_set so
                                     ; the handler restores the render's map
        call  pick_room              ; RENDSLOT -> the five per-room pointers
        ; PLAY-GLITCH (2026-11-21): the room band black while it is drawn -
        ; at_room writes black inks 0-3 (RR_BLANK), and inks 4-15 go black
        ; here (the ASIC page via bank 0's mapping); the tail restores both
        ld    a,1
        ld    (RR_BLANK),a
        call  b0_in
        ld    a,(RMR2_LIVE)          ; BUS H8: the ASIC page visible for the
        or    0x18                   ; sprite / ink writes below - b0_in keeps
        call  rm_set                 ; the visibility, and a render entered
                                     ; with bank 5 in (ASIC hidden) zeroed
                                     ; bank 5 (OBJDATA_PTR); b0_out restores
        call  act_hide               ; ACTOR-SYS: no actor on the black band
        ld    hl,ASIC_PAL+8
        ld    b,24
rrb_blk:
        ld    (hl),0
        inc   hl
        djnz  rrb_blk
        call  b0_out

; --- CRTC geometry: forty characters a line, two hundred lines
        ld    bc,0xBC00
        ld    a,0
        out   (c),a
        inc   b
        ld    a,63
        out   (c),a
        dec   b
        ld    a,1
        out   (c),a
        inc   b
        ld    a,40
        out   (c),a
        dec   b
        ld    a,2
        out   (c),a
        inc   b
        ld    a,46
        out   (c),a
        dec   b
        ld    a,3
        out   (c),a
        inc   b
        ld    a,0x8E
        out   (c),a
        dec   b
        ld    a,4
        out   (c),a
        inc   b
        ld    a,38
        out   (c),a
        dec   b
        ld    a,5
        out   (c),a
        inc   b
        xor   a
        out   (c),a
        dec   b
        ld    a,6
        out   (c),a
        inc   b
        ld    a,25
        out   (c),a
        dec   b
        ld    a,7
        out   (c),a
        inc   b
        ld    a,30
        out   (c),a
        dec   b
        ld    a,9
        out   (c),a
        inc   b
        ld    a,7
        out   (c),a
        dec   b
        ld    a,12
        out   (c),a
        inc   b
        ld    a,SCREEN>>10
        out   (c),a
        dec   b
        ld    a,13
        out   (c),a
        inc   b
        ld    a,SCREEN%256
        out   (c),a

        ld    a,0x04               ; stage: booting (STAGE only - BORDER-BLACK,
        ld    (STAGE),a            ; 2026-11-21: the border stays black, as in
        xor   a                    ; the original; it showed these bring-up
        ld    (ASIC_BORDER),a      ; stage colours at every room load)
        ld    (ASIC_BORDER+1),a
        ld    a,0x05
        ld    (STAGE),a            ; stage: CRTC done

; --- (the bring-up banking self-test lived here until 2026-11-20 -
;     RENDER-REENTRY: its loop state tb_bank_v / tb_out_v was never reset, so
;     every render after the first wrote ~4 KB from 0xBEE0 up through the
;     stack; it no longer stored anything either, and it paged banks 6/7.)

; --- cartridge bank 1 in: the raw room resource staged into bank 4. Copy
;     state: config 4 (bank 4 at 0x4000) + RMR2 0xA1 (cart bank 1 readable at
;     0x0000, ASIC hidden so writes hit RAM, not the registers).
        ld    a,0xC4
        call  cfg_set
        ld    a,0xA0                ; RMR2: cart bank 0 at 0x0000, ASIC hidden
        call  rm_set                ; (the copy writes RAM bank 4 at 0x4000)
        ld    a,(RES_BANK)          ; GATE B: the room's cart PAGE (16-31) in
        add   a,0x80                ; the upper-ROM window - UROM_LIVE first,
        ld    (UROM_LIVE),a         ; so a music read during the copy puts it
        ld    b,0xDF                ; back (gm_ctx_out); it stays the room's
        out   (c),a                 ; page while the room is current
        ld    hl,(P_ROOMOFF)
        ld    de,0xC000
        add   hl,de                 ; HL = the packed resource in the window
        ld    de,RES
        call  room_unpack          ; CART-COMPRESS: cart page 0 (mapped at
                                   ; 0x0000 here); RES = the resource.
                                   ; (NO-DMA-INT: no polls - the refill runs
                                   ; in at_verbs during the render)
        ld    a,(RES+4)            ; SCROLL-ROOMS 2c: the room's width in cells -
        ld    (WIDE),a             ; every room at two bytes per cell (full
        jr    rr_wd                ; detail), a 40-cell window from CAM_X
rr_nw:
rr_wd:
        ld    (WIDE),a
        ld    a,(ART_BANK)         ; RMR2: the room's ART bank at 0x0000 (the
        or    0xB8                 ; dialogue band), ASIC visible
        call  rm_set
        ld    a,0xC0               ; config 0: the display/work map
        call  cfg_set

; --- the two text bands, from ROM straight into screen RAM
        ld    hl,(P_DLG)
        ld    de,SCREEN
        ld    b,8
dlg_copy:
        push  bc
        ld    bc,160
        ldir
        pop   bc
        ld    a,e
        add   a,0x60               ; next block: +0x800 after this copy = +0x760
        ld    e,a
        ld    a,d
        adc   a,0x07
        ld    d,a
        djnz  dlg_copy
        ld    a,0xB8 + 5           ; the art bank (cart page 5): band_verbs
        call  rm_set

        ld    a,0x0D
        ld    (STAGE),a            ; stage: dialogue band copied
        ld    hl,band_verbs
        ld    de,SCREEN+0x5A0      ; block row 18 = 1440 = lines 144..199
        ld    b,8
verb_copy:
        push  bc
        ld    bc,560
        ldir
        pop   bc
        ld    a,e
        add   a,0xD0               ; +0x800 - 560 = +0x5D0
        ld    e,a
        ld    a,d
        adc   a,0x05
        ld    d,a
        djnz  verb_copy

; --- decode the charset layers: staging state (config 4 pages bank 4 in at
;     0x4000, RMR2 0xA0 keeps the ASIC out of the way); the destination
;     buffers live in block 2, identical in every configuration
        ld    a,0xC4               ; the staging state again
        call  cfg_set
        ld    a,0xA0                ; RMR2: ASIC hidden in the staging state
        call  rm_set
        ld    hl,(RES+0x0A)
        ld    de,RES
        add   hl,de
        ld    a,0x10
        ld    (STAGE),a            ; stage: resource copy verified by decode pass
        ld    de,CHARMAP
        ld    bc,2048
        call  decode_v1
        ld    a,0x12
        ld    (STAGE),a            ; stage: charMap decoded
        ld    hl,(RES+0x0C)
        ld    de,RES
        add   hl,de
        ld    de,PICMAP
        call  map_len              ; SCROLL-ROOMS 2c: width x 16 (was 1280)
        call  decode_v1
        ld    a,0x13
        ld    (STAGE),a            ; stage: picMap decoded
        ld    hl,(RES+0x0E)
        ld    de,RES
        add   hl,de
        ld    de,COLMAP
        call  map_len
        call  decode_v1
        ld    a,0x14
        ld    (STAGE),a            ; stage: colorMap decoded
        call  rr_mask              ; ACTOR-MASK: the depth mask (camera block)

; --- fixed pens for selectors 0-2 from the header's base colours
        ld    a,(RES+0x06)
        call  pen_lut
        ld    e,a
        ld    d,0
        ld    hl,ltab
        add   hl,de
        ld    a,(hl)
        ld    (FL+0),a
        ld    hl,rtab
        add   hl,de
        ld    a,(hl)
        ld    (FR+0),a
        ld    a,16                ; ROOM-COLOR-PENS: selector 1's pen =
        call  pen_hdr              ; pen_for[16] (the header colour's own pen)
        ld    e,a
        ld    d,0
        ld    hl,ltab
        add   hl,de
        ld    a,(hl)
        ld    (FL+1),a
        ld    hl,rtab
        add   hl,de
        ld    a,(hl)
        ld    (FR+1),a
        ld    a,17                ; ROOM-COLOR-PENS: selector 2's pen =
        call  pen_hdr              ; pen_for[17] (the header colour's own pen)
        ld    e,a
        ld    d,0
        ld    hl,ltab
        add   hl,de
        ld    a,(hl)
        ld    (FL+2),a
        ld    hl,rtab
        add   hl,de
        ld    a,(hl)
        ld    (FR+2),a
 ifdef  PLAYABLE
        xor   a                    ; RBT-ROOM: FL / FR 0-2 change only here -
        ld    (RBT_V),a            ; rbf_cell's table rebuilt once for them
 endif

; --- render the room band
        ld    a,0x16
        ld    (STAGE),a            ; stage: pens set up
        call  rb_full              ; GFX-GLITCH step 2b: the whole band
        call  render_band          ; staging state: screen writes hit block 3,
        call  obj_pass             ; the cart labels read via bank 0 either way
        xor   a                    ; GFX-GLITCH step 2: drawn with the final
        ld    (OBJ_REDRAW),a       ; states - no redraw pending
        ld    a,0x18
        ld    (STAGE),a            ; stage: render done
        ld    a,0xC0               ; display state: config 0 + the normal
        call  cfg_set              ; RMR2 mapping
        ld    a,(RMR2_BASE)
        call  rm_set

; --- start in the dialogue band's state: mode 1 with the four interface pens
        call  b0_in                ; the unlock sequence and pal_iface below
                                   ; are cart bank 0 data (FULLCART-SCRIPT-
                                   ; STORAGE: the normal mapping may not be)
        ld    hl,asic_unlock       ; re-unlock: something in the boot re-locks
        ld    d,15                 ; the ASIC (MAME re-locks after a partial
unlock2:                            ; key match in the CRTC select stream)
        ld    a,(hl)
        inc   hl
        ld    bc,0xBC00
        out   (c),a
        dec   d
        jr    nz,unlock2
        call  cursor_sprite        ; the crosshair as a hardware sprite (channel 0)
        ; LOGO-FLASH (2026-11-22): the band stays black here (RR_BLANK = 1,
        ; inks 4-15 black) - cam_pass, at the end of this pass, shows it
        ; (cam_unblank: the room's inks 4-15, then RR_BLANK = 0) once the
        ; scripts have set the camera, like the engine's end-of-pass draw
        ld    a,MRER_M1            ; mode 1, lower ROM on, the upper-ROM
        ld    (MRER_LIVE),a         ; window on (GATE B; nothing reads the screen)
        ld    bc,GA_PORT
        out   (c),a
        ld    hl,pal_iface
        ld    de,ASIC_PAL
        ld    bc,8
        ldir
        call  b0_out

        ld    a,7                  ; REDRAW-ON-CHANGE: the bands were copied
        ld    (RD_DIRTY),a
        ld    hl,0                 ; DIALOGUE: the band copy blanked the
        ld    (DLG_DS),hl          ; message - draw it again
        xor   a                    ; USERSTATE-COST: blank bands (nothing
        ld    (RD_SHOWN),a         ; to clear while the interface is off)
        ld    a,(PACE_ON)          ; NO-DMA-INT: the splits are armed once (the
        or    a                    ; first render); later renders run with them
        jr    nz,rr_armed          ; running - re-arming mid-frame would skip one
        di
        xor   a
        ld    (SPLIT_STATE),a
        ld    a,PRI_ROOM           ; first interrupt: the room boundary (SPLIT-FIX)
        ld    (ASIC_PRI),a
rr_armed:
        ld    a,1                  ; PASS-PACING: the frame clock runs from
        ld    (PACE_ON),a          ; here on (interrupts on at render_end)
        ld    a,1                  ; ACE-MUSIC H1 (2026-11-20): IVR bit 0 = 1 -
        ld    (ASIC_IVR),a         ; a DMA channel's DCSR status bit stays set
                                   ; until the dispatcher's DCSR write (with
                                   ; bit 0 = 0 the ASIC clears it at the
                                   ; acknowledge - real hardware / AceDL - and
                                   ; the handler never saw which channel; MAME
                                   ; does not clear it, so only MAME worked)
 ifdef  DMA_IRQ_TEST
        ld    a,1                  ; GATE3-IRQ H8: armed by the next at_room
        ld    (DMAT_ARM),a
 endif

        xor   a                    ; BORDER-BLACK: black (was the bring-up
        ld    (ASIC_BORDER),a      ; "armed" marker, cyan)
        ld    (ASIC_BORDER+1),a

        im    1
        ei
 ifdef  DRAW_TEST
        ; verb_render self-test: the boot cursor (160,100) = cell (20,12), above
        ; the verb rows 19-21, so no verb is hovered and the grid renders
        ; all-green - byte-identical to band_verbs.bin.  The hover highlight
        ; (cursor on a verb -> pen 3) was verified separately the same way.
        call  ibank_in            ; verb_render lives in bank 5 now
        call  verb_render
        call  ibank_out
 endif
rr_leave:                          ; render_room returns ([pace]'s marker)
 ifdef  PLAYABLE
        ld    hl,op_b1             ; SUN-DOOR: the ENCD's drawObject moves
        call  snd_b1               ; onto the re-staged records (bank 5 in after)
 endif
        pop   ix
        ret

; --- cursor crosshair: a hardware sprite (channel 0) at (MX, MY), sprite pen 1
; (white).  Runs once after the render with the ASIC unlocked + visible (RMR2
; 0xB8); the ASIC then draws the sprite every frame until it is disabled.
; Hidden when CURST == 0 (the engine's _cursor.state): the control byte is
; cleared, which disables the channel.
cursor_sprite:
        ; INPUT H1 (2026-11-21): the bitmap is drawn at every render, cursor
        ; on or off - cursor_sprite_pos (every pass) sets the enable from
        ; CURST, so a script turning the cursor on shows it at once (it used
        ; to wait for the next room change)
cs_on:
        ; 1. zero the 16x16 sprite RAM (channel 0 = ASIC_SPRRAM..+0xFF; the
        ;    ASIC's 0x4000 write keeps only the low nibble = one pixel)
        ld    hl,ASIC_SPRRAM
        ld    b,0                  ; 256 bytes
cs_zero:
        ld    (hl),0
        inc   hl
        djnz  cs_zero
        ; 2. CURSOR-SHAPE (owner, 2026-11-27): ScummVM's v1 / v2 crosshair -
        ;    four arrows aimed at a gap (cursor.cpp setBuiltinCursor; the
        ;    15 x 15 form - the DOS one is 23 x 21 and would take three of
        ;    the actors' sprite channels; owner: one sprite only).  At x-mag
        ;    2 a sprite pixel is a game pixel; the hotspot is (7, 7).
        ld    hl,cs_bits
        ld    de,ASIC_SPRRAM
        ld    c,15
cs_row: ld    a,(hl)
        inc   hl
        call  cs_8
        ld    a,(hl)
        inc   hl
        call  cs_8
        dec   c
        jr    nz,cs_row
        ld    a,0xFF              ; 3. the colour: cursor_sprite_pos sets it
        ld    (cs_col),a          ; (a step no colour has: written next pass)
        ; 5. position / enable: cursor_sprite_pos
        jp    cursor_sprite_pos
cs_8:   ld    b,8                 ; A's 8 bits (bit 7 first) -> 8 pixels
cs_b:   rlca
        jr    nc,cs_z
        ex    de,hl
        ld    (hl),1
        ex    de,hl
cs_z:   inc   de
        djnz  cs_b
        ret
        ; CURSOR-SHAPE: ScummVM's colour cycle (default_cursor_colors 15, 15,
        ; 7, 8: white, white, light grey, dark grey; a step every 2 passes,
        ; ~0.2 s) - here a step every 8 frames (0.16 s), written only when
        ; the step changes (owner)
cs_cycle:
        ld    a,(SPR_FRM)
        rrca
        rrca
        rrca
        and   3
        ld    hl,cs_col
        cp    (hl)
        ret   z
        ld    (hl),a
        add   a,a
        ld    e,a
        ld    d,0
        ld    hl,cs_cols
        add   hl,de
        ld    a,(hl)
        ld    (ASIC_SPRPAL),a      ; pen 1 low (red << 4 | blue)
        inc   hl
        ld    a,(hl)
        ld    (ASIC_SPRPAL+1),a    ; pen 1 high (green)
        ret
cs_col:         defb  0xFF         ; the step written last
cs_cols:        defb  0xFF, 0x0F, 0xFF, 0x0F, 0xAA, 0x0A, 0x55, 0x05
cs_bits:                          ; 15 rows x 16 columns, bit 15 = column 0
        defb  0x01, 0x00              ; .......#.......
        defb  0x01, 0x00              ; .......#.......
        defb  0x05, 0x40              ; .....#.#.#.....
        defb  0x03, 0x80              ; ......###......
        defb  0x01, 0x00              ; .......#.......
        defb  0x20, 0x08              ; ..#.........#..
        defb  0x10, 0x10              ; ...#.......#...
        defb  0xF8, 0x3E              ; #####.....#####
        defb  0x10, 0x10              ; ...#.......#...
        defb  0x20, 0x08              ; ..#.........#..
        defb  0x01, 0x00              ; .......#.......
        defb  0x03, 0x80              ; ......###......
        defb  0x05, 0x40              ; .....#.#.#.....
        defb  0x01, 0x00              ; .......#.......
        defb  0x01, 0x00              ; .......#.......

; ------------------------------------------------------------------ decode
; V1 RLE (ScummVM decodeV1Gfx): four common colour bytes, then a control byte:
;   bit 7 set    -> colour = common[(b>>5)&3], run = (b&0x1F)+1
;   bit 6 set    -> colour = next byte,           run = (b&0x3F)+1
;   otherwise    -> run+1 literal bytes
; In: HL = source, DE = destination, BC = output size.
decode_v1:
        ld    (DV_SRC),hl
        ld    (DV_DST),de
        ld    (DV_REM),bc
        ld    hl,(DV_SRC)
        ld    de,COMMON
        ld    bc,4
        ldir
        ld    (DV_SRC),hl
dv_loop:
        ld    hl,(DV_REM)
        ld    a,h
        or    l
        ret   z
        ld    hl,(DV_SRC)
        ld    a,(hl)
        inc   hl
        ld    (DV_SRC),hl
        bit   7,a
        jr    nz,dv_common
        bit   6,a
        jr    nz,dv_colour
        ld    c,a                  ; literal: count = a+1
        inc   c
        ld    b,0
        ld    hl,(DV_REM)          ; clamp: a run straddling the size
        ld    a,h                  ; boundary must truncate (ScummVM
        or    a                    ; decodes exactly size bytes)
        jr    nz,dv_litok
        ld    a,l
        cp    c
        jr    nc,dv_litok
        ld    c,l
        ld    b,0
dv_litok:
        push  bc
        ld    hl,(DV_SRC)
        ld    de,(DV_DST)
        ldir
        pop   bc
        ld    (DV_SRC),hl
        ld    (DV_DST),de
        ld    hl,(DV_REM)
        or    a
        sbc   hl,bc
        ld    (DV_REM),hl
        jr    dv_loop
dv_common:
        ld    (DV_CTL),a
        and   0x60
        srl   a
        srl   a
        srl   a
        srl   a
        srl   a
        ld    e,a
        ld    d,0
        ld    hl,COMMON
        add   hl,de
        ld    b,(hl)               ; colour
        ld    a,(DV_CTL)
        and   0x1F
        inc   a
        ld    (DV_CNT),a
        ld    c,a
        ld    hl,(DV_REM)          ; clamp run to REM (see literal note)
        ld    a,h
        or    a
        jr    nz,dv_cok
        ld    a,l
        cp    c
        jr    nc,dv_cok
        ld    c,l
        ld    (DV_CNT),a
dv_cok:
        ld    hl,(DV_DST)
dv_fillc:
        ld    (hl),b
        inc   hl
        dec   c
        jr    nz,dv_fillc
        ld    (DV_DST),hl
        ld    hl,(DV_REM)
        ld    a,(DV_CNT)
        ld    c,a
        ld    a,l
        sub   c
        ld    l,a
        ld    a,h
        sbc   a,0
        ld    h,a
        ld    (DV_REM),hl
        jp    dv_loop
dv_colour:
        ld    (DV_CTL),a
        and   0x3F
        inc   a
        ld    (DV_CNT),a
        ld    c,a
        ld    hl,(DV_REM)          ; clamp run to REM (see literal note)
        ld    a,h
        or    a
        jr    nz,dv_k2
        ld    a,l
        cp    c
        jr    nc,dv_k2
        ld    c,l
        ld    (DV_CNT),a
dv_k2:
        ld    hl,(DV_SRC)
        ld    a,(hl)               ; colour from the next byte
        inc   hl
        ld    (DV_SRC),hl
        ld    b,a
        ld    hl,(DV_DST)
dv_fillc2:
        ld    (hl),b
        inc   hl
        dec   c
        jr    nz,dv_fillc2
        ld    (DV_DST),hl
        ld    hl,(DV_REM)
        ld    a,(DV_CNT)
        ld    c,a
        ld    a,l
        sub   c
        ld    l,a
        ld    a,h
        sbc   a,0
        ld    h,a
        ld    (DV_REM),hl
        jp    dv_loop

; EGA index in A -> palette entry in A (clobbers HL, DE)
pen_lut:
        ld    e,a
        ld    d,0
        ld    hl,zakmap            ; the engine maps every palette index
        add   hl,de                ; through the Zak EGA table before pens
        ld    a,(hl)
        ld    e,a
        ld    d,0
        ld    hl,(P_PENFOR)
        add   hl,de
        call  pf_rd           
        ret

; ROOM-COLOR-PENS (2026-11-27): A = 16 / 17 -> A = pen_for[A], the pen of
; selector 1 / 2 (tools/make_split.py: the header colour's pen, its own
; when that EGA colour is drawn elsewhere too - roomOps colour re-inks it)
pen_hdr:
        ld    e,a
        ld    d,0
        ld    hl,(P_PENFOR)
        add   hl,de
        jp    pf_rd

; RENDSLOT -> P_ROOMOFF/P_ROOMLEN/P_DLG/P_PENFOR/P_PAL.  The record is 11
; bytes (5 words + the entry-script bundle id); the pointer words copy in
; record order, so one ldir fills all five.
pick_room:
        ld    a,(RENDSLOT)
        ld    e,a
        ld    d,0
        ld    hl,0
        add   hl,de               ; *1
        add   hl,hl               ; *2
        add   hl,de               ; *3
        add   hl,hl               ; *6
        add   hl,hl               ; *12
        or    a                   ; carry clear for the subtract
        sbc   hl,de               ; *11
        ld    de,roomrec
        add   hl,de
        ld    de,P_ROOMOFF
        ld    bc,10
        ldir
        ld    a,(RENDSLOT)        ; ART_BANK = roomart[slot]: where the
        ld    e,a                 ; three pointers above point (ROOM-ART-
        ld    d,0                 ; BANK, 2026-11-20)
        ld    hl,roomart
        add   hl,de
        ld    a,(hl)
        ld    (ART_BANK),a
        ld    hl,roomresb         ; RES_BANK = roomresb[slot] (ROOM-RES-BANK)
        add   hl,de
        ld    a,(hl)
        ld    (RES_BANK),a
        ret

; pf_rd: A = (HL) read from the ART BANK - a pen_for entry - with RMR2 back
; to 0xA0 (the staging state every pen_for reader runs in: pen_lut,
; render_band, obj_pass).  Clobbers E.  ART_BANK 0 = the old bank-0 read.
pf_rd:
        push  bc
        ld    bc,GA_PORT
        ld    a,(ART_BANK)
        or    0xA0
        di                        ; NO-DMA-INT: the flip is not tracked - keep
        out   (c),a               ; it from an interrupt (4 instructions)
        ld    e,(hl)
        ld    a,0xA0
        out   (c),a
        ei
        ld    a,e
        pop   bc
        ret

; ------------------------------------------------------------------ render
render_band:
 ifdef  PLAYABLE
        jp    rb_ent               ; ONE-ROW: the entry in page 0 (RB_LC, CXCTR;
                                   ; a one-row window walks there, rb_one)
 else
        xor   a                    ; RB-FAST: the nibble table is rebuilt for
        ld    (RBT_V),a            ; this call's pens (pen_lut ran before)
        dec   a                    ; PERF-BAND: no cell colour yet (a cell's
        ld    (RB_LC),a            ; is 0-7)
        ld    a,(RB_X0)            ; GFX-GLITCH step 2b: the cell window
        ld    (CXCTR),a            ; (rb_full: the whole band)
 endif
cx_loop:
        ld    hl,WIDE              ; wide rooms: two screen bytes per cell
        ld    a,(hl)
        or    a
        ld    a,(CXCTR)
        jr    z,rb_col_nw
        add   a,a                  ; the cell owns two bytes
rb_col_nw:
        ld    hl,(RB_ROW0)         ; PERF-BAND: SPTR once a column - the
        add   a,l                  ; window's first row (160 + 80 * Y0) +
        ld    l,a                  ; the column; +80 a cell below
        jr    nc,rb_col_nc
        inc   h
rb_col_nc:
        ld    a,h
        add   a,ROOM_SCR>>8        ; SCROLL-ROOMS 2a: the band's block
        ld    h,a
        ld    (SPTR),hl
        ld    a,(CXCTR)            ; PICMAP / COLMAP + col*16 + Y0 - the
        ld    l,a                  ; whole window walks the old linear order
        ld    h,0
        add   hl,hl
        add   hl,hl
        add   hl,hl
        add   hl,hl
        ld    a,(RB_Y0)
        ld    (CYCTR),a
        ld    e,a
        ld    d,0
        add   hl,de
        push  hl
        ld    de,COLMAP
        add   hl,de
        ld    b,h
        ld    c,l                  ; BC = the column's first COLMAP cell
        pop   hl
        ld    de,PICMAP
        add   hl,de
        ex    de,hl                ; DE = the column's first PICMAP cell
cy_loop:
        ld    a,(bc)               ; the cell's colour-map byte
        and   0x07
        ld    hl,RB_LC             ; PERF-BAND: the pens (FL+3 / FR+3) only
        cp    (hl)                 ; when the colour differs from the last
        jr    z,rb_pens            ; cell's (nothing else writes them here)
        ld    (hl),a
        push  de
        ld    e,a
        ld    d,0
        ld    hl,zakmap
        add   hl,de
        ld    a,(hl)               ; Zak EGA map, then the pen
        ld    e,a
        ld    d,0
        ld    hl,(P_PENFOR)
        add   hl,de
        call  pf_rd                          ; pen for selector 3
        push  af
        ld    e,a
        ld    d,0
        ld    hl,ltab
        add   hl,de
        ld    a,(hl)
        ld    (FL+3),a
        pop   af
        ld    e,a
        ld    d,0
        ld    hl,rtab
        add   hl,de
        ld    a,(hl)
        ld    (FR+3),a
        pop   de
rb_pens:
        ld    a,(de)               ; char index
        inc   de
        ld    l,a
        ld    h,CHARMAP >> 11      ; PERF-BAND: CHARMAP + char * 8
        add   hl,hl
        add   hl,hl
        add   hl,hl
        ld    (CHPTR),hl
        call  rbf_cell             ; RB-FAST (2026-11-26): the cell's 8 rows,
                                   ; cart page 0 (src/zak.asm, after room_unpack)
        ld    hl,(SPTR)            ; next cell row: +80
        ld    a,l
        add   a,80
        ld    l,a
        jr    nc,rb_row_nc
        inc   h
rb_row_nc:
        ld    (SPTR),hl
        inc   bc                   ; colour map walks with the cells
        ld    hl,CYCTR
        inc   (hl)
        ld    a,(hl)
        ld    hl,RB_Y1             ; the window's last row + 1 (16: the band)
        cp    (hl)
        jp    nz,cy_loop
        ld    hl,CXCTR
        inc   (hl)
        ld    a,(hl)
        ld    hl,RB_X1             ; the window's last column + 1 (rb_full:
        cp    (hl)                 ; 40 for a 40-cell room, else 80)
        jp    nz,cx_loop
        ret
        assert (CHARMAP & 0x7FF) == 0

; PICKUP-GARBAGE (2026-11-24): A = an index -> HL = &res[co] (rec_at: the
; code offsets at RES + 28 + 2n) / HL = a RES offset table -> HL = RES +
; table[A] (res_word).  Clobbers DE.
rec_at:
        push  af
        ld    a,(obj_n)
        add   a,a
        add   a,low (RES+28)       ; (RES = 0x4000: no carry, n < 100)
        ld    l,a
        ld    h,high (RES+28)      ; HL = RES + 28 + 2n
        pop   af
res_word:
        add   a,a
        ld    e,a
        ld    d,0
        add   hl,de
        ld    e,(hl)
        inc   hl
        ld    d,(hl)
        ex    de,hl
        set   6,h                  ; + RES (0x4000; offsets < 0x4000)
        ret

; ------------------------------------------------------------------ objects
; Slots n-1 downto 0. Each object's image decodes with the same V1 codec
; (the mask plane decodes but is unused - V1 objects draw fully opaque) and
; its cells blit byte-aligned over the background: x = record byte 7 * 8 puts
; every cell on a band-byte boundary, so a cell writes exactly one byte per
; row - the same FL/FR lookups as the background, with the cell's own
; colour-3 byte patched into FL[3]/FR[3]. Cells index the ROOM charmap.
obj_pass:
                                   ; NO-DMA-INT: interrupts stay on (the split
        push  af                   ; handler touches no obj variable)
 ifndef PLAYABLE                   ; (RBT-ROOM: the playable carts' room load)
        xor   a                    ; PERF-ROWS: rbf_cell's nibble table is
        ld    (RBT_V),a            ; rebuilt for this call's pens
 endif
        ld    a,(RES+0x14)         ; slot count, from the staged resource
        ld    (obj_n),a
 ifdef  PLAYABLE
        call  ol_base              ; RRO-LIST: the list's base, once
 endif
        dec   a
        ld    (obj_i),a            ; i = n-1
obj_slot:
 ifdef  PLAYABLE
olb_hl: ld    hl,0                 ; RRO-LIST: record 0's list entry (ol_base)
        call  ol_chk               ; the intrinsic / parent checks from the
        jp    c,obj_skip           ; room page's list (page 0); RECT-EARLY:
                                   ; then ol_rect's fields, guards and window
 else                              ; (obj_col .. obj_hc stored when drawn)
        ld    a,(obj_i)
        call  rec_at               ; hl = &res[co]
        push  hl
        ld    bc,7
        add   hl,bc
        ld    a,(hl)
        ld    (obj_col),a          ; band byte column
        inc   hl
        ld    a,(hl)
        and   0x7F
        ld    (obj_row),a          ; band cell row
        inc   hl
        ld    a,(hl)
        ld    (obj_wc),a
        pop   hl
        push  hl
        ld    bc,13
        add   hl,bc
        ld    a,(hl)
        and   0xF8
        srl   a
        srl   a
        srl   a
        ld    (obj_hc),a
        pop   hl
        ; GFX-GLITCH (2026-11-21): the engine draws an object only when its
        ; state has the intrinsic bit (drawRoomObjects, v<=2) - OBJTAB's
        ; packed bit 7, the LIVE state; the build used to bake every
        ; alternate state of a spot on top of each other
        push  hl
        inc   hl
        inc   hl
        inc   hl
        inc   hl                   ; &res[co + 4]: the object id
        ld    c,(hl)
        inc   hl
        ld    b,(hl)
        call  obj_ent              ; HL = &OBJTAB[id]
        ld    a,(hl)
        pop   hl
        and   0x80                 ; intrinsic (8 << 4)
        jp    z,obj_skip
        ; PICKUP-GARBAGE (the parent check: a child drawn only while its
        ; parent's intrinsic state equals its recorded parent-state) - in
        ; the playable carts' ol_chk since RRO-LIST, with the intrinsic one
        ; bounds guards (measured: no room-2 object trips either)
        ld    a,(obj_col)
        cp    120                ; BUS H5: the widest room (was 80)
        jp    nc,obj_skip
        ld    a,(obj_row)
        cp    16
        jp    nc,obj_skip
        ; zero-size objects draw nothing: the engine's drawRoomObjects skips
        ; an object whose image block is empty, and the room-46 sweep oracle
        ; (vs046) shows no pixels for its two zero-size ticket objects - the
        ; unguarded path drew one stale-buffer cell strip for each
        ld    a,(obj_wc)
        or    a
        jp    z,obj_skip
        ld    a,(obj_hc)
        or    a
        jp    z,obj_skip
        call  obj_overlap          ; GFX-GLITCH step 2b: outside the window -
        jp    c,obj_skip           ; no decode, no draw
 endif
        ; decode the image into OBJ_TMP: size = wc*hc*3
        ld    a,(obj_wc)
        ld    c,a
        ld    b,0
        ld    hl,0
        ld    a,(obj_hc)
obj_sz:
        or    a
        jr    z,obj_szd
        dec   a
        add   hl,bc
        jr    obj_sz
obj_szd:
        push  hl
        add   hl,hl
        pop   bc
        add   hl,bc                ; hl = 3 * wc * hc
        ld    b,h
        ld    c,l
        ld    hl,RES+28
        ld    a,(obj_i)
        call  res_word             ; hl = the staged image (BC kept)
        call  obj_dec              ; PERF-DEC: decoded already, or now -
                                   ; OC_BASE = where
        ; colour plane base = OBJ_TMP + wc*hc
        ld    a,(obj_wc)
        ld    c,a
        ld    b,0
        ld    hl,0
        ld    a,(obj_hc)
obj_sz2:
        or    a
        jr    z,obj_sz2d
        dec   a
        add   hl,bc
        jr    obj_sz2
obj_sz2d:
        ld    de,(OC_BASE)
        add   hl,de
        ld    (obj_cpb),hl         ; colour plane base = OC_BASE + wc*hc
        ld    (obj_cp),hl          ; strip 0 reads the base
        ld    hl,(OC_BASE)
        ld    (obj_pp),hl          ; picture pointer: base + strip
        xor   a
        ld    (obj_stp),a
        ld    a,(obj_row)          ; row is in 8-line cells: base line =
        sla   a                    ; row*8 in the band's own block (SCROLL-
        sla   a                    ; ROOMS 2a; was 16 + row*8 at 0xC000)
        sla   a
        ld    (obj_line),a         ; SCROLL-ROOMS 2a: row 0 = the band's first line
obj_strip:
        ld    a,(obj_row)          ; base line resets per strip:
        sla   a                    ; row*8 (row is in 8-line cells; 2a)
        sla   a
        sla   a
        ld    (obj_line),a         ; SCROLL-ROOMS 2a: row 0 = the band's first line
        ld    a,(obj_stp)
        ld    e,a
        ld    a,(obj_col)
        add   a,e                   ; byte column = col + strip; a wide
        ld    c,a                   ; room doubles it: two bytes per cell
        ld    hl,RB_X0              ; PERF-STRIP: a strip outside the window
        cp    (hl)                  ; (obj_clip's column test) - none of its
        jp    c,obj_snext           ; cells draws: no per-cell setup
        inc   l                     ; RB_X1
        cp    (hl)
        jp    nc,obj_snext
        ld    a,(WIDE)
        or    a
        jr    z,obj_cb_nw
        ld    a,c
        add   a,c
        jr    obj_cb_wd
obj_cb_nw:
        ld    a,c
obj_cb_wd:
        ld    (obj_cb),a
        ; DARK-B-GLITCH-2 H5 (2026-12-22): only the strip's cell rows inside
        ; the window [RB_Y0, RB_Y1) are walked - cy0 = max(0, Y0 - row) to
        ; cy1 = min(hc, Y1 - row) (obj_c) - the others obj_clip dropped
        ; anyway, each after its pen lookup (a flashlight run is one row)
        ld    a,(obj_row)
        ld    b,a                  ; B = the object's first cell row
        ld    a,(RB_Y1)
        sub   b
        jp    c,obj_snext          ; the window ends above the object
        jp    z,obj_snext
        ld    hl,obj_hc
        cp    (hl)
        jr    c,ost_e
        ld    a,(hl)
ost_e:  ld    (obj_c),a            ; cy1
        ld    a,(RB_Y0)
        sub   b
        jr    nc,ost_s
        xor   a
ost_s:  ld    hl,obj_c             ; A = cy0
        cp    (hl)
        jp    nc,obj_snext         ; the window starts below the object
        ld    (obj_cyc),a
        ld    c,a
        add   a,b
        add   a,a
        add   a,a
        add   a,a
        ld    (obj_line),a         ; (row + cy0) * 8
        ld    a,(obj_wc)
        ld    e,a
        ld    d,0
        ld    a,(obj_stp)
        ld    l,a
        ld    h,d
        inc   c
ost_m:  dec   c
        jr    z,ost_md
        add   hl,de
        jr    ost_m
ost_md: ex    de,hl                ; DE = strip + cy0 x wc
        ld    hl,(OC_BASE)
        add   hl,de
        ld    (obj_pp),hl          ; picture pointer = base + strip + cy0 wc
        ld    hl,(obj_cpb)
        add   hl,de                ; colour pointer = base + strip + cy0 wc
        ld    (obj_cp),hl
obj_cy:
        ; patch FL[3]/FR[3] with the cell's colour-3 pen
        ld    hl,(obj_cp)
        ld    a,(hl)
        and   0x07
        ld    e,a
        ld    d,0
        ld    hl,zakmap
        add   hl,de                ; Zak EGA map, then the pen
        ld    a,(hl)
        ld    e,a
        ld    d,0
        ld    hl,(P_PENFOR)
        add   hl,de
        call  pf_rd           
        ld    e,a
        ld    d,0
        ld    hl,ltab
        add   hl,de
        ld    a,(hl)
        ld    (FL+3),a
        ld    hl,rtab
        add   hl,de
        ld    a,(hl)
        ld    (FR+3),a
        ; char pointer = CHARMAP + pic * 8
        ld    hl,(obj_pp)
        ld    a,(hl)
        ld    l,a
        ld    h,0
        add   hl,hl
        add   hl,hl
        add   hl,hl
        ld    bc,CHARMAP
        add   hl,bc
        ld    (CHPTR),hl
        ; pointers advance by wc per cell row
        ld    a,(obj_wc)
        ld    e,a
        ld    d,0
        ld    hl,(obj_pp)
        add   hl,de
        ld    (obj_pp),hl
        ld    hl,(obj_cp)
        add   hl,de
        ld    (obj_cp),hl
        call  obj_rows              ; (inside the window: H5's rows, PERF-STRIP's
                                    ; columns - was obj_clip's per-cell test)
        ld    a,(obj_line)          ; base line advances by 8 per cell row,
        add   a,8                   ; after the rows, not before (pre-increment
        ld    (obj_line),a          ; drew every row 8 lines too low)
        ld    a,(obj_cyc)
        inc   a
        ld    (obj_cyc),a
        ld    hl,obj_c             ; DARK-B-GLITCH-2: cy1 (was obj_hc)
        cp    (hl)
        jp    c,obj_cy             ; cy < cy1
obj_snext:
        ld    a,(obj_stp)
        inc   a
        ld    (obj_stp),a
        ld    hl,obj_wc
        cp    (hl)
        jp    c,obj_strip          ; strip < wc
obj_skip:
 ifdef  PLAYABLE
        jp    obj_next             ; DREAM-ARM: page 0 (the loop, then the queue)
 else
        ld    a,(obj_i)
        or    a
        jr    z,obj_done
        dec   a
        ld    (obj_i),a
        jp    obj_slot
 endif
obj_done:
        pop  af
        ei
        ret
 ifndef PLAYABLE
obj_dec:                           ; PERF-DEC: the verification carts - one
        ld    de,OBJ_TMP           ; image, decoded every time (as before)
        ld    (OC_BASE),de
        jp    decode_v1
 endif

; PERF-ROWS (2026-12-07): one object cell's 8 rows through RB-FAST's
; rbf_cell (cart page 0, mapped whenever obj_pass runs - as for
; render_band).  obj_line is a cell boundary (obj_row * 8, +8 a cell row),
; so the rows are the first row's address + 0x800 each, rbf_cell's layout;
; its nibble table gives obj_row_wide's two bytes (FL[bits 7-6] | FR[bits
; 5-4], FL[bits 3-2] | FR[bits 1-0]) and is rebuilt when obj_cy's FL+3 /
; FR+3 differ from its key.  (Was a row loop, the screen address through
; BLK8 / ROW80 and four FL / FR lookups a row: ~750 T a row.)  Every room
; is wide (SCROLL-ROOMS 2c): obj_cb is already the cell's first byte.
obj_rows:
        ld    a,(obj_line)
        rrca
        rrca
        and   0x3E                 ; (line >> 3) * 2: ROW80's word
        ld    e,a
        ld    d,0
orw_tab:
        ld    hl,ROW80              ; (H6: fw_rowtab_s while fwi_flush stages)
        add   hl,de
        ld    a,(obj_cb)
        add   a,(hl)
        ld    (SPTR),a
        inc   hl
        ld    a,(hl)
        adc   a,ROOM_SCR>>8        ; SCROLL-ROOMS 2a: the band's block
        ld    (SPTR+1),a
        jp    rbf_cell

; ------------------------------------------------------------------ handler
; SPLIT-SYNC (2026-11-21): the resync interrupt, taken while sf_sync HALTs -
; straight back (interrupts stay off: the handler is still running).
sh_sync:
        xor   a
        ld    (SF_SYNC),a
        pop   af
        ret
; SPRITE-TEAR (2026-11-21): the crosshair sprite's X/Y written below the
; display (PRI_SPR) - written while the beam drew it, the sprite tore (the
; scan's write landed at lines ~40-50 from the room handler).
at_spr:
        ld    hl,SPR_FRM            ; SCROLL-ROOMS 3: a frame (the bottom border)
        inc   (hl)
        ld    hl,(DLG_INK)          ; DIALOGUE: pen 1 = the talk colour for
 ifdef  PLAYABLE
        ld    a,(RR_BLANK)          ; SAVELOAD-BLANK: 2 = black (frozen after
        cp    2                     ; this split, the room would show in mode
        jr    nz,as_ink             ; 1 with pen 1 lit)
        ld    hl,0
as_ink:
 endif
        ld    (ASIC_PAL+2),hl       ; the top band (at_verbs restores it)
        call  cursor_sprite_pos     ; the ASIC is visible (the handler's map)
        ld    a,(SPR_RDY)           ; S1 SPRITE-BORDER: the actors' places,
        or    a                     ; between frames
        call  nz,spr_commit
        ld    a,PRI_ROOM
        ld    (ASIC_PRI),a
        xor   a
        ld    (SPLIT_STATE),a
        call  input_tick            ; MUSIC-HALF H11: the scan here, in the
                                    ; bottom border - the room handler must
                                    ; end before line 142 (the verbs resync)
        jp    done
split_handler:
        push  af
        ld    a,(SF_SYNC)         ; SPLIT-SYNC: the resync (fixed path)
        or    a
        jr    nz,sh_sync
        ld    a,(PACE_ON)         ; IRQ-STORM-BOOT (2026-11-21): before the
        or    a                   ; first render arms the splits, an interrupt
        jp    z,sh_early          ; (the Gate Array's own) does nothing - the
                                  ; split state is uninitialised then
        push  bc
        push  de
        push  hl
        ; PASS-RATE (2026-11-20): interrupts stay ON in bank-5 dispatches,
        ; so the interrupted code may have bank 5 paged at 0x4000 with the
        ; ASIC hidden.  Make the ASIC visible FIRST (RMR2 & 0x18 = 0x18 maps
        ; 0x4000-0x7FFF to the ASIC whatever the RAM config - MAME's
        ; amstrad_plus_asic_*_w); the interrupted mapping comes back at done.
        ld    a,(RMR2_LIVE)
        and   0x07
        or    0xB8
        ld    bc,GA_PORT
        out   (c),a
        ld    a,(DCSR_SH)         ; DRAWER-HANG: any DMA interrupt flag
        or    0x70                ; acknowledged (bits 6-4 write-1-to-clear;
        ld    (ASIC_DCSR),a       ; the enables kept) - no stray INT can storm
        ; IRQ-DISPATCH (2026-11-20): one IM1 entry for the raster split and
        ; the DMA channels.  DCSR bit 7 = this was the raster interrupt;
        ; bits 6/5/4 = DMA 0/1/2 (dma_dispatch at done, raster first).
        ; NO-DMA-INT (2026-11-21): every interrupt is a raster split - no DCSR
        ; test (the emulators disagree on DCSR bit 7 / the DMA status)

        ld    a,(SPLIT_STATE)
        cp    2
        jr    z,at_spr            ; SPRITE-TEAR: the bottom-border interrupt
        or    a
        jr    nz,at_verbs

at_room:
        ; SPLIT-FIX: entered just after line PRI_ROOM's HSYNC.  Inks 0-3
        ; preloaded (DE, stack, HL, IX), resynced at line 14 (SPLIT-SYNC),
        ; the mode written mid line 15, the inks stored in line 15's right
        ; border - the band (line 16) starts clean.
        ld    a,SYNC_ROOM           ; SPLIT-SYNC: the resync line FIRST (the
        ld    (ASIC_PRI),a          ; write must precede line 14's trigger)
        call  split_room            ; SCROLL-ROOMS 2a: the band from its block
        ld    a,(ART_BANK)          ; the room palette lives in the room's ART
        or    0xB8                  ; bank (0 = bank 0), the ASIC visible
        out   (c),a
        push  ix
 ifdef  PLAYABLE
        call  ar_sel                ; DARK-ROOMS: IX = the band's inks 0-3
 else
        ld    ix,(P_PAL)
        ld    a,(RR_BLANK)          ; PLAY-GLITCH: a render is drawing the band
        or    a
        jr    z,ar_pal
        ld    ix,sf_black
 endif
ar_pal:
        ld    a,MRER_M0             ; mode 0, lower ROM on, the window on (GATE B)
        call  sf_switch_r           ; SPLIT-1 H3: the mode mid line 15
        pop   ix
        ld    a,PRI_VERBS           ; SPLIT-SYNC: the next split, after the
        ld    (ASIC_PRI),a          ; resync (the ASIC still visible)
 ifdef  PLAYABLE
        call  ar_ink                ; DARK-ROOMS: inks 4-15 (after the switch)
 endif
 ifdef  DMA_IRQ_TEST
        ld    hl,(DMA_TLOOPS)       ; NO-DMA-INT: DMA 1 (the test) runs a list
        inc   hl                    ; with no INT; re-armed every 1,000 frames
        ld    (DMA_TLOOPS),hl       ; (its REPEAT 4095 lasts ~2,048)
        ld    de,1000
        or    a
        sbc   hl,de
        jr    c,dmt_no
        ld    a,1
        ld    (DMAT_ARM),a
dmt_no:
        ld    a,(DMAT_ARM)          ; GATE3-IRQ H8: DMA 1 (the test) armed
        or    a                     ; here only
        call  nz,dma_irq_test_arm
 endif
        ld    a,1                   ; (MUSIC-HALF H12: no refill here)
        ld    (SPLIT_STATE),a
        jr    done

at_verbs:
        ld    a,SYNC_VERBS          ; SPLIT-SYNC: the resync line FIRST
        ld    (ASIC_PRI),a
        call  split_verbs           ; SCROLL-ROOMS 2a: back to 0xC000 row 18
        ld    a,0xB8                ; pal_iface lives in cart bank 0
        out   (c),a
        push  ix
        ld    ix,pal_iface
 ifdef  PLAYABLE
        ld    a,(RR_BLANK)          ; SAVELOAD-BLANK: 2 = the whole screen
        cp    2                     ; black (a save / load's transfer:
        jr    nz,av_pal             ; sl_blank0, src/dsksave.inc)
        ld    ix,sf_black
av_pal:
 endif
        ld    a,MRER_M1             ; mode 1, lower ROM on, the window on (GATE B)
        call  sf_switch             ; (resynced at line 142: SPLIT-SYNC)
        pop   ix
        ld    a,PRI_SPR             ; SPRITE-TEAR: next, the bottom border (the
        ld    (ASIC_PRI),a          ; crosshair sprite), then the room split
        ld    a,2
        ld    (SPLIT_STATE),a
        ld    hl,VRB_FRM            ; ACTOR-COMMIT H2: below the band - a new
        inc   (hl)                  ; picture's tiles may go in now
        ; --- PASS-PACING: the frame clock, 1/50 s = 6 units of 1/300 s
        ;     (saturating; HL/DE are saved by this handler)
        ld    hl,(TIMEACC)
        ld    de,6
        add   hl,de
        jr    nc,pc_ok
        ld    hl,0xFFFF
pc_ok:
        ld    (TIMEACC),hl
 ifdef  PLAYABLE
        call  gvt_guard             ; SFX-DOS: the refill, never nested
 else
        call  gm_verbs_tick         ; NO-DMA-INT: the music's arm and refill
 endif
done:
        ld    a,(RMR2_LIVE)         ; the interrupted mapping (bank, ASIC
        ld    bc,GA_PORT            ; visibility) - the one restore point
        out   (c),a
        pop   hl
        pop   de
        pop   bc
sh_early:
        pop   af
        ei
        reti
; DARK-ROOMS (2026-11-27): ScummVM v1 draws the room black while
; VAR_CURRENT_LIGHTS (var 12) has neither LIGHTMODE_room_lights_on (2) nor
; the flashlight (4 - drawn lit until its window exists); the actors still
; show, in the dark pens (the slot).  Done with the band's inks, in the
; split interrupt: ar_sel picks black inks 0-3 (as for a render's blank),
; ar_ink - after the mode switch, off the timed path - keeps inks 4-15
; black, and puts the room's back (P_PAL: the room colour included) once
; the lights return.  RR_BLANK stays the render's (the actors show).
 ifdef  PLAYABLE
ar_sel:
        ld    ix,sf_black
        ld    a,(RR_BLANK)
        or    a
        ret   nz                    ; a render's black band
        ld    a,(VARS+24)
        and   6
        ret   z                     ; dark
        ld    ix,(P_PAL)
        ret
ar_ink:
        ld    a,(RR_BLANK)
        or    a
        ret   nz                    ; a render's blank: cam_unblank's inks
        ld    a,(VARS+24)
        and   6
        ld    hl,ar_dk
        jr    z,ari_dark
        ld    a,(hl)
        or    a
        ret   z
        ld    (hl),0                ; the lights are back: the room's inks
        ld    hl,(P_PAL)
        ld    de,8
        add   hl,de
        ld    de,ASIC_PAL+8
        ld    bc,24
        ldir
        ret
ari_dark:
        ld    (hl),1
        ld    hl,ASIC_PAL+8
        ld    b,24
ari_z:  ld    (hl),0
        inc   hl
        djnz  ari_z
        ret
ar_dk:          defb  0
 endif
 ifdef  E2E_HOOKS
; E2E-3: cart page 0 at 0x0000 for p0_e2e (the RAM blocks are full), the
; mapping back after (the RAM configuration - bank 5 in - untouched)
e2e_gate:
        ld    a,(RMR2_LIVE)
        push  af
        and   0xF8
        call  rm_set
        call  p0_e2e
        pop   af
        jp    rm_set
 endif
; SPLIT-FIX (2026-11-20; in the render block - RAM, next to its handler):
; a band switch, timed from the split interrupt.
; IX = the band's inks 0-3 (8 bytes, readable now), A = the band's mrer
; value.  The mode is written after SF_D1 (during line band-2 / band-1:
; effective at the next HSYNC = the band's first line), the four inks after
; SF_D2, as four register stores (~22 us) in line band-1's right border.
; The caller saved AF BC DE HL (the handler) and IX.
sf_switch:
        ; SPLIT-FIX H2 (2026-11-21): the mode is written in line band-1's
        ; RIGHT BORDER, straight before the ink PUSHes - an emulator that
        ; latches it at the next HSYNC (AceDL, the documented GA) and one
        ; that applies it at once (MAME, konCePCja) both show a clean band.
        ld    (MRER_LIVE),a       ; the mode in force (also the refill's)
        push  iy
        ld    c,a                 ; C = the mrer value (the GA port: B only)
        ld    e,(ix+0)
        ld    d,(ix+1)            ; DE = ink 0
        ld    l,(ix+2)
        ld    h,(ix+3)            ; HL = ink 1
        ld    a,(ix+4)
        ld    iyl,a
        ld    a,(ix+5)
        ld    iyh,a               ; IY = ink 2
        ld    a,(ix+6)
        ld    b,(ix+7)
        ld    ixl,a
        ld    ixh,b               ; IX = ink 3
        ld    b,GA_PORT >> 8
        ld    (sf_sp),sp
        call  sf_sync             ; SPLIT-SYNC: a fixed point at line 142
        ld    sp,ASIC_PAL+8       ; (interrupts are off again)
        ld    a,SF_D
sfd:
        dec   a
        jr    nz,sfd
        ld    a,c
        out   (c),a               ; the mode - in the right border
        push  ix                  ; ink 3, 2, 1, 0
        push  iy
        push  hl
        push  de
        ld    sp,(sf_sp)
        pop   iy
        ret
sf_sp:  defw  0
sf_black: defw 0, 0, 0, 0           ; PLAY-GLITCH: inks 0-3 black
 ifdef  PLAYABLE
; SFX-DOS (2026-11-24): the refill runs with interrupts on; an effect's
; heaviest half can outlast a frame (src/fxplay.asm, [fxz80]'s worst), and
; the next verbs interrupt would then nest a second refill into it.  It
; is skipped instead, as if done (gvt_filled: the half phase and the ring
; count kept) - that half replays its previous frame once.
gvt_guard:
        ld    hl,GV_BUSY
        ld    a,(hl)
        or    a
        jp    nz,gvt_filled
        inc   (hl)
        call  gm_verbs_tick
        xor   a
        ld    (GV_BUSY),a
        ret
GV_BUSY: defb 0
 endif

; INTRO-SNORE (2026-11-26): a pass that ran past its pace (pace_wait's late
; path: HL = TIMEACC - DE, DE = 5 x var 25, TIMEACC in 1/300 s).  The
; original counts its script delays in the timer ticks that actually went by
; (ScummVM's fixed delta assumes a machine that keeps up; its own C64 note:
; a slow loop kept real-time waits) - a slow pass here stretched them while
; the sounds and music, real time, ran on: the title's snore outlived its
; picture, the dream's music ended early.  So on the PLAYABLE carts the
; delays advance by the jiffies that went by (5 units each, at most 255 a
; pass - the title's big pictures take ~1 s a pass, which counts in full as
; the PC's own drawing and disk time did), never less than var 25.  The test
; builds' -DSND_PASSCLOCK keeps the fixed step (A/B replays pass for pass).
pace_late:
 ifdef  PLAYABLE
 ifndef SND_PASSCLOCK
        add   hl,de               ; HL = TIMEACC
        ld    de,255 * 5
        or    a
        sbc   hl,de
        jr    nc,pl_cap           ; >= 255 jiffies: 255
        add   hl,de
        ld    b,0                 ; B = TIMEACC / 5
        ld    de,-5
pl_div: add   hl,de
        jr    nc,pl_got
        inc   b
        jr    pl_div
pl_cap: ld    b,255
pl_got: ld    a,(ds_delta+1)
        or    a
        jr    nz,pl_clr
        ld    a,(ds_delta)
        cp    b
        jr    nc,pl_clr           ; var 25 is the larger
        ld    a,b
        ld    (ds_delta),a
 endif
 endif
pl_clr: ld    hl,0                ; start the clock afresh
        di
        ld    (TIMEACC),hl
        ei
        ret
 ifdef  PLAYABLE
; FX-PRERENDER2 (2026-12-18): A = GM_TRACK (0x80 + the effect) -> Z when the
; effect plays as a pre-rendered music track, B = that track (tools/mkfxrom.py
; PRERENDER, in order: 83, 87, 114 -> FXP_TRK, +1, +2).  A kept.  Here, in
; the renderer block's free tail (block 2, always mapped - rule (b)): called
; from fx_begin (sd_data.inc) and fd_fx (the fsrc block), both full.
fxp_map:
        ld    b,FXP_TRK
        cp    0x80 + 83
        ret   z
        inc   b
        cp    0x80 + 87
        ret   z
        inc   b
        cp    0x80 + 114
        ret
 endif
; DMA 0 at the lead-in + ring, enabled (the ASIC visible).  Clobbers A, HL.
; GATE3-IRQ H8: called from at_verbs only (via gm_verbs_arm) - the ring's
; INTs come once a frame at a line fixed by the arming line: arming at the
; verbs raster (~142) + the 48-line lead puts them at ~150, clear of both
; raster lines (a raster and a DMA INT in one line: MAME keeps one cause).
; AIRPORT-HANG (2026-12-19): the channel OFF before its address is written
; (as gms_new, DRAWER-HANG) - the periodic re-arm found it running (inside
; the ring, or past its STOP after the interrupt's enable write restarted
; it); AceDL kept a running channel on its old fetch: the music hung.
; Here, in block 2 (always mapped, as fxp_map): the main block is full.
gm_dma0_arm:
        ld    a,(DCSR_SH)
        and   0xFE
        ld    (ASIC_DCSR),a       ; DMA 0 off (the other enables kept)
        ld    hl,0x1000 + DMA_LEAD_LINES
        ld    (DMA_LEAD),hl       ; GATE3-IRQ H8: the lead-in PAUSE (once)
        xor   a
        ld    (ASIC_DMA0+2),a     ; prescaler 0
        ld    hl,DMA_LEAD
        ld    (ASIC_DMA0),hl
        ld    a,(DCSR_SH)
        or    0x01
        ld    (DCSR_SH),a
        ld    (ASIC_DCSR),a
        ret
render_end:
        ent
; Both labels live inside the disp block, so the difference is the block's
; size - the same formula the original carts use (main_end - main).
render_len      equ   render_end-render_room

        assert RENDER + render_len <= 0xBE00   ; scratch lives at 0xBE00+
        assert RENDER + render_len <= SPR_IMG  ; S1: the register image above it
        assert RES == 0x4000                   ; PICKUP-GARBAGE: rec_at / res_word

 if     RENDER_EN
; ==================== SCROLL-ROOMS step 3 (2026-11-21): THE CAMERA ==========
; A RAM code block at CAMCODE (block 2, freed by step 2b; copied from ROM at
; boot) - next to its state (CAM_*), callable whatever cart page is mapped
; at 0x0000.  ScummVM's v1/v2 camera (camera.cpp / scumm.cpp / room.cpp /
; script_v2.cpp) in CELLS: every value there is a multiple of 8 pixels.
; CAM_CUR = camera._cur.x / 8 (the centre), the window = CAM_CUR - 20 ..
; + 39 (CAM_X: the split's start, the renderer's window).
cam_src:
        disp  CAMCODE
cam_start:
; h_default's hook: 0x32/0xB2 setCameraAt, 0x12/0x92 panCameraTo (P1 =
; the x in cells).  Not a camera opcode: back to h_default (A clobbered -
; it reloads it).  Otherwise the instruction completes here (2 bytes).
cam_op:
        ld    a,(ix+0)
        and   0x7F
        cp    0x32
        jr    z,co_set
        cp    0x12
        ret   nz
        ld    a,(ix+1)            ; panCameraTo: dest = x, panning
        call  resolve_byte_p1
        ld    a,c
        ld    (CAM_DEST),a
        ld    a,2
        ld    (CAM_MODE),a
        jr    co_done
co_set:
        ld    a,(ix+1)            ; setCameraAtEx: normal, cur = x, setCameraAt
        call  resolve_byte_p1
        xor   a
        ld    (CAM_MODE),a
        ld    a,c
        ld    (CAM_CUR),a
        call  cam_setat
co_done:
        xor   a
        ld    (CAM_MTA),a
        pop   hl                  ; (h_default's return)
        ld    de,2
        jp    adv_ix

; A = x (cells): setCameraAt - cur = x unless following an actor within
; half a screen; dest = x; cur clamped to the vars 23 / 24 range.
cam_setat:
        ld    b,a
        ld    a,(CAM_MODE)
        dec   a
        jr    nz,csa_cur          ; not following: cur = x
        ld    a,(CAM_CUR)
        sub   b
        jr    nc,csa_abs
        neg
csa_abs:
        cp    21
        jr    c,csa_dest          ; |x - cur| <= 20: cur stays
csa_cur:
        ld    a,b
        ld    (CAM_CUR),a
csa_dest:
        ld    a,b
        ld    (CAM_DEST),a
        call  cam_minmax
        ld    a,(CAM_CUR)
        call  cam_clamp
        ld    (CAM_CUR),a
        ret

; D = var 23 / 8 (VAR_CAMERA_MIN_X), E = var 24 / 8 (MAX).  HL clobbered.
cam_minmax:
        ld    hl,(VARS+46)
        call  cmm_div8
        ld    d,l
        ld    hl,(VARS+48)
        call  cmm_div8
        ld    e,l
        ret
cmm_div8:
        srl   h
        rr    l
        srl   h
        rr    l
        srl   h
        rr    l
        ret
; A clamped to [D, E].
cam_clamp:
        cp    d
        jr    nc,ccl_lo
        ld    a,d
ccl_lo:
        cp    e
        ret   c
        ld    a,e
        ret

; startScene (lr_core, after the room's data pointers, BEFORE its entry
; script): mode normal (v2 keeps cur), the width, vars 23 / 24 = 160 /
; width * 8 - 160.  Bank 5 in (RWID).
cam_scene:
        xor   a
        ld    (CAM_MODE),a
        ld    (CAM_MTA),a
        ld    a,(RWID)
        ld    (CAM_W),a
        ld    hl,160
        ld    (VARS+46),hl
        ld    l,a
        ld    h,0
        add   hl,hl
        add   hl,hl
        add   hl,hl
        ld    de,-160
        add   hl,de
        ld    (VARS+48),hl
        ret

; cameraMoved: CAM_CUR clamped to [20, width - 20] -> A = the window start.
cam_moved:
        ld    a,(CAM_W)
        sub   20
        ld    e,a
        ld    d,20
        ld    a,(CAM_CUR)
        call  cam_clamp
        ld    (CAM_CUR),a
        sub   20
        ret
; before a room render (lr_core): the window from the camera now.
cam_render:
        call  cam_moved
        ld    (CAM_X),a
        ret

; after update_scumm_vars (each pass): var 2 = VAR_CAMERA_POS_X = cur
; (cells); var 30 = the virtual mouse x = mouse cell + the window start.
cam_vars:
        ld    a,(CAM_CUR)
        ld    (VARS+4),a
        xor   a
        ld    (VARS+5),a
        ld    a,(CAM_X)
        ld    hl,VARS+60
        add   a,(hl)
        ld    (hl),a
        ret

; A = actor -> A = its x (cells).  Bank 5 in.
cam_actx:
        call  actor_rec
        inc   hl
        ld    a,(hl)
        ret

; actorFollowCamera (h_follow, CAM_FOLL = the actor): setCameraFollows -
; mode follow; an actor that was elsewhere (lr_core just ran: cam_follow_new)
; puts the camera on it; then t = x - the window start outside 10..30 ->
; setCameraAt(x); movingToActor off.  cam_follow_new returns bank 5 out.
cam_follow_new:
        call  ibank_in
        ld    a,1
        ld    (CAM_MODE),a
        ld    a,(CAM_FOLL)
        call  cam_actx
        ld    (CAM_CUR),a
        call  cam_setat
        call  cam_follow
        jp    ibank_out
cam_follow:
        ld    a,1
        ld    (CAM_MODE),a
        ld    a,(CAM_FOLL)
        call  cam_actx
        ld    c,a
        ld    hl,CAM_X
        sub   (hl)
        jr    c,cfo_set            ; left of the window
        cp    10
        jr    c,cfo_set
        cp    31
        jr    c,cfo_out
cfo_set:
        ld    a,c
        call  cam_setat
cfo_out:
        xor   a
        ld    (CAM_MTA),a
        ret

; loadRoomWithEgo (o2_loadRoomWithEgo, after the ego is placed): dest = cur
; = the ego's x, setCameraAt(x), setCameraFollows(the ego).  Bank 5 in.
cam_ego:
        ld    a,(VARS)            ; var 0 = VAR_EGO (v2)
        ld    (CAM_FOLL),a
        call  cam_actx
        ld    (CAM_CUR),a
        call  cam_setat
        jp    cam_follow

; moveCamera (once per pass, after walkActors), then the display: one cell
; -> wait for the bottom border, move the window, draw the incoming column;
; a jump -> the whole window.  Leaves bank 5 in.
; LOGO-FLASH (2026-11-22): then a band a render left black (RR_BLANK) is
; shown - at the end of the render's pass, at the camera its scripts set.
cam_pass:
        call  cam_pass0
        ld    a,(CURRENT_ROOM)      ; CAPTION (2026-11-22): room 0 is a black
        or    a                     ; screen (the night caption) - blanked
        jr    nz,cps_room           ; once, it stays black until a room is
        ld    a,(RR_BLANK)          ; drawn (CAPTION H2: unblanking it every
        or    a                     ; pass lost the caption's segments)
        jr    nz,cps_act
        ld    a,(PACE_ON)           ; (not before the first render: the boot
        or    a                     ; is in room 0 too, and cam_blank waits
        jr    z,cps_act             ; for a frame of the splits)
        call  cam_blank
        jr    cps_in
cps_room:
        ld    a,(RR_BLANK)
        or    a
        jr    z,cps_act
        call  cam_unblank           ; (the room colour: cam_unblank, COLOUR-REMAP)
cps_in:
        call  ibank_in
cps_act:
        call  dlg_pend            ; DIALOGUE: the message band (TEXT-KEEP: queued keeps first)
        call  act_pass_b2         ; ACTOR-SYS: the actors (bank 5 in after)
        jp    cp_commit           ; SCROLL-SLUG H2: a recorded step shows now
; ACTOR-SYS: every actor sprite channel (1-15) off.  The ASIC visible.
; S1: a published image dropped first (it would bring them back).
act_hide:
        xor   a
        ld    (SPR_RDY),a
        ld    hl,ASIC_SPR+8+4
        ld    de,8
        ld    b,15
ah_lp:
        ld    (hl),0
        add   hl,de
        djnz  ah_lp
        ret
cam_pass0:
        call  ibank_in
        ld    a,(CAM_W)
        or    a
        ret   z                   ; no room shown yet
        call  cam_minmax
        ld    a,(CAM_CUR)
        cp    d
        jr    nc,cp_max
        inc   a                   ; below the minimum: one step up, done
        jr    cp_moved
cp_max:
        cp    e
        jr    z,cp_follow
        jr    c,cp_follow
        dec   a                   ; above the maximum: one step down, done
        jr    cp_moved
cp_follow:
        ld    a,(CAM_MODE)
        dec   a
        jr    nz,cp_mta
        ld    a,(CAM_FOLL)        ; t = the actor's x - the window start
        call  cam_actx
        ld    hl,CAM_X
        sub   (hl)
        jr    c,cp_trig
        cp    10
        jr    c,cp_trig
        cp    31
        jr    c,cp_mta
cp_trig:
        ld    a,1
        ld    (CAM_MTA),a
cp_mta:
        ld    a,(CAM_MTA)
        or    a
        jr    z,cp_dest
        ld    a,(CAM_FOLL)
        call  cam_actx
        ld    (CAM_DEST),a
cp_dest:
        call  cam_minmax
        ld    a,(CAM_DEST)
        call  cam_clamp
        ld    (CAM_DEST),a
        ld    b,a
        ld    a,(CAM_CUR)
        cp    b
        jr    z,cp_arr
        jr    nc,cp_dn
        inc   a
        jr    cp_st
cp_dn:
        dec   a
cp_st:
        ld    (CAM_CUR),a
cp_arr:
        ld    a,(CAM_MTA)
        or    a
        jr    z,cp_cur
        ld    a,(CAM_FOLL)        ; arrived at the actor: stop moving to it
        call  cam_actx
        ld    b,a
        ld    a,(CAM_CUR)
        cp    b
        jr    nz,cp_cur
        xor   a
        ld    (CAM_MTA),a
cp_cur:
        ld    a,(CAM_CUR)
cp_moved:
        ld    (CAM_CUR),a
        call  cam_moved           ; A = the window start now
        ld    hl,CAM_X
        cp    (hl)
        ret   z                   ; the window stays
        ld    b,a
        sub   (hl)
        ld    c,b                 ; C = the column to draw (a left step)
        cp    1
        jr    z,cp_right
        inc   a
        jr    z,cp_step           ; -1: one step left
        push  bc                  ; a jump: the whole window - LOGO-WIPE
        call  cam_blank           ; (2026-11-22): drawn blanked like a
        pop   bc                  ; render (the redraw would wipe visibly
        ld    a,b                 ; over the old window, and the band's
        ld    (CAM_X),a           ; last row would show unwritten RAM)
        add   a,40
        ld    d,a
        call  cp_rect
        call  cam_unblank
        jp    ibank_in
cp_right:
        ld    a,b
        add   a,39
        ld    c,a                 ; a right step: the new right column
cp_step:                          ; SCROLL-SLUG H2 (2026-11-23): a step is
        ld    (step_nx),bc        ; only RECORDED here (B = the new window,
        ld    a,1                 ; C = the incoming column); the actor pass
        ld    (step_pend),a       ; computes its sprites for the new window
        ret                       ; and defers their registers; cp_commit
                                  ; shows both in the same frame (bank 5 in)
; SCROLL-SLUG H2: after the actor pass - a recorded step: wait for the bottom
; border (the sprite interrupt), then CAM_X (the room split reads it at line
; 10 of the next frame) and the deferred sprite registers (spr_out, ~0.6 ms)
; together, then the incoming column.  Leaves bank 5 in.
cp_commit:
        ld    a,(step_pend)
        or    a
        ret   z
        call  ibank_out           ; interrupts on
        ld    a,(SPR_FRM)
        ld    e,a
cp_wait:
        halt
        ld    a,(SPR_FRM)
        cp    e
        jr    z,cp_wait
        ld    bc,(step_nx)
        ld    a,b
        ld    (CAM_X),a
        ld    hl,step_pend
        ld    a,(hl)
        ld    (hl),0
        push  bc
        cp    2                   ; 2: the actor core deferred its registers
        call  z,spr_out           ; (SPR_IMG holds them, unflagged - S1;
                                  ; the ASIC visible: ibank_out)
        pop   bc
        ld    a,c
        inc   a
        ld    d,a
        call  cp_rect
        jp    ibank_in
step_pend:      defb  0           ; 1 = a step recorded, 2 = + sprites deferred
step_nx:        defw  0           ; C, B of the recorded step (rule (a): the
                                  ; camera block's RAM, zeroed by its boot copy)
cp_rect:                          ; C .. D-1 = the columns, all 16 rows
        ld    a,c
        ld    (DIRTY_X0),a
        ld    a,d
        ld    (DIRTY_X1),a
        xor   a
        ld    (DIRTY_Y0),a
        ld    a,16
        ld    (DIRTY_Y1),a
        ld    hl,DIRTY2_X0        ; the second rectangle empty
        ld    (hl),0xFF
        inc   hl
        ld    (hl),0
        inc   hl
        ld    (hl),0xFF
        inc   hl
        ld    (hl),0
        ld    a,1
        ld    (OBJ_REDRAW),a
        jp    rr_objredraw
; LOGO-WIPE (2026-11-22): the room band black for a whole-window redraw -
; RR_BLANK = 1 (at_room writes black inks 0-3 from its next run), inks 4-15
; black now, then one frame boundary: the split reads the new CAM_X only
; once the band is black.  Leaves config 0, interrupts on.
cam_blank:
        ld    a,1
        ld    (RR_BLANK),a
        call  ibank_out           ; config 0, ASIC visible, interrupts on
        call  act_hide            ; ACTOR-SYS: no actor on the black band
        ld    hl,ASIC_PAL+8
        ld    b,24
cbk_ink:
        ld    (hl),0
        inc   hl
        djnz  cbk_ink
        ld    a,(SPR_FRM)         ; the bottom border (the sprite interrupt)
        ld    e,a
cbk_wait:
        halt
        ld    a,(SPR_FRM)
        cp    e
        jr    z,cbk_wait
        ret
; ... and back: the room's inks 4-15 (P_PAL, in its ART bank, as at
; render_room's end), RR_BLANK = 0 (at_room's real inks 0-3 next frame).
; COLOUR-REMAP (2026-12-02): a room colour in force (RC_ON) is re-applied
; first - render_room's pick_room pointed P_PAL back at the room's ROM
; palette.  Here, not in cps_room only: cp_moved's whole-window redraw (a
; camera jump, cam_pass0) unblanks too, before cps_room looks, and left the
; band on the ROM palette (the plane: ScummVM's script-121 colour lost).
cam_unblank:
 ifdef  PLAYABLE
        ld    a,(RC_ON)             ; ROOM-COLOR: a room colour set after the
        or    a                     ; room's load (the engine draws later) -
        jr    z,cub_rc              ; on this room's freshly loaded pens
        ld    hl,rc_b1
        call  snd_b1
cub_rc:
 endif
        call  ibank_out           ; config 0, the normal mapping
        ld    a,(ART_BANK)
        or    0xB8                ; the room's ART bank, the ASIC visible
        call  rm_set
        ld    hl,(P_PAL)
        ld    de,8
        add   hl,de
        ld    de,ASIC_PAL+8
        ld    bc,24
        ldir
        ld    a,(RMR2_BASE)
        call  rm_set
        xor   a
        ld    (RR_BLANK),a
        ret
; moved here from the main block (space, SCROLL-ROOMS 3 - all full-cart
; RAM code; callable whatever is mapped at 0x0000)
; SCROLL-ROOMS 2a (2026-11-21): the Plus split screen - the room band (lines
; 16-143) from its own block (ROOM_SCR), the verbs band back at 0xC000 row
; 18.  Armed from the split handlers before their resync (the ASIC visible).
; Clobbers A.
split_room:
        ld    a,15                  ; BAND-EDGE: the Plus split takes effect
                                    ; from line SPLT+1 - the band's line 16
        ld    (ASIC_SPLT),a
spr_hi:                            ; ZOOM-SWAP: bb_freeze patches these two
        ld    a,ROOM_SCR>>10 & 0x30 ; (the 0xC000 block, row 2) and bb_thaw
        ld    (ASIC_SSA),a         ; restores them
spr_lo:
        ld    a,(CAM_X)            ; SCROLL-ROOMS 2c: the camera (one cell =
        ld    (ASIC_SSA+1),a       ; one CRTC character)
        ret
split_verbs:
        ld    a,143                 ; BAND-EDGE: from line 144 (SPLT+1)
        ld    (ASIC_SPLT),a
        ld    a,(SCREEN>>10 & 0x30) | (720 >> 8)
        ld    (ASIC_SSA),a
        ld    a,720 & 0xFF
        ld    (ASIC_SSA+1),a
        ret
cursor_sprite_pos:
        ld    a,(CURST)
        or    a
        jr    nz,cp_on
        xor   a
        ld    (ASIC_SPR+4),a      ; disabled
        ret
cp_on:
        ld    a,0x09
        ld    (ASIC_SPR+4),a       ; control 0x09 = xmag 2, ymag 1 (CURSOR-SHAPE)
        ld    hl,(MX)
        add   hl,hl                ; CROSSHAIR-X: sprite X counts mode-2
        ld    de,-14               ; pixels (640 across), MX game pixels;
        add   hl,de                ; the hotspot 7 game pixels in
        ld    (ASIC_SPR),hl        ; X = 2*MX - 14
        ld    hl,(MY)
        ld    de,-7
        add   hl,de
        ld    (ASIC_SPR+2),hl      ; Y = MY - 7
        jp    cs_cycle             ; CURSOR-SHAPE: the colour (render block)
;
; USERSTATE (2026-11-22): ScummVM v2 setUserState's interface part.  A =
; the state byte: SET_IFACE (0x04) -> USTATE = A & 0xE0.  Every call marks
; the three bands dirty - the engine hides the verb area and redraws it on
; each setUserState; rd_sentence / rd_verbs / rd_inventory then draw or
; clear by USTATE.  Clobbers A only.
ust_set:
        bit   2,a
        jr    z,us_dirty
ust_seti:                       ; (SET_IFACE known: USERPUT-RESTORE)
        and   0xE0
        ld    (USTATE),a
us_dirty:
        ld    a,(RD_DIRTY)
        or    7
        ld    (RD_DIRTY),a
        ret
; o2_cutscene's user-state part (the full cart's cutscene_f; the harness
; copy is in the Stage F block): the state saved, then setUserState(
; SET_IFACE | SET_CURSOR | SET_FREEZE | FREEZE_ON) - the interface off,
; resetSentence, userPut / the cursor off, the other slots frozen.
cutscene_f:
        ld    a,(USERPUT)       ; USERPUT-RESTORE (2026-12-01): the saved
        ld    hl,USTATE         ; state carries _userPut (0 / 1) in bit 0,
        or    (hl)              ; as cutSceneData[0] = _userState |
        inc   hl                ; (_userPut ? 16 : 0) (USTATE holds only
        ld    (hl),a            ; 0xE0; CUT_UST = USTATE + 1)
        xor   a
        ld    (USERPUT),a       ; userPut = 0, the cursor goes off
        ld    (CURST),a
        call  ust_seti          ; the interface off (A = 0: setUserState(0x0F))
        call  reset_sentence    ; o2_cutscene's resetSentence
        jp    freeze_scripts    ; every other slot freezes; the executing
                                ; slot is exempt (CURSLOT is its &status)
; cursorCommand's setUserState (BC = the cmd word; the harness copy's
; model - v1ops.cursor_command - plus the interface part first).  The
; cursor and the freeze parts are independent (ScummVM setUserState):
; 0x0100 / 0x0900 freeze or unfreeze with no SET_CURSOR (CURSOR-FREEZE,
; scripts 15 / 69, rooms 17 / 19 - the freeze was skipped).
cursor_f:
        ld    a,b
        call  ust_set
        ld    a,b
        and   0x02              ; SET_CURSOR
        jr    z,cfu_fz          ; CURSOR-FREEZE: the freeze is independent
        ld    a,b
        and   0x10              ; CURSOR_ON
        jr    z,cfu_set           ; A = 0
        ld    a,1
cfu_set:
        ld    (USERPUT),a
        ld    (CURST),a
cfu_fz: ld    a,b
        and   0x01              ; SET_FREEZE
        ret   z
        ld    a,b
        and   0x08              ; FREEZE_ON
        jp    nz,freeze_scripts
        jp    unfreeze_scripts
; h_endcut's tail (fx_code, the route block): every slot unfreezes,
; userPut / the cursor back to their value at the cutscene (USERPUT-
; RESTORE: o2_endCutscene's setUserState(cutSceneData[0] | SET_IFACE |
; SET_CURSOR | SET_FREEZE) - CURSOR_ON = the saved bit 0x10; it was always
; 1), and the interface the cutscene hid comes back.
ust_end:
        call  unfreeze_scripts
        ld    hl,CUT_UST
        ld    a,(hl)
        and   1                 ; the saved _userPut
        ld    (USERPUT),a
        ld    (CURST),a
        ld    a,(hl)
        jr    ust_seti          ; setUserState(saved | SET_IFACE): 0xE0 kept
; The pass tail's three band redraws (REDRAW-ON-CHANGE, bank 5 - paged in
; here), each only while USTATE has its bit (ScummVM drawSentence /
; redrawVerbs / redrawV2Inventory); a band that is off is cleared once,
; when marked dirty (its rows written with spaces, as sentence_render
; clears row 18).
rd_bands:
        ld    a,(USTATE)
        and   0x20
        jr    z,rb_s_off
        ld    c,1
        call  rb_shown
        call  rd_sentence
        jr    rb_verbs
rb_s_off:
        ld    bc,0x0101         ; B = 1 row, C = the RD_DIRTY bit
        ld    d,18
        call  rd_off
rb_verbs:
        ld    a,(USTATE)
        and   0x80
        jr    z,rb_v_off
        ld    c,2
        call  rb_shown
        call  rd_verbs
        jr    rb_inv
rb_v_off:
        ld    bc,0x0302
        ld    d,19
        call  rd_off
rb_inv:
        ld    a,(USTATE)
        and   0x40
        jr    z,rb_i_off
        ld    c,4
        call  rb_shown
        jp    rd_inventory
rb_i_off:
        ld    bc,0x0304
        ld    d,22
; USERSTATE-COST: an off band is cleared only when marked dirty AND it may
; hold text (RD_SHOWN) - a band copy leaves the bands blank, so the intro
; (all off) clears nothing after each render.
rd_off:
        ld    a,c
        push  bc
        push  de
        call  rd_take
        pop   de
        pop   bc
        ret   z
        ld    a,(RD_SHOWN)
        and   c
        ret   z                 ; already blank
        ld    a,c
        cpl
        ld    e,a
        ld    a,(RD_SHOWN)
        and   e
        ld    (RD_SHOWN),a
rdo_row:
        push  bc
        push  de
        ld    hl,v_spaces
        ld    e,0
        ld    c,3
        call  draw_text
        pop   de
        pop   bc
        inc   d
        djnz  rdo_row
        ret
; C = a band's bit: it is on, so it may hold text from now on.
rb_shown:
        ld    a,(RD_SHOWN)
        or    c
        ld    (RD_SHOWN),a
        ret
; ACTOR-MASK (2026-11-22): the room's depth mask into RAM bank 4, in the
; render's staging state (RES staged): the mask map (one byte per cell,
; decodeV1Gfx at header word 0x10) and the mask characters (header word 0x12
; -> [u16 length + 8][decodeV1Gfx data], the reference's GdiV1::roomChanged).
rr_mask:
        ld    hl,(RES+0x10)
        ld    de,RES
        add   hl,de
        ld    de,MASKMAP
        call  map_len
        call  decode_v1
        ld    hl,(RES+0x12)
        ld    de,RES
        add   hl,de
        ld    c,(hl)
        inc   hl
        ld    b,(hl)
        inc   hl
        push  hl
        ld    hl,-8                ; the stored length is 8 too big
        add   hl,bc
        ld    b,h
        ld    c,l
        pop   hl
        ld    de,MASKCHR
        jp    decode_v1
cam_end:
        ent
cam_len         equ   cam_end-cam_start
DIRCODE         equ   CAMCODE + cam_len       ; STEP5D: the room directory
        assert CAMCODE + cam_len <= 0xB2A0      ; block 2's freed RAM (2b; B200-RAM: to COMMON)
        assert SPR_FRM < CAMCODE
 endif
        assert OBJ_TMP + OBJ_TMP_MAX <= 0x8000   ; inside bank 4's window
        assert OC_BASE + 2 == 0x8000             ; PERF-DEC: the tags at its top
        assert CHARMAP + 2048 <= COMMON                   ; the charset map (block 2)
        assert PICMAP == RES + 0x1E00                     ; SCROLL-ROOMS 2b: bank 4 - after
        assert COLMAP == PICMAP + 1920                    ; the staged resource (mkbank1:
        assert COLMAP + 1920 <= OBJ_TMP                   ; <= 0x1E00), below OBJ_TMP
        assert (FL & 0xFF) == 0xF0
        assert (FR & 0xFF) == 0xC0
        assert (FL >> 8) == (FR >> 8)
        assert (SCRB >> 8) == (FL >> 8)
 endif

; ============================================================ the interpreter
; src/v2interp.asm's verified code.  The bundle now copies to SCRIPT (0x9740)
; instead of 0xC000 - the screen lives there now - so the slot-pc base in
; start_slot and the dispatch bounds check follow it, and h_loadroom calls the
; renderer after the entry script.  Nothing else changed.

main_src:
        disp  MAIN

main:
 if     RENDER_EN
        call  boot_rom_init       ; MAIN-SPACE (2026-11-20): runs in place in
                                  ; ROM bank 0 (mapped at this point)
 else
 if     RENDER_EN
        ; the RMR2 bookkeeping (FULLCART-SCRIPT-STORAGE gate 1): the normal
        ; mapping is CART BANK 1 + ASIC visible (0xB9) - bank 1 carries the
        ; IM1 vector stub; bank-0 data readers page bank 0 in (b0_in).  The
        ; boot still runs on bank 0 (0xB8) until its first base restore.
        ld    a,0xB8
        ld    (RMR2_LIVE),a
        ld    a,0xB9
        ld    (RMR2_BASE),a
        xor   a
        ld    (B0_CNT),a
        ld    hl,0
        ld    (SCHED_I),hl        ; the input schedule starts at its head
        ld    (TIMEACC),hl        ; PASS-PACING: no time yet, and no pacing
        ld    (DCSR_SH),a         ; IRQ-DISPATCH: no DMA channel enabled
        ld    (DCSR_LAST),a
        ld    (DMA_IRQ_N),hl
        ld    (DMA_VARS+3),a      ; MUSIC-DMA: aymusdma's DMA_MODE = 0
        ld    (NEXT_HALF),a
        ld    (BLOOPS),hl
        ld    (GM_TBBLK),hl       ; the table's base: offset 0
        ld    (GM_TBBLK+2),a
        ld    a,0xFF
        ld    (GM_TRACK),a        ; no track
        ld    a,MRER_M0
        ld    (MRER_LIVE),a
        ld    a,0x80              ; GATE B: the window shows cart page 0
        ld    (UROM_LIVE),a       ; until a room selects its own
        ld    a,0xC0
        ld    (CFG_LIVE),a
        ld    a,16
        ld    (GM_POLLCNT),a
        ld    a,0xA0
        ld    (GM_RRMR2),a
        ld    a,0xC4
        ld    (GM_RCFG),a
        ld    a,7
        ld    (RD_DIRTY),a        ; REDRAW-ON-CHANGE: draw all three first
        xor   a
        ld    (RR_BLANK),a        ; PLAY-GLITCH
        xor   a
        ld    (GM_ARM),a          ; GATE3-IRQ: no arm pending
        ld    (DMAT_ARM),a
        ld    (GM_SKIP),a         ; NO-DMA-INT
        ld    (PACE_ON),a         ; until the split interrupt runs (A = 0)
        ld    (SF_SYNC),a         ; SPLIT-SYNC (power-on RAM is random)
        ld    (REFILL_REST),a     ; REFILL-BUDGET (A = 0)
        ld    (CAM_X),a           ; SCROLL-ROOMS 2c: the camera at the left
 ifdef  PLAYABLE
        ld    (BB_COVER),a        ; INTRO-SYNC H4 (power-on RAM is random)
 endif
        ld    (CAM_W),a           ; SCROLL-ROOMS 3: no room yet, normal mode
        ld    (CAM_MODE),a
        ld    (CAM_MTA),a
        ld    (CAM_CUR),a
        ld    (USTATE),a          ; USERSTATE: the interface off (the engine's
        ld    (CUT_UST),a         ; _userState starts 0)
        ld    a,7                 ; USERSTATE-COST: the bands may hold text
        ld    (RD_SHOWN),a
        xor   a
 endif
        ld    hl,VARS
        ld    de,VARS+1
        ld    bc,511
        ld    (hl),0
        ldir
        ld    hl,SLOTS            ; slot records (80 x 4) and the delay
        ld    de,SLOTS+1          ; countdowns (80 x 4) are contiguous:
        ld    bc,639              ; zero both in one sweep
        ld    (hl),0
        ldir
        ld    hl,obj_init         ; OBJ-775: the object owner/state table
        ld    de,OBJTAB           ; from ROM (00.LFL's 775 packed bytes -
        ld    bc,OBJ_N            ; the boot state's tags 3/4 are the same
        ldir                      ; values for ids < 256, mkobjinit.py)
        ld    hl,COSTUMES
        ld    de,COSTUMES+1
        ld    bc,31
        ld    (hl),0
        ldir
        call  apply_boot_state      ; the engine's real initial state, dumped
                                    ; from the reference engine at script 1's
                                    ; start (tools/mkbootstate.py) - replaces
                                    ; the old hand-tuned pokes
 endif
        ; --- Stage D state: zero the message model, the sounds, the actor
        ; table.  Under RENDER_EN=1 this state lives in bank 5; page it in
        ; for the init (ibank_in/out are no-ops under RENDER_EN=0).
        ; --- the interaction model -> bank 5.  The source lives in CART BANK 4
        ; (tools/extract_bank5.py, 2026-11-20 - it was bank 1, which filled up);
        ; page bank 4 in at 0x0000 (RMR2 0xA4, ASIC hidden) alongside bank 5 at
        ; 0x4000 (config 5), then copy the four blobs using the pointer table at
        ; bank4 0x3FF0 ([off,len] x 4).  This runs HERE in main init (block 2,
        ; 0x8000-0xBFFF) - NOT in the boot code at 0x0000-0x3FFF: RMR2 0xA1
        ; re-maps 0x0000 to bank 1, so the boot code's own next fetch would read
        ; the bundle.  Interrupts are still off from the boot code's di.
 if     RENDER_EN
        ld    a,0xC5               ; config 5: bank 5 at 0x4000-0x7FFF
        ld    bc,GA_PORT
        out   (c),a
        ld    a,0xA4               ; RMR2: cart bank 4 at 0x0000, ASIC hidden
        out   (c),a
        ld    hl,0x3FF0            ; the fsrc entry
        ld    e,(hl)
        inc   hl
        ld    d,(hl)
        inc   hl
        ld    c,(hl)
        inc   hl
        ld    b,(hl)               ; BC = len, DE = source offset
        ex    de,hl                ; HL = the source (bank 1)
        ld    de,IBANK
        ldir
        ld    hl,0x3FF4            ; the sd_code entry
        ld    e,(hl)
        inc   hl
        ld    d,(hl)
        inc   hl
        ld    c,(hl)
        inc   hl
        ld    b,(hl)
        ex    de,hl
        ld    de,SD_CODE
        ldir
        ld    hl,0x3FF8            ; the sd_data entry
        ld    e,(hl)
        inc   hl
        ld    d,(hl)
        inc   hl
        ld    c,(hl)
        inc   hl
        ld    b,(hl)
        ex    de,hl
        ld    de,SD_DATA
        ldir
        ld    hl,0x3FFC            ; the route entry
        ld    e,(hl)
        inc   hl
        ld    d,(hl)
        inc   hl
        ld    c,(hl)
        inc   hl
        ld    b,(hl)
        ex    de,hl
        ld    de,SD_DISP
        ldir
 ifndef PLAYABLE
        ld    hl,0x3FEC            ; STEP5D: the room directory entry
        ld    e,(hl)
        inc   hl
        ld    d,(hl)
        inc   hl
        ld    c,(hl)
        inc   hl
        ld    b,(hl)
        ex    de,hl
        ld    de,DIRCODE
        ldir
        call  dlg_boot             ; DIALOGUE: its blob (the copy routine
                                   ; rides in the directory blob - main is full)
 endif
        ; ACTOR-SYS: the actor page (cart page ACT_PAGE, upper-ROM window)
        ; -> ACT_B2 and base block 1, when its signature is there
        xor   a
        ld    (ACT_READY),a
        ld    a,0xC0               ; config 0 (block 1 at 0x4000 with the
        ld    bc,GA_PORT           ; ASIC hidden: RMR2 0xA4 is in force)
        out   (c),a
        ld    a,MRER_M1            ; the upper-ROM window on
        out   (c),a
        ld    a,0x80+ACT_PAGE
        ld    b,0xDF
        out   (c),a
        ld    hl,(0xC000)
        ld    de,0x4341            ; "AC"
        or    a
        sbc   hl,de
        jr    nz,act_nopage
        ld    hl,0xC008
        ld    de,ACT_B2
        ld    bc,(0xC002)
        ldir
        ld    de,ACT_CORE
        ld    bc,(0xC004)
        ldir
        ld    de,SLOT_BASE
        ld    bc,(0xC006)
        ldir
 ifdef  PLAYABLE
        ld    de,SNDCODE           ; BANK4-FULL (2026-11-23): the sound blob
        ld    bc,snd_len_          ; rides in the actor page now, after the
        ldir                       ; slot (extract_bank5.py)
        ld    de,DIRCODE           ; BANK4-FULL 2: the room directory too
        ld    bc,dir_len           ; (its dlg_boot runs after this block)
        ldir
 endif
        ld    hl,AC_MASKMAP        ; the mask copy, the slot's space, the
        ld    de,AC_MASKMAP+1      ; variables, the picture: one clear
        ld    bc,0x8000-AC_MASKMAP-1   ; (BANK4-FULL: the two clears merged;
        ld    (hl),0               ; the slot's space 0x6B00-0x78FF is
        ldir                       ; cleared too - harmless at boot)
        ld    a,1
        ld    (ACT_READY),a
act_nopage:
        ld    a,0x80               ; the window back on page 0, then off
        ld    b,0xDF
        out   (c),a
 ifdef  PLAYABLE
        call  dlg_boot             ; BANK4-FULL 2: the dialogue blob (bank 4
 endif                             ; still at 0x0000), the directory now in
        ld    a,MRER_M1|0x08
        ld    bc,GA_PORT
        out   (c),a
        ld    a,0xC0               ; config 0: back to the display/work map
        ld    bc,GA_PORT
        out   (c),a
        ld    a,0xB8               ; RMR2: cart bank 0 at 0x0000, ASIC visible
        ld    bc,GA_PORT
        out   (c),a
 endif
 if     RENDER_EN
        call  ibank_in            ; MAIN-SPACE: the bank-5 part of the boot
        call  boot_b5_init        ; (src/fullcart_b5.inc) - interrupts are
        call  ibank_out_di        ; still off here (IM0-BOOT: and stay off -
                                  ; ibank_out's ei enabled them, in IM 0)
 else
        call  ibank_in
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
        call  ibank_out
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
 if     RENDER_EN
        ; the bank-5 interaction tables start zeroed (uninitialised CPC RAM
        ; reads 0xFF and every counter here would look saturated)
        call  ibank_in
        ld    hl,SENTQ
        ld    bc,OBJIDH+OBJMAX-SENTQ ; SENTQ .. OBJIDH's end (bank 5, INV-80)
sfz_loop:
        ld    (hl),0
        inc   hl
        dec   bc
        ld    a,b
        or    c
        jr    nz,sfz_loop
        call  ibank_out
 else
        ; Stage F: the interaction state starts zeroed (uninitialised CPC
        ; RAM reads 0xFF and every counter here would look saturated) and
        ; the baked input schedule copies in from bank 1 (selected below).
        ld    hl,FRFLAGS
        ld    bc,0x0410           ; FRFLAGS .. SCHED_I's end (0xB900+0x410)
sfz_loop:
        ld    (hl),0
        inc   hl
        dec   bc
        ld    a,b
        or    c
        jr    nz,sfz_loop
 endif
 endif

        ld    a,0x80          ; GATE B: the upper-ROM page select (page 0 until
        ld    b,0xDF          ; a room's own), before the window opens
        out   (c),a
        ld    a,MRER_M0       ; mrer: mode 0, lower ROM on (cart window); the
        ld    bc,GA_PORT      ; upper-ROM window on in the full cart (GATE B)
        out   (c),a
 if     RENDER_EN
        di                        ; the bundle copy pages bank 1 in at 0x0000,
                                  ; hiding the bank-0 interrupt vector (0x0038);
                                  ; ibank_out's ei re-enabled interrupts, so a
                                  ; CRTC interrupt mid-copy would fetch 0x0038
                                  ; from the bundle and crash.  Keep them off
                                  ; until the renderer arms the raster split.
        ; FULLCART-SCRIPT-STORAGE gate 2: no copy - the normal mapping
        ; (cart bank 1, which carries the IM1 vector stub) makes the bundle
        ; readable in place at SBASE.
        ld    a,(RMR2_BASE)        ; the normal mapping
        call  rm_set
 else
        ; Stage F: the bundle is read IN PLACE from cartridge bank 1 - the
        ; harness never renders, so no staging state ever hides the 0x0000
        ; window and bank 1 stays selected for the whole run.  The 3.9K the
        ; RAM copy used to occupy is freed for the interpreter's growth.
        ; 0xA1, not 0xB9: the ASIC page stays HIDDEN for the run, so the
        ; fx_code block at XMAIN (0x4000) is visible (the harness touches
        ; no ASIC register after this point - no render, no interrupts).
        ld    a,0xA1
        ld    bc,GA_PORT
        out   (c),a
        ; the baked input schedule copies from bank 1 into SCHED_T (the
        ; harness-only apply_schedule reads it from RAM every pass)
        ld    hl,SCHED_OFF        ; an absolute bank-1 offset (window base 0)
        ld    de,SCHED_T
        ld    bc,SCHED_LEN
        ldir
 endif

        ld    a,(SBASE)           ; the bundle's boot script id
        ld    c,a
        call  start_script_inline ; runScript(boot) inline, like the engine's
                                    ; start at boot (v1ref.main: start_script
                                    ; runs it before the first tick)

sched:
        ; The pass counter increments at the pass END (before the liveness
        ; scan), so the FIRST pass runs with TICKS = 0 - the engine's pass
        ; numbering (the trace's [MSGTRACE] p0 is the first scummLoop pass)
        ; and v1ref.tick's pass_no (incremented as tick()'s LAST line,
        ; read by apply_schedule mid-pass).  Counting at the ENTRY made
        ; every machine pass N carry the engine's pass N-1 dispatches: the
        ; pass-anchored schedule events fired one pass early in game-state
        ; terms and script 122's title wait exited one iteration early
        ; ([playF] element 10,137; HYPOTHESES.md, the diagF3/diagF4 proof).
        ; --- decreaseScriptDelay(delta): delta = max(var 25, 1) per pass.
        ; The engine's decreaseScriptDelay runs before the script pass each
        ; frame, so a slot whose countdown expires in the sweep dispatches in
        ; this same pass.  The countdown is kept in RAW jiffies and the sweep
        ; subtracts the per-pass delta, VAR_TIMER_NEXT (var 25, clamped >= 1)
        ; - measured from the play trace: Zak's own scripts write var 25 = 6,
        ; so delay(300) lasts 50 passes.  This supersedes the old jiffies*5
        ; 50 Hz compensation (owner sign-off, 2026-11-16); the reference runs
        ; the same measured model.
        ld    a,(VARS+50)         ; var 25 low
        ld    c,a
        ld    a,(VARS+51)         ; var 25 high
        ld    b,a
        or    c
        jr    nz,ds_have
        ld    c,1                 ; delta = max(var 25, 1)
        ld    b,0
ds_have:
        ld    (ds_delta),bc
 if     RENDER_EN
        call  pace_wait           ; PASS-PACING: max(var 25, 1) jiffies/pass
 endif
        ld    ix,DELAYS
        ld    de,SLOTS+1
        ld    a,NUM_SLOTS
        ld    (ds_cnt),a
dsweep_loop:
        ld    a,(de)
        and   0x7F
        cp    2               ; only a slot paused on a delay counts down -
        jr    nz,dsweep_step  ; gating on the status, not the countdown,
        ; a FROZEN paused slot (freezeScripts' 0x80, the machine's status bit
        ; 6) does not count down either: the engine's decreaseScriptDelay
        ; tests the exact ssPaused byte, and a frozen slot's status is
        ; ssPaused|0x80
        ld    a,(de)
        and   FROZEN
        jr    nz,dsweep_step
        ld    a,(ds_delta)    ; because a countdown that lands exactly on
        ld    c,a             ; zero is still pending (one sweep from
        ld    a,(ds_delta+1)  ; underflow) and must not read as empty
        ld    b,a
        ld    a,(ix+0)
        sub   c
        ld    (ix+0),a
        ld    a,(ix+1)
        sbc   a,b
        ld    (ix+1),a
        ld    a,(ix+2)
        sbc   a,0
        ld    (ix+2),a
        ld    a,(ix+3)
        sbc   a,0
        jr    c,dsweep_expired
        ld    (ix+3),a
        jr    dsweep_step
dsweep_expired:
        xor   a
        ld    (ix+0),a
        ld    (ix+1),a
        ld    (ix+2),a
        ld    (ix+3),a
        ld    a,(de)
        and   WHERE_ROOM          ; resume: keep the where bit, clear the
        or    1                   ; pause - status becomes running again
        ld    (de),a
dsweep_step:
        push  bc
        ld    bc,4
        add   ix,bc             ; countdown pointer += 4 (16-bit)
        push  de
        pop   hl
        add   hl,bc             ; status pointer += 4 - a 16-bit add: the old
        ex    de,hl             ; inc e x4 wrapped E at 0x100, so slots 64+
        pop   bc                ; re-visited slots 0-15's status bytes with
        ld    a,(ds_cnt)        ; the wrong countdowns (slot 1's status 2
        dec   a                 ; paired with slot 65's zero countdown
        ld    (ds_cnt),a        ; resumed the slot after one pass)
        jp    nz,dsweep_loop

        call  ibank_in
        ; --- the message timer, then displayDialog (v<=3: BEFORE the script
        ; pass): talk_delay -= delta (clamped >= 0), displayDialog runs, and
        ; VAR_HAVE_MSG (var 3) mirrors the message state.  MSG_* and
        ; display_dialog live in Stage D (bank 5 under RENDER_EN=1).
        ld    a,(ds_delta)
        ld    c,a
        ld    a,(ds_delta+1)
        ld    b,a
        ld    hl,(MSG_TALKDEL)
        or    a
        sbc   hl,bc
        jr    nc,msw_store
        ld    hl,0
msw_store:
        ld    (MSG_TALKDEL),hl
 if     RENDER_EN
        call  dd_pass             ; WAKE-DIALOGUE: the string's page first
 else
        call  display_dialog
 endif
        ld    a,(MSG_HAVE)
        ld    (VARS+6),a        ; var 3 = VAR_HAVE_MSG
        call  ibank_out
 if     !RENDER_EN
        ; --- Stage F: the ZAKINPUT schedule, then processInput - the
        ; engine's per-pass order (v1ref.tick: apply_schedule runs AFTER
        ; displayDialog and BEFORE updateScummVars' vars 30/31)
        call  apply_schedule
        ; (no keyboard_scan here, 2026-11-20: the harness's port-B read
        ; produced phantom arrows - the [playF] value check, H2.  Replay
        ; input comes from the schedule.)
        call  process_input
        call  update_scumm_vars  ; vars 30/31 (the harness-only body lives
 endif                          ; in the Stage F block)
 if     RENDER_EN
        ; PER-FRAME INPUT (2026-11-21): the keyboard / pad scan runs once per
        ; FRAME from the verbs split's interrupt (input_tick); clicks latch
        ; in LBTN/RBTN until process_input below takes them
        call  ibank_in          ; the baked input schedule (apply_schedule,
        call  apply_schedule    ; bank 5; the table is read in place from
        call  ibank_out         ; bank 1): a replay's synthetic user; the
                                ; game carts carry the bare terminator
        call  process_input     ; clip + clicks + var 39 (engine-verified logic)
        call  ibank_in          ; update_scumm_vars lives in the fsrc block
        call  update_scumm_vars ; (bank 5): vars 30/31, the virtual mouse -
        call  cam_vars          ; SCROLL-ROOMS 3: var 2, var 30 + the window
        call  ibank_out         ; never called here before 2026-11-20, so the
                                ; input script read a stale 0
        ; (the crosshair sprite follows the cursor per frame: input_tick)
 endif
        ; --- runAllScripts: slots in index order, each running instructions
        ; until it yields (breakHere/waitFor*/delay) or dies - the measured
        ; run-until-yield scheduling, not one instruction per pass.
        ld    hl,SLOTS+4          ; slot 1's record (slot 0 is never used)
        ld    a,NUM_SLOTS-1
        ld    (ds_cnt),a
rs_next:
        ld    a,(hl)              ; id at record+0
        or    a
        jr    z,rs_step           ; dead: HL stays on the record start
        inc   hl                  ; status at record+1
        ld    a,(hl)
        and   FROZEN              ; a frozen slot (freezeScripts' 0x80) is
        jp    nz,rs_step2         ; skipped entirely
        ld    a,(hl)
        and   0x7F
        dec   a                   ; running (1) dispatches; dead (0) and
        jp    nz,rs_step2         ; paused (2) do not (the sweep resumes 2)
        ld    (CURSLOT),hl        ; CURSLOT = &status
 if     RENDER_EN
 ifdef  PLAYABLE
        push  hl                  ; IBUF-CACHE: this slot's inventory code
        ld    hl,ivc_b1           ; back in IBUF if another object's took
        call  snd_b1              ; it (snd_b1 leaves bank 5 in: the normal
        call  ibank_out           ; mapping back) - BEFORE cur_page_in, which
        pop   hl                  ; snd_b1's ROM mapping would undo
 endif
        call  cur_page_in         ; GATE B step 4: this slot's script page
 endif
        inc   hl                  ; &pc_lo
        ld    e,(hl)
        inc   hl                  ; &pc_hi
        ld    d,(hl)              ; DE = the slot's pc VALUE
        push  de
        pop   ix                  ; IX = the pc, exactly like start_script_inline
        call  run_until_yield
        dec   hl                  ; back to the record start (HL = record+3)
        dec   hl
        dec   hl
        jr    rs_step
rs_step2:
        dec   hl                  ; skip path: record+1 -> record start
rs_step:
        ld    b,4
rs_step3:
        inc   hl
        djnz  rs_step3
        ld    a,(ds_cnt)
        dec   a
        ld    (ds_cnt),a
        jp    nz,rs_next

        call  ibank_in
        ; (the password load's re-render request - RRFLAG - went with the
        ; passwords: SAVE-PLAN; the disk / PicoGX loads redraw themselves)
        ; --- checkExecVerbs then checkAndRunSentenceScript (scummLoop,
        ; v<7): AFTER the scripts of the same pass, BEFORE walkActors -
        ; the measured order (v1ref.tick).  The two calls were MISSING
        ; from the per-pass sequence: the input script 4 and the sentence
        ; script 2 never started (the [playF] element-10,464 divergence -
        ; the engine started script 4 from checkExecVerbs at the key pass
        ; and the machine's slot table never showed an id04 slot).
        call  check_exec_verbs
        call  check_and_run_sentence_script
 if     RENDER_EN
        call  rd_bands          ; USERSTATE: the live sentence line (vars
                                ; 26-28), verb grid (VERBTAB, script 19)
                                ; and inventory (find_inventory), each
                                ; while the interface shows it
                                ; (REDRAW-ON-CHANGE: each only when its
                                ; inputs changed or its band was overwritten)
 ifdef  PLAYABLE
        call  bb_objredraw      ; ZOOM-SWAP: a large one behind a frozen view
 else
        call  rr_objredraw      ; GFX-GLITCH step 2: the room band again
 endif
        call  ibank_in          ; when an object's state changed (NESTED-B5:
                                ; it leaves config 0)
 endif
        ; --- walkActors (scummLoop, AFTER the scripts of the same pass):
        ; every actor whose room is the current room advances one step - only
        ; when a room is loaded (the engine skips walkActors in room 0).
        ld    a,(CURRENT_ROOM)
        or    a
        jr    z,wa_end
        ld    a,1               ; actors 1..12, in number order
wa_next:
        push  af
        call  actor_rec         ; HL = &record (A preserved)
        ld    c,(hl)            ; the actor's room
        ld    a,(CURRENT_ROOM)
        cp    c
        jr    nz,wa_skip
        push  hl
        pop   de
        call  walk_actor
wa_skip:
        pop   af
        inc   a
        cp    13
        jr    nz,wa_next
wa_end:
 if     RENDER_EN
        call  cam_pass          ; SCROLL-ROOMS 3: moveCamera + the display
 endif
        call  ibank_out

        ; the pass just finished: count it (v1ref.tick's pass_no += 1 is
        ; tick()'s last line).  BEFORE the liveness scan, so a pass that
        ; kills its last slot is still counted - same as the reference.
        ld    hl,(TICKS)
        inc   hl
        ld    (TICKS),hl
 ifdef  SPEEDMETER
        call  b0_in               ; SOUND-SLOW: the hardware speed meter
        call  sm_pass             ; (cart page 0, next to font8; the main
        call  b0_out              ; block is full to the byte with it)
 endif
        ; --- the machine lives while any slot is running or paused
        ld    hl,SLOTS+1
        ld    b,NUM_SLOTS
ad_scan:
        ld    a,(hl)
        and   0x7F
        jr    nz,s_tick
        inc   hl
        inc   hl
        inc   hl
        inc   hl
        djnz  ad_scan
        jr    all_done
s_tick:
        jp    sched               ; the slot lives - the next pass (TICKS
                                    ; counted at the pass end, above)

all_done:
        ld    a,0xAA
        ld    (DONE_FLAG),a
halt:
        jr    halt

 if     RENDER_EN
; PASS-PACING (2026-11-20): ScummEngine::waitForTimer(delta * 4) for SCUMM
; v1/v2 - a pass starts max(var 25, 1) jiffies (1/60 s) after the previous
; pass's SCHEDULED start: TIMEACC counts 1/300 s (the frame interrupt adds
; 6 per 1/50 s), T = 5 * delta.  On time: wait until TIMEACC >= T, then
; TIMEACC -= T (the overshoot carries, like ScummVM's _lastWaitTime =
; the expected end).  Late (TIMEACC >= T already): no wait and TIMEACC = 0
; - no catch-up burst (ScummVM: msecDelay 0, endTime = now).  Off until the
; frame interrupt runs (PACE_ON; the boot's inline run must not wait).
; BC = delta.  Clobbers AF, DE, HL.
pace_wait:
        ld    a,(PACE_ON)
        or    a
        ret   z
        ld    h,b
        ld    l,c
        add   hl,hl
        add   hl,hl
        add   hl,bc               ; HL = 5 * delta
        ex    de,hl               ; DE = T
        di
        ld    hl,(TIMEACC)
        ei
        or    a
        sbc   hl,de
        jr    c,pw_wait
        jp    pace_late           ; late (INTRO-SNORE: the render block)
pw_wait:
        halt                      ; until the next interrupt
        di
        ld    hl,(TIMEACC)
        ei
        or    a
        sbc   hl,de
        jr    c,pw_wait
        di
        ld    hl,(TIMEACC)
        or    a
        sbc   hl,de
        ld    (TIMEACC),hl        ; on time: keep the overshoot
        ei
        ret
 endif

 if     RENDER_EN
; NO-DMA-INT (2026-11-21): the DMA channels raise no interrupt - every
; interrupt is a raster split.  The music ring (DMA 0) is refilled from
; at_verbs once a frame: it is armed there (a 300-line lead puts each half's
; end ~11 lines before this point, every frame after), so the half that
; ended just before is refilled here, with a whole frame to spare before it
; plays again.  Renders keep interrupts on, so this runs through them too.
; at_verbs calls it (the ASIC visible; the handler saved AF BC DE HL).
gm_verbs_tick:
        ld    a,(GM_ARM)          ; an arm requested: count down - arming on
        or    a                   ; the SECOND at_verbs keeps a late handler
        jr    z,gvt_run           ; (the requester's di) from shifting the
        dec   a                   ; DMA phase
        ld    (GM_ARM),a
        ret   nz
        call  gm_dma0_arm
gvt_armed:
        ld    a,1
        ld    (GM_SKIP),a         ; the next at_verbs: no half has ended yet
        xor   a
        ld    (NEXT_HALF),a
        ld    hl,0
        ld    (BLOOPS),hl
        ret
gvt_run:
        ld    a,(DCSR_SH)
        rrca
        ret   nc                  ; no track playing
        ld    a,(GM_SKIP)
        or    a
        jr    z,gvt_fill
        xor   a
        ld    (GM_SKIP),a
        ret
gvt_fill:
        push  ix
        push  iy
        ; MUSIC-HALF H12 (2026-11-22): the refill runs INTERRUPTIBLE - the
        ; whole half (6 slots) here, with interrupts on, so at_spr / at_room
        ; nest into it and are never delayed past their split (a delayed
        ; room handler missed its resync line, halted a whole frame and
        ; NEXT_HALF then refilled the half the DMA was playing: a torn word
        ; = INT+STOP, the music stopped).  The half replays ~312 lines after
        ; it ended; the worst refill ends ~line 60 of the next frame.
        ; A nested handler exits to RMR2_LIVE: the player's mapping (cart
        ; bank 0, the ASIC hidden) while the refill runs.
        ld    hl,RMR2_LIVE
        ld    a,(hl)
        push  af
        ld    (hl),0xA0
        call  gm_ctx_in
        ld    a,(NEXT_HALF)       ; the half that ended ~11 lines ago
        ei
 ifdef  PLAYABLE
        call  fill_disp           ; SFX-DOS: the music's or an effect's
 else
        call  dma_fill_half
 endif
        di
        pop   af
        ld    (RMR2_LIVE),a       ; (REFILL_REST: unused since H12)
        call  gm_ctx_out
        pop   iy
        pop   ix
gvt_filled:                       ; ([budget]'s refill end)
        ld    a,(NEXT_HALF)
        xor   1
        ld    (NEXT_HALF),a
        ret   nz                  ; that was half A
        ld    hl,(BLOOPS)         ; half B: one ring pass done
        inc   hl
        ld    (BLOOPS),hl
        ld    de,4032             ; REPEAT 4095: the 4,096th pass ends in
        or    a                   ; STOP - restart the ring at this same
        sbc   hl,de               ; point (the phase kept; one frame's gap
        ret   c                   ; every ~161 s).  AIRPORT-HANG: 64 passes
                                  ; BEFORE the STOP - the count drifts from
                                  ; the DMA's; a stopped channel would be
                                  ; restarted past STOP by the interrupt's
                                  ; DCSR write (enables from DCSR_SH)
        call  gm_dma0_arm
        jr    gvt_armed

; The player's context: bank 5 at 0x4000 with the ASIC hidden, the
; upper-ROM window on (the mode bits kept).  gm_ctx_out: back to the
; mapping the interrupted code had (config CFG_LIVE, mrer MRER_LIVE); the
; RMR2 comes back at the handler's exit (RMR2_LIVE) - the ASIC visible
; here (the acknowledge / re-arm writes need it).  Clobber A, BC.
gm_ctx_in:
        ld    bc,GA_PORT
        ld    a,0xA0              ; cart bank 0 at 0x0000, ASIC hidden
        out   (c),a
        ld    a,0xC5              ; bank 5 at 0x4000
        out   (c),a
        ld    a,(MRER_LIVE)
        and   0xF7                ; bit 3 = 0: the upper-ROM window on
        out   (c),a
        ret
gm_ctx_out:
        ld    a,(UROM_LIVE)       ; GATE B: the room's page back in the window
        ld    b,0xDF              ; (mus_rd selected a music page)
        out   (c),a
        ld    bc,GA_PORT
        ld    a,(MRER_LIVE)
        out   (c),a
        ld    a,(CFG_LIVE)
        out   (c),a
        ld    a,(RMR2_LIVE)
        and   0x07
        or    0xB8                ; the ASIC visible (the handler's state)
        out   (c),a
        ret

; gm_dma0_arm: in the renderer block's tail (AIRPORT-HANG).

; A = the room just loaded -> its track (the PoC's room choice: 58 = the
; main theme, 46 = Hare Krishna; any other room: silence).  Restarts the
; music: DMA 0 stopped (the address written twice: 0x0000 then the ring -
; the "&0000" line marks a track start in MAME's log, [gamemus]), the
; silent start written straight to the PSG, the ring filled ahead, DMA 0
; armed.  Interrupts held off for the setup.
gm_music_select:
        ld    c,0
        cp    58
        jr    z,gms_have
        ld    c,2
        cp    46
        jr    z,gms_have
        ld    c,0xFF
gms_have:
        ld    a,(GM_TRACK)        ; PLAY-GLITCH (2026-11-21): the room asks for
        cp    c                   ; the track already playing (or about to be
        jr    nz,gms_new          ; armed) - keep it: no restart
        cp    0xFF
        ret   z                   ; (silence stays silence)
        ld    a,(GM_ARM)
        or    a
        ret   nz
        ld    a,(DCSR_SH)
        rrca
        ret   c
gms_new:
        di
        xor   a
        ld    (REFILL_REST),a     ; REFILL-BUDGET: no part of the old track left
        push  bc
        ld    bc,GA_PORT
        ld    a,(RMR2_LIVE)
        and   0x07
        or    0xB8
        out   (c),a               ; the ASIC visible
        xor   a
        ld    (GM_ARM),a          ; GATE3-IRQ: no pending arm of the old track
        ld    a,(DCSR_SH)         ; DRAWER-HANG (2026-11-24): the channel off
        and   0xFE                ; FIRST - an address written while it ran
        ld    (DCSR_SH),a         ; let it fetch past the ring's STOP (an
        ld    (ASIC_DCSR),a       ; uninitialised INT word: a DMA flag nothing
        ld    hl,0                ; acknowledges - an interrupt storm)
        ld    (ASIC_DMA0),hl      ; then the address (the track-start marker)
        pop   bc
        ld    a,c
        ld    (GM_TRACK),a
gm_started:                       ; ([gamemus]'s probe reads A = the track)
        cp    0xFF
        jr    z,gms_silence
        push  ix
        push  iy
        call  gm_ctx_in
        ; the track's u24 offset from the blob's table (1 + 3 x track)
        ld    ix,GM_TBBLK - MS_BASE
        ld    a,(GM_TRACK)
 ifdef  PLAYABLE
        or    a                   ; SFX-DOS: 0x80 + a sound = an effect
        jp    m,fx_begin          ; (src/fxplay.asm, set up in bank 5)
 endif
gs_music:                         ; (FX-PRERENDER: fx_begin's pre-rendered entry)
        ld    l,a
        add   a,a
        add   a,l                 ; 3 x track
        inc   a
        ld    l,a
        ld    h,0
        call  mus_rd
        ld    e,a
        inc   hl
        call  mus_rd
        ld    d,a
        inc   hl
        call  mus_rd
        ld    c,a
        ex    de,hl               ; C:HL = the track
 ifdef  PLAYABLE
        jp    mus_fills           ; KAZOO-START: mus_init, the ring and the
 else                             ; fills with interrupts on (sd_data.inc)
        call  mus_init            ; the silent start -> the PSG (DMA_MODE 0)
        call  dma_ring_init
        xor   a
        call  dma_fill_half
        ld    a,1
        call  dma_fill_half
 endif
gm_fill_done:                     ; (SFX-DOS: fx_begin joins here)
        xor   a
        ld    (NEXT_HALF),a
        ld    hl,0
        ld    (BLOOPS),hl
        call  gm_ctx_out
        ld    a,2                 ; NO-DMA-INT: armed by the second at_verbs
        ld    (GM_ARM),a
        pop   iy
        pop   ix
        jr    gms_out
gms_silence:
        ld    d,0                 ; no track: the PSG silent
gmsl_loop:
 ifdef  PLAYABLE
        ei                        ; KAZOO-START: a split may come between
        nop                       ; two writes (each sets port A up itself);
        di                        ; SFX-FLICKER: the NOP is the window - the
                                  ; Z80 takes an interrupt only after the
                                  ; instruction FOLLOWING ei (ei / di: none)
 endif
        ld    e,0
        ld    a,d
        cp    7
        jr    nz,gmsl_v
        ld    e,0x3F
gmsl_v:
        push  de
        ld    a,0x82              ; AY-STUCK (PAD-B A/B): PPI port A OUTPUT for
        ld    bc,0xF700           ; the silence only (ppi_ay_wr's tail and the
        out   (c),a               ; scan leave it an input; a real 8255 drops
                                  ; writes to an input port)
        call  ppi_ay_wr
        pop   de
        inc   d
        ld    a,d
        cp    14
        jr    nz,gmsl_loop
gms_out:
        ld    a,(RMR2_LIVE)
        ld    bc,GA_PORT
        out   (c),a
        ei
        ret

; REFILL-BUDGET: the rest of the half the verbs handler started (called
; from the room handler, after its switch and the input scan).
REFILL_REST     equ   0x94F5              ; 1 = a half's slots still to fill (rule (a))
; The player's ay_wr: the DMA output stage (src/aymusdma.inc).
ay_wr           equ   dma_ay_wr
; D = register, E = value straight to the PSG (the silent start / no
; track), then the keyboard-read state back (register 14, port A input) -
; the PoC music_tick's tail.  Clobbers A, BC.
ppi_ay_wr:
        ld    a,d
        ld    bc,0xF40E
        out   (c),a
        ld    a,0xC0
        ld    bc,0xF600
        out   (c),a
        xor   a
        out   (c),a
        ld    a,e
        ld    bc,0xF40E
        out   (c),a
        ld    a,0x80
        ld    bc,0xF600
        out   (c),a
        xor   a
        out   (c),a
        ld    a,14
        ld    bc,0xF40E
        out   (c),a
        ld    a,0xC0
        ld    bc,0xF600
        out   (c),a
        ld    a,0x92
        ld    bc,0xF700
        out   (c),a
        ret

 endif

; --- NESTED-B5 (2026-11-20): the nested runners for BANK-5 callers.  A
; nested run's last dispatch epilogue calls ibank_out (bank 5 out, the base
; mapping, ei); a bank-5 caller must get bank 5 back before its `ret` lands
; there - ibank_in's own `ret` returns to it in the bank-5 state (config 5,
; ASIC hidden, di).  Under RENDER_EN=0 ibank_in is a bare ret.
ssi_b5:
        call  start_script_inline
        jp    ibank_in
ruy_b5:
        call  run_until_yield
        jp    ibank_in
; h_chain's tail: the chained script runs inline, then the handler returns
; A = 0 (the parent continues - it is dead) in the normal mapping, from the
; main block (bank 5 may be out after the run; ibank_out is idempotent).
ssi_ret0:
        call  start_script_inline
        call  ibank_out
        xor   a
        ret

; --- run-until-yield: dispatch instructions until the slot yields or dies.
run_until_yield:
        push  hl
        ld    hl,(CURSLOT)
        dec   hl
        ld    a,(hl)              ; the slot's id byte at entry: the
        push  af                  ; identity snapshot (stack = nesting-safe)
ruy_loop:
        call  dispatch_one        ; A = 0: keep going; A != 0: yielded/died
        or    a
        jr    nz,ruy_yield
        ld    hl,(CURSLOT)        ; the vm may have DIED during the dispatch:
        ld    a,(hl)              ; a nested script's stopScript can kill its
        or    a                   ; own starter (script 108, started by 122,
        jr    z,ruy_dead          ; stops 122 mid-run).  The engine's parent
        dec   hl                  ; dies with it; the reference's in-flight
        ld    b,(hl)              ; slot DICT keeps its dead status through
        pop     af                ; reuse, the machine's fixed record does
        cp    b                   ; not - so a REUSED slot (the chain's child
        jr    nz,ruy_dead2        ; in the parent's slot, or a later start
        push  af                  ; like script 5 in 122's) is detected by
        jr    ruy_loop            ; identity: snapshot id != occupant id
ruy_yield:
        pop     de                ; drop the snapshot; A = the verdict
        pop     hl
        ret
ruy_dead:
        pop     de                ; drop the snapshot
 ifndef PLAYABLE
        ld    a,1                 ; terminated: callers treat nonzero like
        pop     hl                ; a yield/stop
        ret
 endif                            ; BANK-STAY: PLAYABLE goes on in ruy_dead2
ruy_dead2:
 ifdef PLAYABLE
        call  ibank_out           ; BANK-STAY: after an inst_done (bank 5)
 endif
        ld    a,1                 ; the snapshot was popped by the check
        pop     hl
        ret

; --- one instruction of the slot at CURSLOT (IX = pc).  Returns A = 0 when
; the slot should continue (IX = the next instruction's pc), A != 0 when it
; yielded or died (the pc/status are already stored).  The handlers exit
; through inst_done (continue), yield_done (yield) or stop_current (die).
; --- trace_write: record IX in the active trace page ---------------------
; Double-buffered handshake with the MAME Lua drain: each page holds 127
; entries; when a page fills it is marked ready (TRREADY) and the writer
; flips to the other page.  If the other page has not been drained yet
; (TRREADY <> 0xFF) the writer WAITS for the drain - the old behaviour
; skipped the record and let the dispatch run untraced, which silently
; dropped entries whenever a page filled in the same frame quantum as its
; successor (measured: one lost breakHere dispatch in the room-58 replay).
; The Lua harness drains every frame (dumpplay.lua) or on the ready signal
; (dumpmerged.lua), so the wait ends within one frame quantum.  Every
; executed dispatch is recorded; the stream is complete by construction.
; Preserves all registers.
trace_write:
        push  de
        push  ix
        pop   de                  ; the entry = the dispatch pc
        call  trace_de
        pop   de
        ret
; DE = one 16-bit entry -> the active trace page (the handshake above).
; Preserves all registers.  Harness builds also record variable reads with
; it (trace_var, 2026-11-20: the value-aware replays).
trace_de:
 ifdef  PLAYABLE
        ret                       ; PLAYABLE (2026-11-20): no trace - the
 endif                            ; handshake waits for a test probe's drain
        push  af
        push  bc
        push  de
        push  hl
tw_wait:
        ld    a,(TRREADY)
        cp    0xFF
        jr    nz,tw_wait          ; the other page is undrained - wait for
                                    ; the drain, never skip the record
        ld    a,(TRACEN)
        cp    127
        jr    c,tw_write          ; room in the page: write the entry
        ; page full: mark it ready, flip, and record this entry as entry 0
        ; of the new page.  (The old flip returned without recording, so
        ; every page transition silently dropped one dispatch.)
        ld    a,(TRPAGE)
        ld    (TRREADY),a
        ld    a,(TRPAGES)
        inc   a
        ld    (TRPAGES),a
        ld    a,(TRPAGE)
        xor   1
        ld    (TRPAGE),a
        xor   a
        ld    (TRACEN),a          ; the new page starts empty - must be
                                    ; stored, or TRACEN stays >= 127 and
                                    ; every dispatch flips again
tw_write:
        ld    l,a                 ; A = the entry offset (0 after a flip)
        ld    h,0
        add   hl,hl
        ld    de,TRACE
        ld    a,(TRPAGE)
        or    a
        jr    z,tw_add
        inc   d                   ; page 1 base = TRACE+256
tw_add:
        add   hl,de
        pop   bc                  ; (the pushed HL)
        pop   de                  ; DE = the entry
        push  de
        push  bc
        ld    (hl),e
        inc   hl
        ld    (hl),d
        ld    a,(TRACEN)
        inc   a
        ld    (TRACEN),a
tw_done:
        pop   hl
        pop   de
        pop   bc
        pop   af
        ret

dispatch_one:
        ; Kill a slot whose pc left the bundle window (SBASE..SBASE+LEN):
        ; the reference engine dies on an out-of-bounds dispatch, and without
        ; this check the Z80 executes garbage until it hits a stop byte.
        ; The comparison is byte-exact on the top page - a page-granular
        ; top check kills valid pcs (the bundle-in-ROM layout put half of
        ; script 244's bytecode on the top page and the machine died at its
        ; 9th dispatch, 2026-11-17).
        push  ix
        pop   hl
        ld    a,h
 if     RENDER_EN
 ifdef  PLAYABLE
        cp    IBUF >> 8           ; BUS H7: IBUF (an inventory object's verb
 else                             ; script copy, 0x96C6..) and the window
        cp    0xC0                ; GATE B: the current room's page in the
 endif
        jr    nc,dsp_ok           ; upper-ROM window (ENCD/EXCD/OBCD code)
        push  hl                  ; GATE B step 4: below THIS script page's
        push  de                  ; end word (mkbank1, at 0x003E) - pages
        ld    de,(SPAGE_END)      ; differ, so no single BUNDLE_LEN
        or    a
        sbc   hl,de               ; carry = pc < the end
        pop   de
        pop   hl
        jr    nc,stop_current
        cp    (SBASE>>8)&0xFF     ; (A = the pc's high byte still)
        jr    c,stop_current
        jr    nz,dsp_ok
        ld    a,l
        cp    SBASE&0xFF
        jr    c,stop_current
        jr    dsp_ok
 endif
        cp    (SBASE>>8)&0xFF
        jp    c,stop_current
        cp    ((SBASE+BUNDLE_LEN)>>8)&0xFF
        jr    c,dsp_ok            ; below the top page: inside
        jp    nz,stop_current     ; above the top page: outside
        ld    a,l                 ; hi == the top page: the low byte decides
        cp    (SBASE+BUNDLE_LEN)&0xFF
        jp    nc,stop_current
dsp_ok:
 ifndef PLAYABLE                  ; TRACE-SKIP (2026-12-13): PLAYABLE writes no
        call  trace_write         ; trace (trace_de is a bare ret there) - the
 endif                            ; call cost ~30 us a dispatch for nothing
 ifdef PLAYABLE                   ; BANK-STAY (2026-12-13): page bank 5 in
        ld    a,(CFG_LIVE)        ; only when it is not in already - a run's
        cp    0xC5                ; first instruction, or after a handler /
        call  nz,ibank_in         ; a non-epilogue return left config 0
 else                             ; (inst_done keeps bank 5; every
                                  ; run_until_yield exit pages out)
        call  ibank_in            ; page the interaction bank in for the
                                  ; handler (no-op under RENDER_EN=0); the
                                  ; epilogue's ibank_out restores it
 endif
no_trace:
        ld    a,(ix+0)
 if     !RENDER_EN
        include "dispatch_main.inc"  ; the chain, inline (harness build)
 endif
        jp    route_start         ; the interaction opcodes: bank 5 under
                                  ; RENDER_EN=1, inline under RENDER_EN=0
h_getcostume_route:
        cp    0xF2                ; LOADROOM-VAR: loadRoom's var form (the
        jp    z,h_loadroom        ; bank-5 chain is full)
        ld    b,a                 ; WALKTO-FORMS (2026-11-22): every
        and   0x1F                ; walkActorTo form (x1E: 0x7E/0x9E/0xBE/
        cp    0x1E                ; 0xDE/0xFE were unrouted - room 42)
        ld    a,b
        jp    z,h_walkto
        cp    0x71
        jp    z,h_getcostume
        cp    0xF1
        jp    z,h_getcostume
 ifdef  PLAYABLE
        jp    snd_route           ; MUSIC-TRIGGERS: startMusic / stopMusic
 else
        jp    h_default
 endif

; --- dispatch epilogues.  The handlers reach them with jp, so the stack top
; is dispatch_one's return address and the ret below returns to the slot's
; run loop with the verdict in A.
inst_store:
        ; store IX into the slot's pc (record+2/+3)
        ld    hl,(CURSLOT)
        inc   hl
        push  ix
        pop   de
        ld    (hl),e
        inc   hl
        ld    (hl),d
        ret
inst_done:
        call  inst_store
 ifdef PLAYABLE
        ei                        ; BANK-STAY: the slot goes on in bank 5
 else                             ; (ruy_dead* / yield / stop page out); the
        call  ibank_out           ; ei as ibank_out's (the boot script's
 endif                            ; first move runs with interrupts off)
        xor   a                   ; A = 0: continue the slot
        ret
yield_done:
        call  inst_store
        call  ibank_out
        ld    a,1                 ; A = 1: the slot yielded
        ret
stop_current:
        ld    hl,(CURSLOT)
        ld    (hl),0              ; status = dead
        call  ibank_out
        ld    a,2
        ret

unsized:
        ld    a,0xEE
        ld    (DONE_FLAG),a
        jp    stop_current

; --- bank-5 page-in/out (the Stage D + F interaction model lives in the
; spare extra bank, config 5 -> 0x4000-0x7FFF with the ASIC hidden).  These
; run in the main block (block 2), so they are reachable from both the main
; block and bank 5.  ibank_in must run with interrupts off so the raster
; split handler cannot write the ASIC registers into bank-5 RAM while the
; ASIC is hidden; ibank_out restores the display state (config 0 + ASIC
; visible) and re-arms interrupts.  Both clobber A and BC only.
ibank_in:
 if     RENDER_EN
        ; no `di` (PASS-RATE, 2026-11-20): the split handler makes the ASIC
        ; visible itself, so interrupts stay on while bank 5 is paged
        ld    a,0xC5               ; config 5: bank 5 at 0x4000-0x7FFF
        ld    (CFG_LIVE),a         ; (MUSIC-DMA: the interrupt restores it)
        ld    bc,GA_PORT
        out   (c),a
        ld    a,(RMR2_BASE)
        and   0xE7                 ; the same cart bank, ASIC hidden
        call  rm_set
 endif
        ret
ibank_out:
 if     RENDER_EN
        call  ibank_out_di
        ei
 endif
        ret
 if     RENDER_EN
; IM0-BOOT (2026-11-20): ibank_out without the ei - for the boot, which
; must keep interrupts off until the first render arms the splits.
ibank_out_di:
        ld    a,0xC0               ; config 0: the display/work map
        ld    (CFG_LIVE),a
        ld    bc,GA_PORT
        out   (c),a
        ld    a,(RMR2_BASE)        ; the normal mapping, ASIC visible
        jp    rm_set
 endif
 if     RENDER_EN
; A = an RMR2 value -> set it, keeping RMR2_LIVE true.  The variable is
; written FIRST: an interrupt taken between the two restores the value being
; set.  Preserves every register (A keeps the value).
; NO-DMA-INT (2026-11-21): A = a RAM config value (0xC0 / 0xC4 / 0xC5) ->
; set it, keeping CFG_LIVE true (written first, like rm_set).  Preserves
; every register.
cfg_set:
        ld    (CFG_LIVE),a
        push  bc
        ld    bc,GA_PORT
        out   (c),a
        pop   bc
        ret
rm_set:
        ld    (RMR2_LIVE),a
        push  bc
        ld    bc,GA_PORT
        out   (c),a
        pop   bc
        ret
; Page cart bank 0 in at 0x0000 for a reader of bank-0 data (palettes, font,
; verb table, key map), keeping the ASIC visibility as it is (bank-5 callers
; run with it hidden); nests (B0_CNT).  Preserves every register.
b0_in:
        push  af
        ld    a,(B0_CNT)
        inc   a
        ld    (B0_CNT),a
        dec   a
        jr    nz,b0i_out          ; already in bank 0
        ld    a,(RMR2_LIVE)
        ld    (B0_SAVE),a
        and   0xF8                ; bank bits -> cart bank 0
        call  rm_set
b0i_out:
        pop   af
        ret
; The pair of b0_in: the outermost restores the replaced mapping.  Preserves
; every register (flags included).
b0_out:
        push  af
        ld    a,(B0_CNT)
        dec   a
        ld    (B0_CNT),a
        jr    nz,b0o_out
        ld    a,(B0_SAVE)
        call  rm_set
b0o_out:
        pop   af
        ret
 endif

varaddr:
        push  de
        ld    l,a
        ld    h,0
        add   hl,hl
        ld    de,VARS
        add   hl,de
        pop   de
        ret

; A = a variable index being READ -> HL = its address, A = the EFFECTIVE
; index.  ScummEngine_v2::readVar (script_v2.cpp:450): a read of var 14..16
; reads _scummVars[_scummVars[var]] - the indirection; writes stay direct
; (varaddr).  The Z80 keeps vars 0..255, so the index is the value's low
; byte.  (2026-11-20, PLAYGAME-DIV2.)
rvaddr:
        cp    14
        jr    c,rva_d
        cp    17
        jr    nc,rva_d
        call  varaddr
        ld    a,(hl)              ; the variable's value = the real index
rva_d:
        call  varaddr             ; HL = &the var, A = the effective index
 if     !RENDER_EN
        ; the harness records every readVar for the replays' value check
        ; (VALUE-COVERAGE, 2026-11-20: this is the one routine all the
        ; engine-readVar paths share - rb_var, cond_fetch, the zero tests,
        ; move, ifStateUnpickupable)
        push  bc
        ld    c,(hl)
        inc   hl
        ld    b,(hl)
        dec   hl
        call  trace_var           ; preserves every register
        pop   bc
 endif
        ret

; V1 operand resolution.  The opcode byte at (ix+0) decides whether an operand
; is direct or a variable index.  PARAM_1 = 0x80, PARAM_2 = 0x40.

; In: A = raw operand byte.  Out: BC = resolved value.
; Preserves DE, HL.
resolve_byte_p1:
        push  af
        ld    a,(ix+0)
        and   0x80
        jr    z,rb_direct_pop
        pop   af
        jr    rb_var

resolve_byte_p2:
        push  af
        ld    a,(ix+0)
        and   0x40
        jr    z,rb_direct_pop
        pop   af
        jr    rb_var

rb_direct_pop:
        pop   af
        ld    c,a
        ld    b,0
        ret

; In: DE = raw operand word.  Out: BC = resolved value.
; Preserves DE, HL.
resolve_word_p1:
        ld    a,(ix+0)
        and   0x80
        jr    z,rw_direct
        ld    a,e
        jr    rb_var

rw_direct:
        ld    b,d
        ld    c,e
        ret

; In: DE = raw operand word.  Out: BC = resolved value.  PARAM_2 (0x40).
; Preserves DE, HL.
resolve_word_p2:
        ld    a,(ix+0)
        and   0x40
        jr    z,rw_direct2
        ld    a,e
        jr    rb_var
rw_direct2:
        ld    b,d
        ld    c,e
        ret

rb_var:
        ; The variable-form operand byte is the RAW variable index - the
        ; engine's own trace proves it: at script 6's 0x88 the log reads
        ; readvar(204) from operand byte 0xCC, with no 0x7F mask.
        push  hl
        push  de
        call  rvaddr              ; the v2 readVar (vars 14..16 indirect)
        ld    c,(hl)
        inc   hl
        ld    b,(hl)
        pop   de
        pop   hl
        ret                       ; (rvaddr records the read in the harness)

; --- slot management, mirroring tools/v1ref.py's verified Machine ---------
; Record = [id, status|where, pc_lo, pc_hi], 4 bytes at SLOTS+4i; slot 0 is
; never allocated (the engine's slots start at index 1).  status: 0 dead,
; 1 running, 2 paused on a delay; bit 7 = room-local.

; C = script id -> DE = the pc of its first opcode in the bundle window
; (SBASE + directory offset + 4 header bytes).  Carry set = unknown id.
; Destroys A, B, DE, HL; preserves C.
bundle_find:
        ld    a,(SBASE+1)         ; directory entry count
        or    a
        scf
        ret   z
        ld    b,a
        ld    hl,SBASE+2
bf_lookup:
        ld    a,(hl)
        cp    c
        jr    z,bf_found
 if     RENDER_EN
        ld    de,6                ; GATE B step 4: [id page off len], the
 else                             ; same directory in every script page
        ld    de,5
 endif
        add   hl,de
        djnz  bf_lookup
        scf
        ret
bf_found:
        inc   hl
 if     RENDER_EN
        ld    a,(hl)              ; the script's cart page
        ld    (BF_PAGE),a
        inc   hl
 endif
        ld    e,(hl)
        inc   hl
        ld    d,(hl)
        ld    hl,SBASE
        add   hl,de               ; full 16-bit add: the pc's LOW byte must
        ex    de,hl               ; come from the sum (the old 0xC000 base
        inc   de                  ; let a high-byte-only add pass)
        inc   de
        inc   de
        inc   de                  ; DE = pc = SBASE + off + 4
        or    a                   ; carry clear
        ret

; Allocate the first dead slot from index 1 (the engine's getScriptSlot).
; Returns HL = &status of the new slot, carry clear; carry set = none free.
; Destroys A, B, HL; preserves C, DE.
alloc_slot:
        ld    hl,SLOTS+5          ; slot 1's status byte (slot 0 is never used)
        ld    b,NUM_SLOTS-1
al_scan:
        ld    a,(hl)
        or    a
        jr    z,al_take
        inc   hl
        inc   hl
        inc   hl
        inc   hl
        djnz  al_scan
        scf
        ret
al_take:
        push  hl
        push  de                  ; the caller's DE is live (bundle_find's pc)
        ld    de,SLOTS+1
        or    a
        sbc   hl,de               ; HL = 4 * slot index (the status byte sits
        srl   h                   ; at record+1: &status - (SLOTS+1) = 4i)
        rr    l
        srl   h
        rr    l
        ld    a,l                 ; A = the slot index (Stage F: the freeze
 if     RENDER_EN                 ; flags and the fr flag index by it)
        ld    e,a                 ; GATE B step 4: a new slot runs in the
        ld    d,0                 ; room window (page 0) until
        ld    hl,SPAGE_TAB        ; start_script_inline names its page
        add   hl,de
        ld    (hl),0
 endif
        pop   de
        pop   hl
        or    a                   ; carry clear
        ret

; C = script id: every GLOBAL slot carrying that id with a non-dead status
; dies (the engine's stopScript, run first by startScript).  TOILET-SCROLL
; (2026-11-25): room-local (object) slots are skipped, as ScummVM's
; stopScript (where == WIO_GLOBAL || WIO_LOCAL only) - slots keep only an
; id's low byte, so stopScript(2) (doSentence 0xFC, the sentence script) was
; killing object 258 (0x0102), the plane's toilet-door loop.
script_stop:
        ld    hl,SLOTS
        ld    b,NUM_SLOTS
ssp_loop:
        ld    a,(hl)              ; id at record+0
        cp    c
        jr    z,ssp_hit
ssp_adv:
        inc   hl
        inc   hl
        inc   hl
        inc   hl
        djnz  ssp_loop
        ret
ssp_hit:
        inc   hl                  ; status (a dead slot: 0 rewritten as 0)
        bit   7,(hl)              ; WHERE_ROOM: an object / room slot -
        jr    nz,ssp_adv2         ; not the engine's stopScript's business
        ld    (hl),0
ssp_adv2:
        dec   hl
        jr    ssp_adv

; Room-local slots (status bit 7) die on a room load; globals survive
; (killScriptsAndResources).
kill_room_scripts:
        ld    hl,SLOTS+1
        ld    b,NUM_SLOTS
krs_loop:
        ld    a,(hl)
        and   WHERE_ROOM
        jr    z,krs_next
        ld    (hl),0
krs_next:
        inc   hl
        inc   hl
        inc   hl
        inc   hl
        djnz  krs_loop
        ret

; C = script id: runScript - stop the same-number script first, allocate the
; first dead slot from index 1, then run it INLINE until its first yield
; (runScriptNested).  Preserves the caller's IX (the parent's pc) and
; CURSLOT, so it can run nested inside a handler.  Unknown ids and exhausted
; slot tables are ignored, like the engine's bail-outs on this path.
start_script_inline:
        push  ix
        push  bc
        ld    hl,(CURSLOT)
        push  hl
        call  script_stop
        call  bundle_find
        jp    c,ssi_exit
        call  alloc_slot
        jp    c,ssi_exit
 if     RENDER_EN
        push  hl                  ; GATE B step 4: SPAGE_TAB[slot] = the
        push  de                  ; page bundle_find found (DE = the pc)
        ld    e,a
        ld    d,0
        ld    hl,SPAGE_TAB
        add   hl,de
        ld    a,(BF_PAGE)
        ld    (hl),a
        pop   de
        pop   hl
 endif
        ld    (hl),1              ; status = running
        dec   hl
        ld    (hl),c              ; id
        inc   hl
        inc   hl
        ld    (hl),e              ; pc lo
        inc   hl
        ld    (hl),d              ; pc hi
        dec   hl
        dec   hl                  ; HL = &status again
        ld    (CURSLOT),hl
 if     RENDER_EN
        call  cur_page_in         ; GATE B step 4: the child's script page
 endif
        push  de
        pop   ix                  ; IX = the child's pc
        call  run_until_yield
ssi_exit:
        pop   hl
        ld    (CURSLOT),hl
 if     RENDER_EN
        call  cur_page_in         ; the parent's page back (its operands
 endif                            ; are read after the nested run)
        pop   bc
        pop   ix
        ret

h_move:
        ; 0x1A / 0x9A: result var, then word value (direct or variable byte).
        ld    a,(ix+1)
        call  varaddr
        push  hl
        ld    a,(ix+0)
        and   0x80
        jr    z,hm_direct
        ld    a,(ix+2)
        call  rvaddr              ; readVar: vars 14..16 indirect (the write
        ld    c,(hl)              ; above stays direct)
        inc   hl
        ld    b,(hl)
        pop   hl
        ld    (hl),c
        inc   hl
        ld    (hl),b
        ld    de,3
        add   ix,de
        jp    inst_done
hm_direct:
        ld    e,(ix+2)
        ld    d,(ix+3)
        push  de
        pop   bc
        pop   hl
        ld    (hl),c
        inc   hl
        ld    (hl),b
        ld    de,4
        add   ix,de
        jp    inst_done

h_incr:
        ld    a,(ix+1)
        call  varaddr
        ld    c,(hl)
        inc   hl
        ld    b,(hl)
        inc   bc
        ld    (hl),b
        dec   hl
        ld    (hl),c
        ld    de,2
        add   ix,de
        jp    inst_done

h_setrange:
        ; 0x26: result var, count, count direct byte values.
        ; 0xA6: the SAME shape but every value is a SIGNED WORD
        ; (o5_setVarRange: if (_opcode & 0x80) fetchScriptWordSigned per
        ; value - v1ops.set_var_range, [v1playF]-verified).  The 16-bit
        ; two's-complement word lands in the var as-is.  The byte-only
        ; form strode 3+count through word data and zero-extended the
        ; values (the [playF] element-10,252 divergence: engine stride 13
        ; vs machine 7 at script 108's 0x1e3; the intro never runs 0xA6).
        bit   7,a                ; the 0x80 form = signed words
        jr    nz,sr_wloop        ; both builds since 2026-11-20 (FULLF-DIV10252)
        ld    d,(ix+1)          ; D = result base var
        ld    e,(ix+2)          ; E = count
        push  ix
        pop   hl
        ld    bc,3
        add   hl,bc             ; HL -> first value byte
sr_loop:
        ld    a,e
        or    a
        jr    z,sr_done
        ld    a,(hl)            ; direct value byte
        push  hl
        push  de
        ld    c,a
        ld    b,0
        ld    a,d
        call  varaddr
        ld    (hl),c
        inc   hl
        ld    (hl),b
        pop   de
        pop   hl
        inc   hl
        inc   d
        dec   e
        jr    sr_loop
sr_done:
        ld    a,(ix+2)
        add   a,3
        ld    e,a
        ld    d,0
        add   ix,de
        jp    inst_done
sr_wloop:                        ; (the word form: both builds since
                                  ; 2026-11-20, FULLF-DIV10252; formerly
                                  ; harness-only for the full cart's budget)
        ld    d,(ix+1)          ; D = result base var
        ld    e,(ix+2)          ; E = count
        push  ix
        pop   hl
        ld    bc,3
        add   hl,bc             ; HL -> first value word, low byte first
sr_w2:
        ld    a,e
        or    a
        jr    z,sr_wdone
        ld    c,(hl)            ; value low
        inc   hl
        ld    b,(hl)            ; value high (the sign keeps itself)
        push  hl
        push  de
        ld    a,d
        call  varaddr
        ld    (hl),c
        inc   hl
        ld    (hl),b
        pop   de
        pop   hl
        inc   hl                ; past the value's high byte
        inc   d
        dec   e
        jr    sr_w2
sr_wdone:
        ld    a,(ix+2)          ; stride = 3 + 2 * count
        add   a,a
        add   a,3
        ld    e,a
        ld    d,0
        add   ix,de
        jp    inst_done

h_isless:
        ; 0x44 / 0xC4: var, value (direct word or variable byte), jump word.
        ; jumpRelative(b < a): taken when value >= var (including equality).
        call  cond_fetch
        ; DE = var value, BC = operand value
        ld    a,d
        cp    b
        jp    c,cond_jump        ; var high < value high -> value > var -> jump
        jp    nz,cond_fall       ; var high > value high -> value < var -> fall
        ld    a,e
        cp    c
        jp    c,cond_jump        ; var low < value low -> value > var -> jump
        jp    z,cond_jump        ; var low == value low -> value >= var -> jump
        jp    cond_fall          ; var > value -> fall

; Common conditional fetch/jump helpers.
; Out: DE = variable value, BC = operand value, HL = signed jump word.
; Sets cond_size to 5 or 6.
cond_fetch:
        ld    a,(ix+1)
        call  rvaddr              ; readVar: vars 14..16 indirect
        ld    e,(hl)
        inc   hl
        ld    d,(hl)
        ld    a,(ix+0)
        and   0x80
        jr    z,cf_direct
        ld    a,(ix+2)
        call  rvaddr
        ld    c,(hl)
        inc   hl
        ld    b,(hl)
        ld    l,(ix+3)
        ld    h,(ix+4)
        ld    (cond_off),hl
        ld    a,5
        ld    (cond_size),a
        ret
cf_direct:
        ld    c,(ix+2)
        ld    b,(ix+3)
        ld    l,(ix+4)
        ld    h,(ix+5)
        ld    (cond_off),hl
        ld    a,6
        ld    (cond_size),a
        ret

cond_jump:
        ld    a,(cond_size)
        ld    c,a
        ld    b,0
        push  ix
        pop   hl
        add   hl,bc
        ld    bc,(cond_off)
        add   hl,bc
        push  hl
        pop   ix
        jp    inst_done

cond_fall:
        ld    a,(cond_size)
        ld    e,a
        ld    d,0
        add   ix,de
        jp    inst_done

h_verbops:
        ld    a,(ix+1)
        or    a
        jp    z,vb_delete
        cp    0xFF
        jp    z,vb_onoff
        ; a new verb: x(1), y(1), slot (P1, one byte in both forms),
        ; prep(1), then the NUL-terminated verb name.  The record:
        ; [verbid, key=0, curmode=1, saveid=0, left=x*8, top=y*8,
        ;  right=0, bottom=0] - the reference never models drawVerbBitmap,
        ; so right/bottom stay zero and findVerbAtPos never matches
        ; (v1ops.verb_ops, engine-verified by [v1playF]).
        ld    a,(ix+2)
        ld    (vb_x),a
        ld    a,(ix+3)
        ld    (vb_y),a
        ld    a,(ix+4)          ; the slot byte (slot = byte + 1)
        ld    c,a
        push  ix
        pop   hl
        inc   hl                ; opcode(1) verb(1) x(1) y(1) slot(1)
        inc   hl                ; prep(1): the name starts at ix+6.  Five
        inc   hl                ; incs scanned from PREP - a 0 prep read as
        inc   hl                ; the NUL and the stride came out 6 instead
        inc   hl                ; of 6+name+1 (the [playF] element-10,270
        inc   hl                ; divergence, script 19's verbOps)
                                  ; HL = &the name's first byte
        ld    b,0               ; the name's length
vb_scan:
        ld    a,(hl)
        or    a
        jr    z,vb_end
        inc   hl
        inc   b
        jr    vb_scan
vb_end:
        inc   hl                ; past the NUL
        push  hl
        push  ix
        pop   de
        or    a
        sbc   hl,de
        ld    (vb_stride),hl    ; the instruction's whole size
        pop    hl
        call   verb_new_f       ; the body lives in the Stage F block (bank 5)
vb_adv:
        ld    de,(vb_stride)
 ifdef  PLAYABLE
        jp    vb_mark           ; VERB-KEY: VERBTAB changed (src/redraw.inc)
 else
        jp    adv_ix
 endif
vb_delete:
        ; killVerb: the slot's record zeroes (slot = byte + 1)
        call   verb_del_f       ; the body lives in the Stage F block (bank 5)
vb_del2:
        ld    de,3
 ifdef  PLAYABLE
        jp    vb_mark           ; VERB-KEY: VERBTAB changed (src/redraw.inc)
 else
        jp    adv_ix
 endif
vb_onoff:
        ; verb on/off: verb byte, state byte; the slot found by verbid
        ; (saveid 0), curmode = state (v1ops.verb_ops)
        call   verb_onoff_f     ; the body lives in the Stage F block (bank 5)
vb_oo_tail:
        ld    de,4
 ifdef  PLAYABLE
        jp    vb_mark           ; VERB-KEY: VERBTAB changed (src/redraw.inc)
 else
        jp    adv_ix
 endif
vb_x:           defb 0
vb_y:           defb 0
vb_stride:      defw 0
; The verb-table handlers live in the Stage F block; their scratch lives here
; in block 2 so both the main h_verbops and the bank-5 verb handlers reach it.
vb_vid:         defb 0
vb_state:       defb 0
vb_i:           defb 0

 if     !RENDER_EN
        include "bootstate.inc"   ; the full cart runs it from ROM bank 0
 endif

; --- 0x71/0xF1 getActorCostume: result var, actor byte.
h_getcostume:
        ld    a,(ix+2)
        call  resolve_byte_p1
        ld    h,0
        ld    l,c
        ld    de,COSTUMES
        add   hl,de
        ld    c,(hl)
        ld    b,0
        push  bc
        ld    a,(ix+1)
        call  varaddr
        pop   bc
        ld    (hl),c
        inc   hl
        ld    (hl),b
        ld    de,3
        add   ix,de
        jp    inst_done

; --- 0x14 print: the Stage D message model (h_print2) in both builds.  The
; RENDER_EN=1 build used to keep the boot cart's placeholder here - a scan to
; 0xFF, wrong for v2's NUL-terminated strings (FULLE-DIV628, 2026-11-20).
h_print:
        jp    h_print2

h_startscript:
        ld    a,(ix+1)
        call  resolve_byte_p1       ; BC = script id (C = low)
        ld    de,2
        add   ix,de                 ; the parent's pc moves past the opcode
        call  inst_store            ; and is stored before the inline run -
                                    ; the engine's handler fetches the
                                    ; operand, then runs the child inline
 if     RENDER_EN && !VISA_CHECK
        ; VISA-CODES (owner 2026-11-26): the airports' visa-code check off,
        ; as ScummVM with its default copy_protection=false (script_v2.cpp
        ; o2_startScript: Zak's script 15 started in room 45 returns at
        ; once - the reference traces run so; tools/v1ops.py the same).
        ; VISA=1 ./build_playable.sh (-DVISA_CHECK=1) keeps the check.
        ld    a,c
        cp    15
        jr    nz,ss_run
        ld    a,(CURRENT_ROOM)
        sub   45
        ret   z                     ; skipped: A = 0, the parent continues
ss_run:
 endif
        call  start_script_inline   ; C = id; runs it to its first yield
        xor   a                     ; the parent continues (A = 0)
        ret

h_stopscript:
        ld    a,(ix+1)
        call  resolve_byte_p1       ; BC = script id (C = low)
        ld    a,c                   ; STOP-SELF (2026-11-27, E2E): ScummVM's
        or    a                     ; stopScriptCommon - 0 or the running
        jp    z,stop_current        ; script's own number ends it NOW
        ld    hl,(CURSLOT)          ; (stopObjectCode); script_stop only
        dec   hl                    ; marked the slot dead and the script ran
        cp    (hl)                  ; on to its next yield (script 41: past
        jp    z,stop_current        ; 'stopScript 0' into the map cutscene)
        call  script_stop
        ld    de,2
        add   ix,de
        jp    inst_done

; --- 0x18 jumpRelative, always
h_jumprel:
        ld    e,(ix+1)
        ld    d,(ix+2)
        push  ix
        pop   hl
        ld    bc,3
        add   hl,bc
        add   hl,de
        push  hl
        pop   ix
        jp    inst_done

; --- 0x2C assignVarByte: result variable, then a literal
h_assignbyte:
        ld    a,(ix+1)
        call  varaddr
        ld    c,(ix+2)
        ld    (hl),c
        inc   hl
        ld    (hl),0
        ld    de,3
        add   ix,de
        jp    inst_done

; --- 0x5A add
h_add:
        ld    e,(ix+2)
        ld    d,(ix+3)
        call  resolve_word_p1
        push  bc
        ld    a,(ix+1)
        call  varaddr
        pop   bc
ha_tail:                          ; HL = &var, BC = the operand (h_addind too)
        ld    a,(hl)
        add   a,c
        ld    (hl),a
        inc   hl
        ld    a,(hl)
        adc   a,b
        ld    (hl),a
        jr    stride34

; --- 0x3A subtract
h_sub:
        ld    e,(ix+2)
        ld    d,(ix+3)
        call  resolve_word_p1
        push  bc
        ld    a,(ix+1)
        call  varaddr
        pop   bc
hs_tail:                          ; HL = &var, BC = the operand (h_addind too)
        ld    a,(hl)
        sub   c
        ld    (hl),a
        inc   hl
        ld    a,(hl)
        sbc   a,b
        ld    (hl),a
        jr    stride34

; --- shared stride for the add/sub family: 3 (var value) / 4 (direct value).
; Both read the value via resolve_word_p1 (one byte for a var, a two-byte
; signed word for a direct operand), so the stride is 3 or 4.
stride34:
        ld    de,3
        ld    a,(ix+0)
        add   a,a                ; carry = bit 7 (1 if var value)
        jr    c,s34_go
        inc   de
s34_go:
        add   ix,de
        jp    inst_done

; in: the instruction. out: DE = the variable's value, BC = the operand's value
cmp_common:
        call  cond_fetch
        ret

h_eq:
        call  cmp_common
        ld    a,d
        cp    b
        jp    nz,cond_jump      ; the engine falls through when EQUAL
        ld    a,e
        cp    c
        jp    nz,cond_jump
        jp    cond_fall

h_ne:
        call  cmp_common
        ld    a,d
        cp    b
        jp    nz,cond_fall      ; the engine falls through when DIFFERENT
        ld    a,e
        cp    c
        jp    nz,cond_fall
        jp    cond_jump

h_le:
        call  cmp_common
        ld    a,d               ; jump when value > var (block runs when <=)
        cp    b
        jp    c,cond_jump
        jp    nz,cond_fall
        ld    a,e
        cp    c
        jp    c,cond_jump
        jp    z,cond_fall
        jp    cond_fall

h_ge:
        call  cmp_common
        ld    a,d               ; jump when value < var (block runs when >=)
        cp    b
        jp    c,cond_fall
        jp    nz,cond_jump
        ld    a,e
        cp    c
        jp    c,cond_fall
        jp    z,cond_fall
        jp    cond_jump

; (setBitVar / getBitVar / bitmask moved verbatim to fx_code.inc, 2026-11-20
; main-block space step - they are only reached by dispatch)

; --- 0x28 equalZero: jump when NON-zero (traced: var163=0 fell through)
h_eqzero:
        ld    a,(ix+1)
        call  rvaddr              ; readVar: vars 14..16 indirect
        ld    e,(hl)
        inc   hl
        ld    d,(hl)
        ld    a,d
        or    e
        jr    z,ez_fall
        ld    e,(ix+2)
        ld    d,(ix+3)
        push  ix
        pop   hl
        ld    bc,4
        add   hl,bc
        add   hl,de
        push  hl
        pop   ix
        jp    inst_done
ez_fall:
        ld    de,4
        add   ix,de
        jp    inst_done

; --- 0x0C resourceRoutines: the bundle keeps every resource resident, so the
; load/lock sub-ops only consume their resid byte and sub-opcode byte
h_resrc:
        ld    de,3
        add   ix,de
        jp    inst_done

; --- 0x80 breakHere: yield - the pc has moved past the opcode and the slot
; resumes there next pass (the engine's breakHere: _scriptPointer advanced,
; executeScript breaks)
h_break:
        ld    de,1
        add   ix,de
        jp    yield_done

; --- 0x72 loadRoom: the engine's startScene (room.cpp:253-255) runs the
; room's entry script nested to completion, then starts global script 5.
; Each shipped room's ENCD bytecode is in the bundle under the id the room
; directory records (room 46 = 200, room 58 = 201); the slot then dispatches
; 5 from the next pass.  After the entry script the renderer decodes and
; draws the room and arms the raster split - the machine shows the room the
; scripts loaded.
; The engine's startScene runs the room's entry script nested to completion,
; then starts global script 5 - for every room it loads except room 0 (which
; loads no resources and runs no startScene scripts).  The cartridge ships a
; room directory: a room not in it (room 0 included) just consumes the opcode.
h_loadroom:
 if     !RENDER_EN
        ld    a,(ix+1)
        call  resolve_byte_p1   ; the room byte (var-or-direct, the 0x80 bit)
        ld    (ld_room),a
 else
        ld    a,(ix+1)            ; LOADROOM-VAR (2026-11-22): 0xF2 = the
        call  resolve_byte_p1     ; var form (getVarOrDirectByte) - the cart
        ld    a,c                 ; took every operand as a direct room
        ld    (ld_room),a         ; (rb_var = rvaddr + the low byte, as before)
 endif
        ld    de,2
        add   ix,de               ; the parent's pc moves past the opcode
 if     !RENDER_EN
        ld    a,(ld_room)
 endif
        ld    hl,CURRENT_ROOM     ; LOADROOM-SAME (2026-12-01): o5_loadRoom
        cp    (hl)                ; skips startScene for small-header games
        jp    z,inst_done         ; when the room is the current one (script_
                                  ; v5.cpp:1846): only the pc is stored -
                                  ; script 108's loadRoom 1 cut the intro's
                                  ; last message
        call  lr_core
        call  ibank_out
        xor   a                   ; the parent continues
        ret

; 0x24/0x64/0xA4/0xE4 loadRoomWithEgo (ScummEngine_v2::o2_loadRoomWithEgo,
; v1ops.load_room_with_ego): the main-block driver.  le_pre (bank 5 /
; XMAIN) reads the operands and puts the ego at (0, 0) in the room;
; lr_core is startScene (it must be called from here: it renders and pages
; bank 5 out); le_post places and turns the ego at the object, resets the
; sentence and starts the walk; then runScript(5).  Camera: display only.
h_loadego:
        call  le_pre              ; IX -> the next instruction, ld_room set
        call  lr_core             ; startScene(room) (stores the slot's pc)
        call  ibank_in            ; the Stage D model again (no-op harness)
        call  le_post
 if     RENDER_EN
        call  cam_ego             ; SCROLL-ROOMS 3: centre on and follow the ego
 endif
        call  ibank_out
        ld    c,5
        call  start_script_inline ; runScript(5)
        xor   a                   ; the parent continues
        ret

; 0x52/0xD2 actorFollowCamera (o5_actorFollowCamera, v1ops.actor_follow_
; camera): actor (var-or-direct byte, P1).  The camera is display-only, but
; setCameraFollows runs startScene(the actor's room) when the actor is not
; in the current room - the game's 0 -> 1 load at script 108 @594.  Main
; block: lr_core renders and pages bank 5 out.  2 bytes.  (2026-11-20,
; PLAYGAME-DIV1 - the [playGame] survey had filed it as display-only.)
h_follow:
        ld    a,(ix+1)
        call  resolve_byte_p1     ; C = the actor
        ld    a,c
h_follow_a:                       ; CUTSCENE-RETURN: endCutscene enters here
 if     RENDER_EN                 ; (A = VAR_EGO, IX = its opcode - 1)
        ld    (CAM_FOLL),a        ; SCROLL-ROOMS 3: the camera follows it
 endif
        call  actor_rec           ; HL = &record; carry = invalid
        jr    c,hfo_skip
        ld    a,(CURRENT_ROOM)
        cp    (hl)
        jr    z,hfo_skip          ; already here: the camera only
        ld    a,(hl)
        ld    (ld_room),a         ; startScene(a->_room)
        ld    de,2
        add   ix,de               ; IX = the next instruction
        call  lr_core
        call  ibank_out
 if     RENDER_EN
        call  cam_follow_new      ; SCROLL-ROOMS 3: on the actor (now here)
 endif
        xor   a                   ; the parent continues
        ret
hfo_skip:
 if     RENDER_EN
        ld    a,(CAM_FOLL)        ; (hfo_skip is also the invalid-actor exit:
        call  actor_rec           ; only a real actor gets the camera)
        call  nc,cam_follow       ; SCROLL-ROOMS 3: setCameraFollows
 endif
        ld    de,2
        jp    adv_ix

; startScene for the room in ld_room, IX = the caller's NEXT instruction
; (stored as the slot's pc first, in both paths).  Shared by h_loadroom and
; loadRoomWithEgo (2026-11-20; the body is h_loadroom's, unchanged except
; that both paths return with `ret`).  Must be called from the main block:
; under RENDER_EN=1 it renders (config 0) and leaves bank 5 paged out.
lr_core:
 ifdef  PLAYABLE
        xor   a                   ; ROOM-COLOR: a room load ends the room
        ld    (RC_ON),a           ; colour (resetRoomSubBlocks, V1 Zak)
 endif
        call  inst_store
        ld    a,(ld_room)
        call  room_lookup         ; A = slot, carry clear; carry set = absent
        jp    c,hlr_done
        ld    (RENDSLOT),a
        call  entry_id_of         ; A = the room's entry-script bundle id
        ld    (ENTRY_ID),a
        call  stop_talk           ; startScene order (v1ref.load_room): stop
        call  run_exit            ; talking, the OLD room's EXCD, THEN kill
        call  ibank_in            ; FULLG-REBOOT (2026-11-21): an EXCD's nested
                                  ; run ends with bank 5 paged out (NESTED-B5);
                                  ; reset_sentence / load_objs below are in
                                  ; bank 5 (room 1's EXCD rebooted the cart)
        call  kill_room_scripts   ; startScene: room-local slots die, globals
        call  reset_sentence      ; startScene's resetSentence (room.cpp:109)
        ld    a,(ld_room)
 ifdef  PLAYABLE
        call  set_room            ; STREET-CAM H2: + var 4 (VAR_ROOM)
 else
        ld    (CURRENT_ROOM),a    ; the switch happens BEFORE the ENCD: its
 endif
                                  ; own object scripts resolve against the
                                  ; NEW room (room.cpp:154)
        ld    a,(RENDSLOT)
        call  data_ptrs           ; OBJDATA_PTR/BOXDATA_PTR/NBCOUNT/RWID
        call  load_objs           ; the live object table (OBJXY/OBJLOOK/
 if     RENDER_EN
        call  cam_scene           ; SCROLL-ROOMS 3: startScene's camera (before the ENCD)
 endif
                                  ; OBJID/OBJCNT) from the new room's
                                  ; directory - the ENCD's own doSentence
                                  ; starts object scripts against it
        ; ACTOR-ORDER (2026-12-01): startScene hides every actor and
        ; re-shows the ones in the new room BEFORE runEntryScript
        ; (room.cpp:111-112, 238-241) - here they ran after the entry
        ; and the render, and actor_show's adjust stopped any walk the
        ; entry had started (Lou's lotto: object 189's walk to (23,60)).
        ; --- startScene, version 1/2: every actor hides and the ones whose
        ; room is the new room re-show (snapping to their box); then the
        ; entry, the render and global script 5.
        call  ibank_in            ; (stop_talk moved before the EXCD,
                                  ; 2026-11-20: the engine's order)
        ld    a,1                 ; hide every actor, then re-show the ones
        ld    (ld_i),a            ; whose room is the new room
ldr_next:
        ld    a,(ld_i)
        call  actor_rec           ; HL = &record
        inc   hl                  ; visible lives at rec+3 - the room byte
        inc   hl                  ; (rec+0) is the engine's and must survive
        inc   hl                  ; the hide (the option-1 probe, 2026-11-17)
        ld    (hl),0              ; visible = 0 (the engine stores it directly)
        ld    a,(ld_i)
        inc   a
        ld    (ld_i),a
        cp    13
        jr    nz,ldr_next
        ld    a,(ld_room)
        or    a
        jr    z,ldr_noshow
        ld    a,1
        ld    (ld_i),a
ldr_show:
        ld    a,(ld_i)
        call  actor_rec
        push  hl
        pop   de
        ld    a,(de)              ; the actor's room
        ld    hl,CURRENT_ROOM
        cp    (hl)
        call  z,actor_show
        ld    a,(ld_i)
        inc   a
        ld    (ld_i),a
        cp    13
        jr    nz,ldr_show
ldr_noshow:
        call  run_entry           ; the room's ENCD as a REAL SLOT (its
                                  ; object scripts allocate above it)
 if     RENDER_EN
        call  cam_render          ; SCROLL-ROOMS 3: the window from the camera
        call  RENDER              ; decode + draw the room, arm the split
 ifndef PLAYABLE
        ld    a,(ld_room)         ; (MUSIC-TRIGGERS: the playable carts take
        call  gm_music_select     ; the game's own sound calls instead)
 endif
 endif
        call  ibank_out
        ld    c,5
        call  start_script_inline ; startScene starts global script 5, inline
        ret
hlr_done:
        ; A room outside the cartridge's directory (room 0 included) still
        ; gets the engine's room-0 treatment: stop talking, kill room-local
        ; scripts, switch the current room, hide every actor - no ENCD, no
        ; script 5, and (with no box data) any re-show snaps nowhere.
        call  stop_talk           ; the engine's order: stop talking, the
        call  run_exit            ; OLD room's EXCD (CURRENT_ROOM is still
        call  ibank_in            ; (FULLG-REBOOT2: actor_rec below is bank 5)
        ld    a,(ld_room)         ; the old room here), then the switch
 ifdef  PLAYABLE
        call  set_room            ; STREET-CAM H2: + var 4 (VAR_ROOM)
 else
        ld    (CURRENT_ROOM),a
 endif
        call  kill_room_scripts
        xor   a
        ld    (NBCOUNT),a         ; no box data for an unshipped room
        ld    a,1
        ld    (ld_i),a
ldr_hide2:
        ld    a,(ld_i)
        call  actor_rec
        inc   hl                  ; visible at rec+3 - never touch the room
        inc   hl
        inc   hl
        ld    (hl),0              ; visible = 0
        ld    a,(ld_i)
        inc   a
        ld    (ld_i),a
        cp    13
        jr    nz,ldr_hide2
        ld    a,(ld_room)
        or    a
        jr    z,ldr_done2
        ld    a,1
        ld    (ld_i),a
ldr_show2:
        ld    a,(ld_i)
        call  actor_rec
        push  hl
        pop   de
        ld    a,(de)
        ld    hl,CURRENT_ROOM
        cp    (hl)
        call  z,actor_show
        ld    a,(ld_i)
        inc   a
        ld    (ld_i),a
        cp    13
        jr    nz,ldr_show2
ldr_done2:
        ret

; A = the room's slot -> OBJDATA_PTR/BOXDATA_PTR (bundle-window addresses),
; NBCOUNT (the box count) and RWID (the room's width in cells) from the
; per-slot word pairs mkbank1 emits (bundle FILE offsets; SCRIPT is the
; window base).  Destroys A, DE, HL.
data_ptrs:
 if     RENDER_EN
        ; GATE B step 3b: the room's cart page into the upper-ROM window
        ; (UROM_LIVE first: a music read puts it back), a trace marker
        ; 0x8000 + page (the comparators map window pcs by it - full-cart
        ; pcs never lie in 0x8000-0xBFFF), then the page header's window
        ; addresses: OBJDATA, BOXDATA, the ENCD (ENTRY_PC).
        push  af
        ld    e,a
        ld    d,0
        ld    hl,roomresb
        add   hl,de
        ld    a,(hl)              ; the room's cart page
        ld    e,a
        ld    d,0x80
        call  trace_de            ; the page marker (preserves all)
        add   a,0x80
        ld    (UROM_LIVE),a
        ld    b,0xDF
        out   (c),a
        pop   af
        call  room_hdr            ; HL = the header in the window
        ld    e,(hl)
        inc   hl
        ld    d,(hl)
        inc   hl
        ld    (OBJDATA_PTR),de
        ld    e,(hl)
        inc   hl
        ld    d,(hl)
        inc   hl
        ld    (BOXDATA_PTR),de
        ld    a,(hl)
        inc   hl
        ld    h,(hl)
        ld    l,a
        ld    (ENTRY_PC),hl       ; the ENCD (0 = none)
        ex    de,hl               ; HL = BOXDATA
        inc   hl
        ld    a,(hl)
        ld    (NBCOUNT),a         ; BOXDATA+1 = the box count
        dec   hl
        ld    a,(hl)
        ld    (RWID),a            ; BOXDATA+0 = the width in cells
        ret
; A = slot -> HL = its page header (0xC000 + ROOM_OFF - 8: the room's page
; must be in the window).  roomrec's record (11 bytes) starts with ROOM_OFF.
; Destroys DE.
room_hdr:
        ld    l,a
        ld    h,0
        ld    e,l
        ld    d,h
        add   hl,hl
        add   hl,hl
        add   hl,hl               ; 8 * slot
        add   hl,de
        add   hl,de
        add   hl,de               ; 11 * slot
        ld    de,roomrec
        add   hl,de
        ld    e,(hl)
        inc   hl
        ld    d,(hl)              ; DE = ROOM_OFF (the offset in its page)
        ld    hl,0xC000-8
        add   hl,de
        ret
 else
        ld    l,a
        ld    h,0
        add   hl,hl
        add   hl,hl               ; 4 * slot (two words per slot)
        ld    de,ROOMDATA_TAB
        add   hl,de
        push  hl                  ; the tab entry (the bundle reads below
        ld    e,(hl)              ; destroy HL)
        inc   hl
        ld    d,(hl)              ; DE = the OBJDATA blob's file offset
        ld    hl,SBASE
        add   hl,de
        ld    (OBJDATA_PTR),hl
        pop   hl
        inc   hl
        inc   hl                  ; the BOXDATA word of the same entry
        ld    e,(hl)
        inc   hl
        ld    d,(hl)              ; DE = the BOXDATA blob's file offset
        ld    hl,SBASE
        add   hl,de
        ld    (BOXDATA_PTR),hl
        inc   hl
        ld    a,(hl)
        ld    (NBCOUNT),a         ; BOXDATA+1 = the box count
        dec   hl
        ld    a,(hl)
        ld    (RWID),a            ; BOXDATA+0 = the width in cells
        ret
 endif

; A = room number -> A = slot (0-based), carry clear, or carry set when the
; room is not in the cartridge's directory.  Destroys A, B, C, HL.
room_lookup:
 ifdef  PLAYABLE
        call  rl_alias            ; BUS H9: a pseudo room -> its resource
 endif
        ld    c,a
        ld    hl,roomdir
        ld    b,ROOMDIR_N
rl_scan:
        ld    a,(hl)              ; directory entry: room byte, slot byte
        cp    c
        jr    nz,rl_next
        inc   hl
        ld    a,(hl)
        or    a                   ; carry clear
        ret
rl_next:
        inc   hl
        inc   hl
        djnz  rl_scan
        scf
        ret

; A = slot -> A = that room's entry-script bundle id (record byte 10).
; Destroys A, DE, HL.
entry_id_of:
        ld    e,a
        ld    d,0
        ld    hl,0
        add   hl,de               ; *1
        add   hl,hl               ; *2
        add   hl,de               ; *3
        add   hl,hl               ; *6
        add   hl,hl               ; *12
        or    a                   ; carry clear for the subtract
        sbc   hl,de               ; *11
        ld    de,roomrec+10
        add   hl,de
        ld    a,(hl)
        ret

; startScene's runExitScript: the CURRENT (old) room's EXCD, nested in a
; real slot exactly like the ENCD (the engine's kScriptNumEXCD = 10001;
; v1ref.run_exit_script_data).  The room's exit id comes from mkbank1's
; per-slot roomexit table (0 = none; a room outside the directory has none).
; run_entry is reused with ENTRY_ID swapped in and restored.
; Destroys A, B, C, D, E, H, L.
run_exit:
        ld    a,(CURRENT_ROOM)
        call  room_lookup         ; A = the old room's slot; carry = absent
        ret   c
 if     RENDER_EN
        ; GATE B step 3b: the OLD room's EXCD from its page header (its page
        ; is still in the window - data_ptrs switches after this)
        call  room_hdr
        ld    de,6
        add   hl,de
        ld    e,(hl)
        inc   hl
        ld    d,(hl)              ; DE = the EXCD's window address
        ld    a,d
        or    e
        ret   z                   ; no EXCD
        ld    hl,(ENTRY_PC)
        push  hl
        ld    (ENTRY_PC),de
        call  run_entry           ; nested, a real room slot, to its stop
        pop   hl
        ld    (ENTRY_PC),hl
        ret
 else
        ld    e,a
        ld    d,0
        ld    hl,roomexit
        add   hl,de
        ld    a,(hl)              ; the exit-script bundle id
        or    a
        ret   z                   ; no EXCD
        ld    b,a
        ld    a,(ENTRY_ID)
        push  af                  ; the new room's entry id, kept
        ld    a,b
        ld    (ENTRY_ID),a
        call  run_entry           ; nested, a real room slot, to its stop
        pop   af
        ld    (ENTRY_ID),a
        ret
 endif

; Run the room-entry script (the bundle id ENTRY_ID, set by h_loadroom from
; the room directory) nested to completion, like the
; engine's runEntryScript + runScriptNested inside startScene.  Each nested
; instruction is traced the same way s_dispatch traces slot instructions; the
; comparison attributes trace addresses to the bundle entry's range.  Only
; what the active path executes is handled - o2_lights (0x70) and the stop
; opcodes; any other opcode ends the nested run, which the comparison then
; flags as a divergence rather than silently mis-dispatching.
run_entry:
        ; the engine's runEntryScript (script.cpp): the ENCD occupies a REAL
        ; SLOT (number 10002; the machine's id byte is 0 - the comparator
        ; maps the ENCD by its pc) while it runs, so object scripts started
        ; by the ENCD allocate slots ABOVE it, and the slot dies only at the
        ; ENCD's own stopObjectCode (v1ref.run_entry_script_data, verified
        ; by [v1playF]: room 50's ENCD starts object scripts 706/769 and the
        ; engine's allocations sit above the ENCD's slot).  The bytecode
        ; dispatches through the normal path, so any unmodelled opcode dies
        ; loudly and the comparison flags it.
        push  ix
        push  de
        push  bc
        push  hl
        push  af
        ld    hl,(CURSLOT)        ; the caller's slot, restored at the exits
        push  hl
 if     RENDER_EN
        ld    hl,(ENTRY_PC)       ; GATE B step 3b: the ENCD/EXCD in the
        ld    a,h                 ; room's page (window address; 0 = none)
        or    l
        jr    z,re_exit
        push  hl
        pop   ix
        jr    re_have
 endif
        ld    hl,SBASE+1
        ld    a,(hl)
        or    a
        jr    z,re_exit           ; empty bundle directory
        ld    b,a
        inc   hl
re_scan:
        ld    c,(hl)              ; candidate id
        ld    a,(ENTRY_ID)        ; the current room's entry-script bundle id
        cp    c
        jr    z,re_found
        ld    de,5
        add   hl,de
        djnz  re_scan
        jr    re_exit             ; the entry id is not in the bundle
re_found:
        inc   hl                  ; the entry blob is bare bytecode: its
        ld    e,(hl)              ; directory offset needs no +4 header skip
        inc   hl
        ld    d,(hl)
        push  de
        pop   hl
        ld    de,SBASE
        add   hl,de
        push  hl
        pop   ix                  ; IX = the ENCD's first opcode
re_have:
        call  alloc_slot          ; HL = &status, A = the slot index
        jp    c,re_exit           ; no free slot: bail
        ld    (hl),1|WHERE_ROOM   ; running, room-local
        dec   hl
        xor   a
        ld    (hl),a              ; id = 0 (10002 does not fit a byte; the
        inc   hl                  ;   comparator maps the ENCD by its pc)
        inc   hl                  ; &pc_lo
        ld    a,ixl
        ld    (hl),a
        inc   hl
        ld    a,ixh
        ld    (hl),a
        dec   hl
        dec   hl                  ; HL = &status: TWO decs from &pc_hi (the
        ld    (CURSLOT),hl        ;   run_object_script lesson: one dec put
re_run:                           ;   CURSLOT on &pc_lo and armed the
        call  run_until_yield     ;   one-byte-high inst_store fault)
        ld    hl,(CURSLOT)
        ld    a,(hl)
        and   0x7F
        or    a
        jr    nz,re_run           ; yielded: the engine's runEntryScript
                                  ;   keeps the slot alive until the ENCD's
                                  ;   own stopObjectCode kills it
        pop   hl
        ld    (CURSLOT),hl        ; the caller's slot
 if     RENDER_EN
        call  cur_page_in         ; GATE B step 4: the caller's page back
 endif
        pop   af
        pop   hl
        pop   bc
        pop   de
        pop   ix
        ret
re_exit:
        pop   hl
        ld    (CURSLOT),hl        ; the caller's slot
 if     RENDER_EN
        call  cur_page_in         ; GATE B step 4: the caller's page back
 endif
        pop   af
        pop   hl
        pop   bc
        pop   de
        pop   ix
        ret

adv_ix:
        add   ix,de
        jp    inst_done

; --- 0x2E delay: opcode + 24-bit little-endian count.  The engine stores
; 0xFFFFFF - raw as the slot's jiffy countdown (the script data holds the
; two's-complement frame count: script 1 carries D3 FE FF = -300, a 300-jiffy
; wait) and pauses the slot.  The countdown is RAW jiffies; the scheduler's
; sweep subtracts the per-pass delta (var 25, measured 6) until it goes below
; zero - delay(300) lasts 50 passes.  CURSLOT points at the slot's status
; byte, so the matching DELAYS entry is CURSLOT + 0x13F (asserted at the
; bottom of the file).
h_delay:
        ld    hl,(CURSLOT)
        ld    a,l
        add   a,0x3F
        ld    l,a
        ld    a,h
        adc   a,1
        ld    h,a               ; HL = DELAYS entry
        push  hl
        ld    a,(ix+1)          ; store the raw jiffy countdown (NOT raw)
        cpl
        ld    (hl),a
        inc   hl
        ld    a,(ix+2)
        cpl
        ld    (hl),a
        inc   hl
        ld    a,(ix+3)
        cpl
        ld    (hl),a
        inc   hl
        xor   a
        ld    (hl),a
        pop   hl
        ld    de,4
hdl_pause:                      ; DE = the instruction's length
        ld    hl,(CURSLOT)
        ld    a,(hl)            ; status = paused, keeping the where bit -
        and   WHERE_ROOM        ; a room-local script can delay too
        or    2
        ld    (hl),a            ; status = paused; the sweep resumes it.  A
                                ; zero countdown (raw 0xFFFFFF) pauses one
                                ; pass - the engine's one-frame pause for it
        add   ix,de
        jp    yield_done

; --- 0x2B delayVariable (o5_delayVariable): the slot's countdown = the
; variable's value (raw jiffies, like o2_delay's; a negative value counts
; as 0), paused, then breakHere.  2 bytes.  ROOM17 (2026-11-22): it had no
; handler - h_default skipped it without yielding, so room 17's loop
; (getRandomNr / delayVariable / drawObject) never ended its pass.
h_delayvar:
        ld    a,(ix+1)
        call  rvaddr            ; HL = &the variable (readVar)
        ld    c,(hl)
        inc   hl
        ld    b,(hl)
        bit   7,b
        jr    z,hdv_pos
        ld    bc,0
hdv_pos:
        ld    hl,(CURSLOT)      ; the DELAYS entry, as h_delay
        ld    a,l
        add   a,0x3F
        ld    l,a
        ld    a,h
        adc   a,1
        ld    h,a
        ld    (hl),c
        inc   hl
        ld    (hl),b
        inc   hl
        xor   a
        ld    (hl),a
        inc   hl
        ld    (hl),a
        ld    de,2
        jr    hdl_pause

; --- 0x70/0xF0 lights: a (var-or-direct, 0x80 bit), b byte, c byte.
; c == 0: VAR_CURRENT_LIGHTS (var 12) = a.  c == 1: the flashlight strips
; (a, b) land in the FLASHL table, like the engine's _flashlight.xStrips /
; yStrips.  c >= 2: consumed only.  4 bytes in both forms.
; The room-entry runner (run_entry) keeps its own verified c == 0 path.
h_lights:
        ld    a,(ix+1)
        call  resolve_byte_p1       ; BC = a
        ld    a,(ix+3)              ; c
        or    a
        jr    nz,hlig_c1
        ld    (VARS+24),bc          ; c == 0: VAR_CURRENT_LIGHTS = a
 ifdef  PLAYABLE
        ld    hl,FW_ST              ; DARK-B: the flashlight window checked
        set   2,(hl)                ; at the next redraw pass (fw_pass)
 endif
        jr    hlig_done
hlig_c1:
        dec   a
        jr    nz,hlig_done          ; c >= 2: consumed only
        ld    hl,FLASHL
        ld    (hl),c                ; xStrips low byte = a
        inc   hl
        ld    a,(ix+2)
        ld    (hl),a                ; yStrips = b
hlig_done:
        ld    de,4
        jp    adv_ix

; --- 0x78 isGreater: jump when var >= value (the block runs when var < value)
h_gt:
        call  cmp_common
        ld    a,d
        cp    b
        jp    c,cond_fall       ; var high < value high -> value > var -> fall
        jp    nz,cond_jump      ; var high > value high -> value < var -> jump
        ld    a,e
        cp    c                 ; the low bytes must be compared here: the
        jp    c,cond_fall       ; carry from cp b is stale by this point
        jp    cond_jump         ; equal or greater -> var >= value -> jump

; --- 0x68 isScriptRunning: result variable, script id
h_isrun:
        ld    a,(ix+2)
        call  resolve_byte_p1       ; C = the script id
        ld    hl,SLOTS
        ld    b,NUM_SLOTS
        ; ScummEngine::isScriptRunning (script.cpp:1526): true if ANY slot has
        ; this number, where == GLOBAL/LOCAL and status != dead.  A room or
        ; object slot (WHERE_ROOM) never counts, and a slot that does not
        ; count does not end the scan (2026-11-20; was: first id match only,
        ; room slots included).
ir_loop:
        ld    a,(hl)
        cp    c
        jr    nz,ir_next
        inc   hl
        ld    a,(hl)                ; the status byte
        dec   hl
        bit   7,a                   ; WHERE_ROOM: not counted
        jr    nz,ir_next
        and   0x7F                  ; running (1) and paused (2) both count:
        jr    nz,ir_yes             ; any status but dead
ir_next:
        inc   hl
        inc   hl
        inc   hl
        inc   hl
        djnz  ir_loop
        ld    c,0
        jr    ir_store
ir_yes:
        ld    c,1
ir_store:
        ld    b,0
        ld    a,(ix+1)
        call  varaddr
        ld    (hl),c
        inc   hl
        ld    (hl),0
        ld    de,3
        add   ix,de
        jp    inst_done

; --- 0x8A assignVarWordIndirect, var form (script_v2.cpp:213): the result
; byte names a var whose VALUE is the target index (getResultPosIndirect);
; the value operand is a var byte (getVarOrDirectWord(PARAM_1), 0x80 set).
; 3 bytes.  The 0x0A direct-word form stays h_asgnwi (fsrc).  Lives in the
; main block: the harness fsrc has no room (2026-11-20).
h_asgnwv:
        ld    a,(ix+1)
        call  varaddr
        ld    c,(hl)              ; the target index (low byte, < 256)
        push  bc
        ld    a,(ix+2)
        call  rb_var              ; BC = vars[operand]
        ld    d,b
        ld    e,c
        pop   bc
        ld    a,c
        call  varaddr             ; HL = &vars[target] (DE preserved)
        ld    (hl),e
        inc   hl
        ld    (hl),d
        ld    de,3
        jp    adv_ix

; --- 0x2A/0xAA addIndirect, 0x6A/0xEA subIndirect (script_v2.cpp:659/666;
; TERMINAL-TICKET-LINE, 2026-11-24 - never dispatched before: the length
; table skipped them).  The result byte names a var whose VALUE is the
; target index (getResultPosIndirect); the operand a var-or-direct word
; (bit 7 = var; rb_var reads vars 14-16 indirectly, as readVar).  Bit 6 set
; = subtract.  3 bytes (var form) / 4 (direct).
h_addind:
        ld    e,(ix+2)
        ld    d,(ix+3)
        call  resolve_word_p1     ; BC = the operand
        push  bc
        ld    a,(ix+1)
        call  varaddr
        ld    a,(hl)              ; the target index (low byte, < 256)
        call  varaddr             ; HL = &vars[target]
        pop   bc
        bit   6,(ix+0)
        jp    z,ha_tail           ; add / subtract: h_add's / h_sub's tail
        jp    hs_tail             ; (both end in stride34, as here)

; (0x6F/0x5F/0xFF ifState* and 0x17/0x57 setState were here - USE-WITH,
; 2026-11-24: the whole object-state family is h_stfam, src/fx_code.inc)

; --- 0x50 pickupObject: state |= intrinsic|untouchable, owner = the ego variable
h_pickup:
        ld    e,(ix+1)
        ld    d,(ix+2)
        call  resolve_word_p1       ; BC = object id
        call  obj_ent               ; HL = &OBJTAB[id] (OBJ-775)
        ld    a,(VARS)              ; owner = VAR_EGO, variable 0, low byte
        and   0x0F
        ld    e,a
        ld    a,(hl)
        and   0xF0                  ; keep the state,
        or    0xA0                  ; | intrinsic|untouchable (0x0A << 4)
        or    e                     ; the owner in the low nibble
        ld    (hl),a
 if     RENDER_EN
        call  obj_dirty             ; GFX-GLITCH step 2: redraw (the engine's
 endif                              ; markObjectRectAsDirty)
        call  inv_append            ; addObjectToInventory (16-bit id)
        ld    de,3
 ifdef  PLAYABLE
        bit   7,(ix+0)              ; KAZOO H2: the var form (0xD0) is 2 bytes
        jr    z,hp_len
        dec   e
hp_len:
 endif
        add   ix,de
        jp    inst_done

; --- 0x29 setOwnerOf: owner 0 removes the object from the inventory (the list
; closes up); the state stays (USE-WITH: ScummVM's clearOwnerOf leaves it)
h_setowner:
        ld    e,(ix+1)
        ld    d,(ix+2)
        call  resolve_word_p1       ; BC = object id
        push  bc                    ; the object id, saved across the resolvers
        ld    a,(ix+3)
        bit   7,(ix+0)              ; OPCODE-AUDIT (2026-11-25): an object VAR
        jr    z,so_ob               ; (0xA9/0xE9) is one byte - the owner at +2
        ld    a,(ix+2)
so_ob:  call  resolve_byte_p2       ; BC = owner
        ld    a,c
        ld    (so_own),a
        pop   bc                    ; BC = the object id
        call  obj_ent               ; HL = &OBJTAB[id] (OBJ-775)
        ld    a,(so_own)
        and   0x0F
        jr    z,so_clr
        ld    e,a
        ld    a,(hl)
        and   0xF0                  ; the state stays
        or    e
        ld    (hl),a
        jr    so_done
so_clr:
        ld    a,(hl)                ; USE-WITH (2026-11-24): owner 0, the
        and   0xF0                  ; state KEPT - ScummVM's setOwnerOf /
        ld    (hl),a                ; clearOwnerOf never touch the state
 if     RENDER_EN
        call  obj_dirty             ; GFX-GLITCH step 2: the intrinsic bit may
 endif                              ; have cleared - redraw
        call  inv_remove            ; owner 0: the inventory closes up
so_done:
 ifdef  PLAYABLE
        call  inv_mark              ; INV-GEN: an owner changed
 endif
        jp    stride34              ; 4 bytes, 3 with an object var
so_own: defb 0

; --- the Stage D model (actor/box/walk/message/object-script): under
; RENDER_EN=1 it lives in bank 5 (config 5 -> 0x4000-0x7FFF); under
; RENDER_EN=0 it stays inline in the main block.  sd_code_src is the ROM
; source label the boot copy reads from (its value is a ROM address, not
; the disp'd bank-5 address).
; (RENDER_EN=0: since 2026-11-20 sd_code.inc is in the harness's XMAIN block
; - see xsrc below - to free the harness main block; sd_data.inc stays inline.)


h_default:
 if     RENDER_EN
        call  cam_op              ; SCROLL-ROOMS 3: setCameraAt / panCameraTo
 endif
 ifdef  PLAYABLE
        call  pgate               ; P0-GATE: an opcode handled in cart page 0
 endif
        ld    a,(ix+0)
        ld    e,a
        ld    d,0
        ld    hl,lengths
        add   hl,de
        ld    a,(hl)
        or    a
        jp    z,unsized
        ld    e,a
        ld    d,0
        add   ix,de
        jp    inst_done

                                        ; reference; 0 = dynamic -> loud stop
cond_size:      defb 0
cond_off:       defw 0
ds_delta:       defw 0                  ; per-pass timer delta (var 25, >= 1)
ds_cnt:         defb 0
ssi_p:          defb 0
exit_cnt:       defb 0                  ; delay-sweep slot counter (B carries
                                        ; the delta now, so djnz is out)
ld_room:        defb 0                  ; h_loadroom's room operand byte

; --- the Stage D state/scratch/direction tables: under RENDER_EN=1 they
; live in bank 5 (SD_DATA); under RENDER_EN=0 they stay inline in the main
; block.  sd_data_src is the ROM source label for the boot copy.
 if     !RENDER_EN
        include "sd_data.inc"   ; the Stage D data, inline in main (RE=0)
 endif


; The per-room directory tables (roomdir/roomrec/ROOMDATA_TAB) MUST live in
; the relocated RAM block, under BOTH layouts: the Stage F harness leaves
; cartridge bank 1 selected at 0x0000 for the whole run, so any bank-0 ROM
; read after the switch returns bundle bytes - the fault the 2026-11-17
; [staged] divergence exposed (room_lookup silently failed, the ENCD never
; ran).  The RENDER_EN=1 cart reads them from RAM too; the renderer's own
; artifacts stay in ROM and are only touched while the renderer owns the
; bank switching.
; STEP5D (2026-11-22): under RENDER_EN the directory lives in the camera RAM
; block (58 rooms outgrew main) - copied at boot right after main.
 if     !RENDER_EN
        include "build/rooms_dir.inc"
 endif

; ===================== Stage G: the per-pass input (RENDER_EN=1) ============
 if     RENDER_EN
; The full cart's real keyboard + joy1.  Scans all 10 matrix rows x 8 columns;
; each pressed key maps through KMAP to an action.  Cursor keys and the joy1
; directions move MX/MY (x4 horizontal, x2 vertical engine px); 'A' / joy1 B1
; = left click, 'S' / joy1 B2 = right click (the LBTN/RBTN pulse), 'P' = the
; menu (KEYHIT 80).  The row is selected in PPI Port C bits 0-3 (0xF600, with
; bits 6-7 = 01 "read PSG") and the columns are read from PPI Port A (0xF40E)
; = the AY-3-8912 Port A (active low; cpl to active high).  The scan processes
; every pressed key in a pass (a held direction + a tap on A must both register).
; SPLIT-1 H3 (2026-11-21), in the main block (the renderer block is full;
; a call costs the same cycles at any address): the first split's switch -
; sf_switch's setup, but
; the MODE goes out mid line 15 (SF_DM steps): the GA (and AceDL) latch it at
; line 15's HSYNC, so it applies from line 16 with ~20 us of margin against
; the interrupt's entry jitter (in the right border it sometimes missed that
; HSYNC: the room's first line drawn in mode 1, 1 frame in 10 on AceDL).
; The four inks are pushed at sf_switch's time (SF_D in total) - palette
; writes apply at once.  The verbs split keeps sf_switch unchanged.
sf_switch_r:
        ld    (MRER_LIVE),a
        push  iy
        ld    c,a                 ; C = the mrer value (the GA port: B only)
        ld    e,(ix+0)
        ld    d,(ix+1)            ; DE = ink 0
        ld    l,(ix+2)
        ld    h,(ix+3)            ; HL = ink 1
        ld    a,(ix+4)
        ld    iyl,a
        ld    a,(ix+5)
        ld    iyh,a               ; IY = ink 2
        ld    a,(ix+6)
        ld    b,(ix+7)
        ld    ixl,a
        ld    ixh,b               ; IX = ink 3
        ld    b,GA_PORT >> 8
        ld    (sf_sp),sp
        call  sf_sync             ; SPLIT-SYNC: a fixed point at line 14
        ld    sp,ASIC_PAL+8       ; (interrupts are off again)
        ld    a,SF_DM
sfr_m:
        dec   a
        jr    nz,sfr_m
        out   (c),c               ; the mode - mid line 15 (latched at HSYNC)
        ld    a,SF_DI
sfr_i:
        dec   a
        jr    nz,sfr_i
        push  ix                  ; ink 3, 2, 1, 0 - sf_switch's time
        push  iy
        push  hl
        push  de
        ld    sp,(sf_sp)
        pop   iy
        ret

; SPLIT-SYNC (2026-11-21): A = a raster line.  The split interrupt's entry
; jitters with the instruction it interrupts (up to ~6 us, on real hardware
; the corner / "W" glitch); this sets PRI to line A and HALTs - an interrupt
; taken from HALT is ~1 us exact - and split_handler returns straight here
; (SF_SYNC).  The caller's switch then runs from a fixed beam position.
; The split handler wrote the resync line to PRI at its start (it must
; precede that line's trigger).  Clobbers A (AF on the nested entry is
; saved / restored).
sf_sync:
        ld    a,1
        ld    (SF_SYNC),a
        ei
        halt
        ret


; PER-FRAME INPUT (2026-11-21): called once per frame from the verbs split's
; interrupt (after the music refill).  Pages cart bank 0 at 0x0000 with the
; ASIC visible (KMAP and the ROM-resident scan; the sprite registers), runs
; the scan (+ ks_post), then places the crosshair sprite; the handler's exit
; restores the interrupted mapping (RMR2_LIVE).  Clobbers AF, BC, DE, HL.
input_tick:
 ifdef  NO_KBD_SCAN
        ret                       ; MUSIC-HALF H6 test only: no PSG reads
 endif
        ld    a,0xB8
        ld    bc,GA_PORT
        out   (c),a
        jp    keyboard_scan_b     ; SPRITE-TEAR: the sprite moves at at_spr
; --- ScummEngine::processInput + the v2 processKeyboard tail, ported from the
; harness (the semantics are engine-verified via [playF]).  Clips the cursor,
; turns the button pulses into the click stat / ESC key, maps the key to
; stat -> var 39 (latching).
process_input:
        ld    hl,(MX)             ; clip MX to 0..319
        ld    a,h
        or    a
        jp    m,pi_mx0            ; MX < 0 (negative) -> clamp 0
        ld    de,319
        or    a
        sbc   hl,de               ; CY = 1 if MX < 319
        ld    hl,319
        jr    nc,pi_mxd           ; MX >= 319 -> clamp 319
        ld    hl,(MX)             ; inside
        jr    pi_mxd
pi_mx0:
        ld    hl,0
pi_mxd:
        ld    (MX),hl
        ld    hl,(MY)             ; clip MY to 0..199
        ld    a,h
        or    a
        jp    m,pi_my0
        ld    de,199
        or    a
        sbc   hl,de
        ld    hl,199
        jr    nc,pi_my2
        ld    hl,(MY)
        jr    pi_my2
pi_my0:
        ld    hl,0
pi_my2:
        ld    (MY),hl
        xor   a                   ; stat = 0, then the buttons
        ld    (STAT),a
        ld    (STAT+1),a
        di                        ; PER-FRAME INPUT: the interrupt latches
        ld    a,(RBTN)            ; pulses into these bytes - snapshot and
        ld    b,a                 ; clear them in one short protected step
        and   0xFD                ; (a pulse is either in the snapshot or
        ld    (RBTN),a            ; kept for the next pass, never lost)
        ld    a,(LBTN)
        ld    c,a
        and   0xFD
        ld    (LBTN),a
        ei
        bit   1,b                 ; the right click's pulse
        jr    z,pi_nor
        ld    a,27
        ld    (KEYHIT),a          ; right click = the ESC key (v<=3)
pi_nor:
        bit   1,c
        jr    z,pi_nol
        ld    hl,0x8000
        ld    (STAT),hl           ; stat = MBS_LEFT_CLICK
pi_nol:
        ld    a,(KEYHIT)          ; the key: stat = the code; RETURN+on = click
        or    a
        jr    z,pi_kdone
        ld    (pi_k),a
        cp    27                  ; ESC with var 40 (cutsceneExitKey) set:
        jr    nz,pi_nesc          ; abortCutscene, stat = var 40
        ld    hl,(VARS+80)
        ld    a,h
        or    l
        jr    z,pi_nesc
        call  ibank_in            ; cut_abort + FRFLAGS live in bank 5
        call  cut_abort
        call  ibank_out
        ld    hl,(VARS+80)
        ld    (STAT),hl
        jr    pi_kvar
pi_nesc:
        ld    a,(pi_k)
        cp    13
        jr    nz,pi_k1
        ld    a,(CURST)
        or    a
        jr    z,pi_k1
        ld    hl,0x8000
        ld    (STAT),hl
        jr    pi_kvar
pi_k1:
        ld    a,(pi_k)
        ld    hl,STAT
        ld    (hl),a              ; stat = the key's code
        xor   a
        inc   hl
        ld    (hl),a
pi_kvar:
        ld    a,(STAT)            ; stat != 0 -> var 39 = stat (LATCHING)
        ld    (VARS+78),a         ; var 39 = VAR_KEYPRESS
        ld    a,(STAT+1)
        ld    (VARS+79),a
pi_kdone:
        xor   a
        ld    (KEYHIT),a          ; the key is consumed (one event per press)
        ret
pi_k:           defb 0

; --- update the crosshair sprite's position from the (clipped) cursor.  The
; ASIC stays visible (RMR2 0xB8) during the game loop, so the channel-0 X/Y
; registers are written live each pass.
 endif

 if     RENDER_EN
; ==================== the text renderer (moved from the renderer block:
; the renderer is at its 0xBE00 ceiling, and these are called per-pass from
; the scheduler, which lives in this block) ================================

 endif

; ==================== GFX-GLITCH step 2b (2026-11-21): the redraw window
 if     RENDER_EN
; A script changed the state of an object in the current room (OBJ_REDRAW):
; redraw only its rectangle (DIRTY_*, the union of the changed objects) -
; background cells from the decoded maps, then the objects by their live
; state, clipped to it (the engine's markObjectRectAsDirty) - in
; render_room's staging state.  Leaves config 0 and the normal mapping (the
; caller re-pages bank 5) and the whole-band window.
rr_objredraw:
        ld    a,(OBJ_REDRAW)
        or    a
        ret   z
        xor   a
        ld    (OBJ_REDRAW),a
        ld    a,0xC4               ; the staging state: bank 4 (RES, OBJ_TMP)
        call  cfg_set
        ld    a,0xA0               ; cart bank 0 at 0x0000, ASIC hidden: the
        call  rm_set               ; window helpers run from ROM (IRQ-2B)
        call  rro_rect             ; CLOCK-REDRAW (2026-11-21): the first
        ld    hl,DIRTY2_X0         ; rectangle, then the second (a change
        ld    de,DIRTY_X0          ; disjoint from the first - the fish and
        ld    bc,4                 ; the clock: one union spanned the window
        ldir                       ; between them, erased and redrawn)
 ifdef  PLAYABLE
        call  rro_rect2            ; DREAM-ARM: then the draw queue emptied
 else
        call  rro_rect
 endif
        jr    rro_done
rro_done:
        call  rb_full              ; the whole band again (still bank 0)
        ld    a,0xC0               ; the display/work map again
        call  cfg_set
        ld    a,(RMR2_BASE)
        jp    rm_set
 endif

; ==================== GATE B step 4 (2026-11-21): the script pages (the main
; block - always mapped; reached from the main loop and bank-5 code alike).
 if     RENDER_EN
; Map the current slot's script page: SPAGE_TAB[(CURSLOT - SLOTS - 1) / 4];
; 0 = a window script (the room page) - the mapping stays.  A, F clobbered;
; BC, DE, HL preserved.
cur_page_in:
        push  hl
        push  de
        ld    hl,(CURSLOT)
        ld    de,-(SLOTS+1)
        add   hl,de               ; 4 * the slot index
        jr    nc,cpi_none         ; POWERON-CURSLOT (2026-11-21): no slot -
        srl   h                   ; the boot's top level (CURSLOT 0) - means
        rr    l                   ; no page; an index from a CURSLOT outside
        srl   h                   ; the table read SPAGE_TAB's neighbours (on
        rr    l                   ; MAME 0xFF -> RMR2_BASE 0xFF, a RAM config
        ld    a,h                 ; write: the boot ran into the screen's RAM)
        or    a
        jr    nz,cpi_none
        ld    a,l
        cp    NUM_SLOTS
        jr    nc,cpi_none
        ld    de,SPAGE_TAB
        add   hl,de
        ld    a,(hl)
        jr    cpi_have
cpi_none:
        xor   a
cpi_have:
        pop   de
        pop   hl
        or    a
        ret   z
; A = a script page (1-7) -> RMR2_BASE = 0xB8 | page, mapped now with the
; ASIC visibility in force (bank 5 in = hidden: ibank_in's 0xE7 form); a
; trace marker 0x8000 + page when the page changes.  A, F clobbered.
spage_set:
        push  hl
        ld    hl,SPAGE_CUR
        cp    (hl)
        jr    z,sps_out           ; already mapped
        ld    (hl),a
        push  de
        ld    e,a
        ld    d,0x80
        call  trace_de            ; the page marker (preserves all)
        pop   de
        or    0xB8
        ld    (RMR2_BASE),a
        ld    a,(CFG_LIVE)
        cp    0xC5
        ld    a,(RMR2_BASE)
        jr    nz,sps_map
        and   0xE7                ; bank 5 in: ASIC hidden
sps_map:
        call  rm_set
sps_out:
        pop   hl
        ret
 endif

; ==================== OBJ-775 (2026-11-21): the 16-bit object id helpers.
; In the main block: the interpreter, the fsrc block and the fx route block
; (bank 5 on the full cart) all reach it.
; BC = object id -> HL = &OBJTAB[id] (owner = low nibble, state = high
; nibble).  An id >= OBJ_N gets a scratch byte reset to 0 (no such object:
; owner 0, state 0).  A, BC, DE preserved.
obj_ent:
        ld    hl,OBJ_N-1
        or    a
        sbc   hl,bc
        jr    c,oe_out
        ld    hl,OBJTAB
        add   hl,bc
        ret
oe_out:
        ld    hl,oe_dummy
        ld    (hl),0
        ret
oe_dummy:       defb 0
 ifdef  PLAYABLE
; TERMINAL-TICKET-LINE H4: the dialogue drawer's codes 4-7 (A = the code,
; HL = its parameter byte, DE = the line, B = the room left).  Code 4: the
; number pr2_fmt formatted at print time (DLG_NUM, NUL-ended); code 6: the
; object's name (c47_6, MSG-OBJNAME); 5 and 7 (verb name / string - one
; message uses 7, none 5) are skipped.  Back to du_ch past the parameter.
du_c47:
        cp    6
        jr    z,c47_6
        cp    4
        jr    nz,c47_x
        push  hl
        ld    hl,DLG_NUM
c47_l:  ld    a,(hl)
        or    a
        jr    z,c47_e
        ld    (de),a
        inc   de
        dec   b
        inc   hl
        jr    c47_l
c47_e:  pop   hl
c47_x:  inc   hl
        jp    du_ch
; MSG-OBJNAME (owner, 2026-11-28): code 6 - the NAME of the object whose
; number is in the variable the parameter byte names (ScummVM v2
; convertNameMessage); resolved as the line is drawn (at the print), then
; copied by code 4's loop.  obj_name (the banked window, mapped while
; display_dialog runs) finds room and inventory objects alike.  No code-6
; byte in the game has bit 7 (a trailing space): none is added.
c47_6:  push  hl
        push  bc
        push  de
        ld    bc,(DLG_OBJ)         ; TEXT-WETSUIT: the object read at the print
        call  obj_name             ; HL = its name (empty when absent)
        pop   de
        pop   bc
        jr    c47_l
; pr2_fmt's digit: HL -= -BC until it borrows; a leading zero is dropped
; (nothing written yet: DE still at DLG_NUM).
pf_d:   ld    a,'0'-1
pf_l:   inc   a
        add   hl,bc
        jr    c,pf_l
        sbc   hl,bc
        cp    '0'
        jr    nz,pf_p
        ld    a,e
        cp    low(DLG_NUM)
        ret   z
        ld    a,'0'
pf_p:   ld    (de),a
        inc   de
        ret
; PICOGX-SAVE: the module's code (cart bank 0) to its RAM home, then run it
; (C = the action).  Interrupts off from here - the module's data would be in
; reach of a handler - their state, and the action, handed over on the stack
; (P/V = IFF2, from ld a,i); cart bank 0 stays mapped (the module copies its
; data image next, then restores RMR2 at its exit).
pgx_go: ld    a,i
        push  af
        di
        push  bc
        ld    bc,GA_PORT
        ld    a,0xA0              ; cart bank 0 at 0x0000 (the images)
        out   (c),a
        call  sl_blank0           ; SAVELOAD-BLANK: the screen black
        ld    hl,pgx_code_img
        ld    de,PGC
        ld    bc,pgx_code_len
        ldir
        jp    pgx_run
 endif
main_end:
        ent
main_len        equ   main_end-main
 if     RENDER_EN
        assert main_len < 0x0FE0        ; must not reach the flags at 0x8FE0
        assert DELAYS == SLOTS + 0x140  ; h_delay maps CURSLOT -> +0x13F
        assert TRACE + 512 <= SCRIPT
        assert IV_VERB + 1 <= TRACE + 512   ; TICKET-INV: inside the trace area
        assert DLG_NUM + 16 <= SCRIPT       ; H4: the digit buffer, the trace tail
        assert (ON_BUF >> 8) == (IBUF >> 8) ; (the bridges return their low bytes)
        assert FLASHL + 2 <= TRACE
 ifdef  PLAYABLE                         ; DARK-B: the window's code is PLAYABLE only
        assert FW_RD + fw_rd_len <= FW_STG && FW_STG < TRACE   ; LIGHT-OPT O1
        assert FW_NEW > DIRTY2_X0 + 3 && FW_NEW + 5 <= VNAMES  ; 0x94FA-0x94FE
        assert FW_H < RB_X0 && FW_H < SPAGE_TAB      ; 0x9489-0x948E
 endif
        assert SBASE + BUNDLE_LEN <= 0x3FF0   ; read in place from bank 1
                                              ; (below the blob pointer table)
 else
        assert main_end <= OBJTAB       ; OBJ-775: the harness's packed table
        assert OBJTAB + OBJ_N <= VARS   ; sits between the main block and VARS
        assert main_len < 0x2000        ; VARS live at 0xA000; the harness
                                        ; flags moved above the code region
        assert DELAYS == SLOTS + 0x140
        assert FLASHL + 2 <= TRACE
        assert SBASE + BUNDLE_LEN <= 0x4000   ; the bundle is read in place
                                              ; from the bank-1 window
 endif

; --- Stage F block: relocated to FMAIN (the RAM the bundle used to
; occupy).  The dispatch table jumps here by absolute address; the
; helpers it calls (resolve_*, varaddr, adv_ix, inst_done) live in the
; main block and are called across the two blocks.
fsrc_code:
 if     RENDER_EN
        disp  IBANK               ; the interaction block lives in bank 5
 else
        disp  FMAIN               ; the harness's free 0xA8C0 region
 endif
fmain:
; ================= Stage F: interaction/input ==============================
; Semantics from the engine source (script_v2.cpp/object.cpp/verbs.cpp/
; input.cpp), verified against data/trace_input.log through the reference
; replay [v1playF]; see STATUS.md for the full model.  Handlers are added
; in small assembled increments - this file must assemble green at every
; insert.

; 0xAC drawSentence: no operands.  The sentence-line redraw is display
; only - no script-visible state (v1ops.draw_sentence).
h_drawsent:
        ld    de,1
        jp    adv_ix

; 0x3D setActorElevation: actor (P1), signed elevation (P2).  Display
; only; nothing in the verified window reads it (v1ops.set_actor_elevation
; stores it, nothing reads it) - consume both operands.
h_elev:
        ld    a,(ix+1)
        call  resolve_byte_p1
        ld    a,(ix+2)
        call  resolve_byte_p2
        ld    de,3
        jp    adv_ix

; 0x4C waitForSentence: yield (pc stays on the opcode) while a sentence is
; queued (SENTNUM/SENTQC) or the sentence script 2 is running; else fall
; through (v1ops.wait_for_sentence).
h_waitsent:
        ld    a,(SENTNUM)
        or    a
        jr    nz,hws_wait
        ld    a,(SENTQC)
        or    a
        jr    nz,hws_wait
        ld    c,2
        call  script_running_q
        jr    c,hws_wait
        ld    de,1
        jp    adv_ix
hws_wait:
        jp    yield_done

; C = script id: carry set when a live (running or paused) slot carries it
; (the reference's is_script_running: a paused slot counts as running).
script_running_q:
        ld    hl,SLOTS
        ld    b,NUM_SLOTS
srq_loop:
        ld    a,(hl)              ; the id byte at record+0
        cp    c
        jr    z,srq_hit
        jr    srq_adv
srq_hit:
        inc   hl
        ld    a,(hl)              ; the status byte at record+1
        dec   hl
        dec   a                   ; running(1) / paused(2) count; dead (0 ->
        cp    0x7F                ; 0xFF) and every room-local slot (bit 7)
        ret   c                   ; do not - TOILET-SCROLL: ScummVM's
        jr    srq_adv             ; isScriptRunning counts GLOBAL / LOCAL only
                                  ; (object 258's slot, id byte 2, read as
                                  ; the sentence script)
srq_adv:
        inc   hl
        inc   hl
        inc   hl
        inc   hl
        djnz  srq_loop
        or    a                   ; carry clear: not running (SRQ-CCF: was
        ret                       ; ccf - the last slot's cp c decided it)

; 0x10/0x90 getObjectOwner: result byte, obj var-or-direct word (bit 7 set =
; the object operand is a VARIABLE byte, 3 bytes; clear = a direct word, 4
; bytes).  vars[result] = OBJOWNER[obj low] zero-extended
; (v1ops.get_object_owner).  Until 2026-11-20 this stored the object id
; itself and 0x10 had no dispatch entry (Z80-OWNER-AUDIT).
h_getowner:
        ld    e,(ix+2)
        ld    d,(ix+3)            ; the direct word's high byte (var form: unused)
        call  resolve_word_p1     ; BC = obj
        call  obj_ent             ; HL = &OBJTAB[id] (OBJ-775)
        ld    a,(hl)
        and   0x0F                ; the owner: the low nibble
        ld    c,a
        ld    b,0
        ld    a,(ix+1)            ; the result var (always direct)
        call  varaddr
        ld    (hl),c
        inc   hl
        ld    (hl),b
        ld    de,4
        bit   7,(ix+0)
        jr    z,gow_adv
        dec   e                   ; the var form: 3 bytes
gow_adv:
        jp    adv_ix

; 0x0A assignVarWordIndirect: result byte names a VARIABLE whose VALUE is
; the target var index; then a direct signed word (0x0A's operand bits are
; clear) stored there (v1ops.assign_var_word_indirect).
h_asgnwi:
        ld    a,(ix+1)
        call  varaddr
        ld    c,(hl)              ; vars[result] low byte = the target index
        inc   hl
        ld    b,(hl)
        ; the target index < 256 (assertRange); B must be 0
        ld    a,(ix+2)            ; the direct word's low byte
        ld    e,a
        ld    a,(ix+3)
        ld    d,a
        push  bc
        ld    a,c
        call  varaddr             ; HL = &vars[target]
        pop   bc
        ld    (hl),e
        inc   hl
        ld    (hl),d
        ld    de,4
        jp    adv_ix

; 0xCC pseudoRoom: index byte, then bytes until 0; entries >= 0x80 store
; _resourceMapper[j & 0x7F] = i (v1ops.pseudo_room).  The mapper only
; affects room loads with room >= 0x80, which the port never issues - the
; writes land in RESMAP for faithfulness.
h_pseudoroom:
        push  ix
        pop   hl
        inc   hl                  ; past the opcode
        ld    a,(hl)              ; the index byte
        ld    (prm_idx),a
        inc   hl                  ; HL = the first list byte
        push  hl                  ; the walk pointer
prm_loop:
        pop   hl
        ld    a,(hl)
        inc   hl
        push  hl
        or    a
        jr    z,prm_done
        or    a                   ; bit 7 set? (or a set the flags above)
        jp    m,prm_store
        jp    prm_loop
prm_store:
        and   0x7F
        ld    e,a
        ld    d,0
        push  hl
        ld    hl,RESMAP
        add   hl,de
        ld    a,(prm_idx)
        ld    (hl),a
        pop   hl
        jp    prm_loop
prm_done:
        pop   hl                  ; the walk pointer, past the terminator
        push  ix
        pop   de
        or    a
        sbc   hl,de               ; HL = the consumed length
        push  hl
        pop   de
        jp    adv_ix
prm_idx:         defb 0

; 0x22/0xA2 saveLoadGame: result byte, action (0x22 direct byte / 0xA2
; variable byte).  slot = (a & 0x1F) + 1 (v<=2); sub-op = a & 0xE0:
; 0x00 -> 100 (num slots), 0x20 -> 3 (drive), 0xC0 -> 7 (no savegame);
; 0x40/0x80 (real load/save) stop loudly (v1ops.save_load_game).
h_saveload:
        ld    a,(ix+2)
        call  resolve_byte_p1     ; BC = the action
        ld    a,c
        and   0xE0
        ld    hl,100
        jr    z,sl_store
        cp    0x20
        jr    nz,sl_c0
        ld    hl,3
        jr    sl_store
sl_c0:
        cp    0xC0
        jr    nz,sl_bad
 ifdef  PLAYABLE
        ld    hl,6                ; LOAD-NOSAVES: "the save exists" - the load
 else                             ; goes on (a PicoGX save is validated there,
        ld    hl,7                ; the passwords are asked there)
 endif
sl_store:
        ld    a,(ix+1)            ; the result var (always direct)
        ld    b,h
        ld    c,l                 ; BC = the value (varaddr clobbers HL)
        call  varaddr             ; HL = VARS + var*2
        ld    (hl),c              ; store the value low byte
        inc   hl
        ld    (hl),b              ; store the value high byte
        ld    de,3
        jp    adv_ix
sl_bad:
 if     RENDER_EN
 ifdef  PLAYABLE
        ; PICOGX-SAVE (D5'): with a PicoGX the whole state goes to / comes
        ; from its save, inside this opcode as ScummVM's o4_saveLoadGame
        ; (src/pgxsave.inc).  SAVE-PLAN (owner 2026-11-26): no passwords -
        ; else a disk drive (src/dsksave.inc); without either the screen
        ; says saves need one.
        push  bc                  ; (pgx_go does not keep C - the action;
        call  pgx_go              ; MAME: C = 0, so a disk LOAD saved)
        pop   bc
        jp    c,sl_rst            ; restored: a new pass (SAVELOAD-FRESH)
        cp    0xFF
        jr    z,sl_dsk            ; no PicoGX: a disk drive?
        ld    l,a
        ld    h,0
        jp    sl_store
sl_dsk:
        push  bc
        call  dsk_go              ; DISK-SAVE (src/dsksave.inc via sd_data)
        pop   bc
        jp    c,sl_rst            ; restored: a new pass (SAVELOAD-FRESH)
        cp    0xFF
        ld    l,a                 ; (SAVE-MSG: the failure's reason - script
        ld    h,0                 ; 8 prints it at the top)
        jp    nz,sl_store
        ld    l,25                ; SAVE-MSG: no disk controller either -
        jp    sl_store            ; SL_NODEV, script 8's line (owner: no
sl_none:                          ; messages at the bottom)
 endif
        ld    a,c                 ; C = the action (0x40 load / 0x80 save)
        and   0xE0                ; DISK-SAVE: the success values - the save
        cp    0x40                ; screen's script re-runs a failed action
        ld    l,3                 ; forever (2 / 5 looped it); the message
        jr    z,sl_nm             ; says why, a "loaded" with nothing
        ld    l,0                 ; restored goes back to the game
sl_nm:
        push  hl
        call  sv_none             ; the message (src/sd_data.inc)
        pop   hl
        ld    a,7                 ; REDRAW-ON-CHANGE: the message is on the
        ld    (RD_DIRTY),a        ; verbs band
        ld    (RD_SHOWN),a        ; USERSTATE-COST: (text to clear if off)
        ld    h,0
        jp    sl_store
 else
        jp    unsized             ; the loud-stop marker 0xEE
 endif

; 0x98 o2_restart: restart the game (ScummVM restart()).  On the cartridge
; there is no OS to return to, so "restart" is a full reboot - jump to the ROM
; entry, which re-runs the boot (unlock, block relocation, room render).
; Full-cart only: the harness never reboots and its fsrc+route budget is tight.
 if     RENDER_EN
h_restart:
        di
        ld    a,0xA0               ; cart bank 0 at 0x0000 (entry is there),
        call  rm_set               ; ASIC hidden as in a bank-5 dispatch
        jp    entry
 endif

; fx_code.inc (getDist / goa_xy / faceActor / putActorAtObject /
; walkActorToActor): the full cart carries it at the end of the bank-5
; routing block (route_src, SD_DISP), the harness in its XMAIN block.

; 0x4A chainScript: script (var-or-direct byte, P1).  stopScript(the current
; script's number) then runScript(script) inline to its first yield
; (v1ops.chain_script).  start_script_inline stops the new id's own slots
; first, exactly like the reference's start_script - so only the CURRENT
; script's number needs an explicit stop here.
h_chain:
        ld    a,(ix+1)
        call  resolve_byte_p1     ; BC = the new script id
        ld    a,c
        ld    (ch_id),a
        ld    hl,(CURSLOT)        ; CURSLOT points at the slot's status byte,
        dec   hl                  ; so the id sits one below it
        ld    c,(hl)              ; C = the current script's number
        call  script_stop         ; stopScript(current) - kills this slot too
        ld    a,(ch_id)
        ld    c,a
        ld    de,2
        add   ix,de
        call  inst_store          ; the parent's final pc, stored before the
                                    ; inline run (the dead slot's record write
                                    ; is inert - the engine's order preserved)
        jp    ssi_ret0            ; NESTED-B5: the run, then the handler's
                                  ; return from the MAIN block (A = 0)
ch_id:          defb 0

; --- object table lookups ---------------------------------------------------
; The current room's OBJDATA blob (via OBJDATA_PTR): [count][count x 6-byte
; dir: id_lo id_hi off(2) len(2)][OBCD blobs].  The OBCD header: x/y/w/h
; cell bytes at +6..+9 (*8), flags at +10, parent at +11, walk_x/walk_y
; s16 at +12..15 (v1ref.parse_room, engine-verified by [v1playF]).

; GFX-GLITCH step 2b: obj_dirty's helpers (fx_code.inc; space - both blocks
; are bank 5).  od_empty: DIRTY_* = an empty rectangle (X0/Y0 high, X1/Y1
; low).  od_min / od_max: (HL) = min / max((HL), A), then HL + 1.
 if     RENDER_EN
od_empty:
        ld    hl,DIRTY_X0
od_emptyhl:                        ; (CLOCK-REDRAW: HL = the rectangle)
        ld    (hl),0xFF
        inc   hl
        ld    (hl),0
        inc   hl
        ld    (hl),0xFF
        inc   hl
        ld    (hl),0
        ret
od_min:
        cp    (hl)
        jr    nc,odm
        ld    (hl),a
odm:
        inc   hl
        ret
od_max:
        cp    (hl)
        jr    c,odx
        ld    (hl),a
odx:
        inc   hl
        ret
 endif
; GFX-GLITCH step 2b: obj_live and slot_id moved here from the main block
; (space; every caller is a handler, bank 5 mapped).
; obj_live: BC = object id -> A = its live slot + 1, NZ; A = 0, Z = absent.
; A scan of the live table by BOTH id bytes (OBJID/OBJIDH), last slot first
; - the old OBJLOOK map kept the last of duplicate ids (room 19 lists 384
; twice); a low-byte key cannot work (room 15 holds 58 and 314).
; BC preserved; DE, HL clobbered.
; OBJLIVE-FAST (2026-12-10): the low-byte scan by cpdr (6 us a slot, was 16).
obj_live:
        ld    a,(OBJCNT)
        or    a
        ret   z
        push  bc
        ld    d,b                 ; D = the id's high byte
        ld    e,c                 ; E = its low byte
        ld    c,a
        ld    b,0                 ; BC = the live count
        ld    hl,OBJID-1
        add   hl,bc               ; HL = the last live slot's low byte
os_loop:
        ld    a,e
        cpdr                      ; on a hit: Z, BC = the slot, HL = its byte - 1
        jr    nz,os_out           ; no low byte matched: absent
        push  hl
        push  bc                  ; C = the slot (B = 0: OBJCNT <= OBJMAX)
        ld    bc,OBJMAX+1
        add   hl,bc               ; HL = the slot's OBJIDH byte
        ld    a,(hl)
        pop   bc
        pop   hl
        cp    d
        jr    z,os_hit
        ld    a,c
        or    a
        jr    nz,os_loop          ; slots below this one left
os_out:
        pop   bc
        xor   a                   ; Z: absent
        ret
os_hit:
        ld    a,c
        inc   a                   ; NZ: A = slot + 1
        pop   bc
        ret
; A = live slot -> BC = its full object id.  DE, HL clobbered.
slot_id:
        ld    e,a
        ld    d,0
        ld    hl,OBJID
        add   hl,de
        ld    c,(hl)
        ld    hl,OBJIDH
        add   hl,de
        ld    b,(hl)
        ret

; BC = object id (word) -> HL = the OBCD's address; carry set = absent.
; BOTH id bytes must match - the reference's dict lookup is by full id,
; which is what the parent chain walks on (v1ref.find_object).
obj_obcd:
        ld    a,b
        ld    (oo_hi),a
        ld    hl,(OBJDATA_PTR)
        ld    a,(hl)
        or    a
        scf
        ret   z
        ld    (oo_cnt),a
        inc   hl
oo_scan:
        ld    a,(hl)              ; id lo
        cp    c
        jr    nz,oo_next
        inc   hl
        ld    a,(hl)              ; id hi
        ld    e,a
        ld    a,(oo_hi)
        cp    e
        jr    z,oo_found
        dec   hl
oo_next:
        ld    de,6
        add   hl,de
        ld    a,(oo_cnt)
        dec   a
        ld    (oo_cnt),a
        jr    nz,oo_scan
        scf
        ret
oo_found:
        inc   hl                  ; past id hi -> the offset (HL was already
                                  ; ON id hi: a second inc read offset_hi |
                                  ; size_lo << 8 - HYPOTHESES 2026-11-20 H2)
        ld    e,(hl)
        inc   hl
        ld    d,(hl)
        ld    hl,(OBJDATA_PTR)
        add   hl,de
        or    a                   ; carry clear
        ret
oo_hi:          defb 0
oo_cnt:         defb 0

; Rebuild the live object table from the current room's OBJDATA directory
; (the reference's m.objs, rebuilt at every loadRoom in directory order -
; the order find_object scans).  Fills OBJCNT/OBJID/OBJIDH/OBJXY; obj_live
; scans only up to OBJCNT, so the PREVIOUS room's objects are "absent".
; OBCD geometry (ScummEngine_v4::resetRoomObject, v<=2, ptr = OBCD-2): x at
; +7 (*8), y at +8 (&0x7F, *8), w at +9 (*8), h at +13 (&0xF8, px), parent at
; +10, walk_x at +11 (*8), walk_y at +12 (&0x1F, *8).  Engine-verified by
; [v1playGame] (the door findObject) and [v1playF].
load_objs:
        xor   a                   ; OBJ-775: no OBJLOOK map any more (obj_live
        ld    (OBJCNT),a          ; scans OBJID/OBJIDH up to OBJCNT)
        ld    hl,(OBJDATA_PTR)
        ld    a,(hl)
        cp    OBJMAX+1
        jr    c,lo_cntok
        ld    a,OBJMAX            ; never past the table (mkbank1 refuses such
lo_cntok:                         ; a room; this only guards the RAM)
        ld    (OBJCNT),a          ; 0 = no object directory
        or    a                   ; Z = (count == 0)
        ret   z
        ld    b,a                 ; B = the directory entry counter
        inc   hl                  ; HL = the first directory entry
        xor   a
        ld    (lo_slot),a
lo_entry:
        ld    c,(hl)              ; C = the id's low byte
        push  bc
        push  hl                  ; the directory walk pointer
        ld    a,(lo_slot)
        ld    e,a
        ld    d,0
        ld    hl,OBJID
        add   hl,de
        ld    (hl),c              ; OBJID[slot] = id lo
        pop   de                  ; DE = the directory entry (OBJ-775)
        push  de
        inc   de
        ld    a,(de)              ; the id's high byte
        ld    de,OBJIDH-OBJID
        add   hl,de
        ld    (hl),a              ; OBJIDH[slot] = id hi
        pop   hl
        pop   bc
        inc   hl
        inc   hl
        ld    e,(hl)
        inc   hl
        ld    d,(hl)              ; DE = the OBCD's offset within OBJDATA
        inc   hl
        inc   hl
        inc   hl                  ; HL = the next entry's id lo (6-byte entry)
        push  hl
        push  bc
        push  de
        pop   hl                  ; HL = DE (the OBCD's offset)
        ld    bc,(OBJDATA_PTR)
        add   hl,bc               ; HL = the OBCD's base
        ld    bc,7
        add   hl,bc               ; HL = &x cells (OBCD+7)
        ld    a,(hl)
        ld    l,a
        ld    h,0
        add   hl,hl
        add   hl,hl
        add   hl,hl
        ld    (lo_x8),hl
        ld    hl,(OBJDATA_PTR)    ; recompute: &y cells (OBCD+8) - the *8
        add   hl,de               ; shifts destroyed the address
        ld    bc,8
        add   hl,bc
        ld    a,(hl)
        and   0x7F                ; y cell byte (bit 7 is the parent-state flag)
        ld    l,a
        ld    h,0
        add   hl,hl
        add   hl,hl
        add   hl,hl
        ld    (lo_y8),hl
        ld    hl,(OBJDATA_PTR)    ; recompute: &walk_x (OBCD+11) - the y*8
        add   hl,de               ; shifts destroyed the OBCD address
        ld    bc,11
        add   hl,bc
        ld    a,(hl)              ; walk_x cell byte at OBCD+11
        ld    l,a
        ld    h,0
        add   hl,hl
        add   hl,hl
        add   hl,hl               ; *8
        ld    (lo_wx),hl
        ld    hl,(OBJDATA_PTR)    ; recompute: &walk_y (OBCD+12)
        add   hl,de
        ld    bc,12
        add   hl,bc
        ld    a,(hl)              ; walk_y cell byte at OBCD+12
        and   0x1F
        ld    l,a
        ld    h,0
        add   hl,hl
        add   hl,hl
        add   hl,hl               ; *8
        ld    (lo_wy),hl
        ; the OBJXY slot: x, y, walk_x, walk_y
        ld    a,(lo_slot)
        ld    l,a
        ld    h,0
        add   hl,hl
        add   hl,hl
        add   hl,hl               ; slot*8 (the slot index, not the base)
        ld    de,OBJXY
        add   hl,de               ; HL = &OBJXY[slot]
        ld    bc,(lo_x8)
        ld    a,c
        ld    (hl),a
        inc   hl
        ld    a,b
        ld    (hl),a
        inc   hl
        ld    bc,(lo_y8)
        ld    a,c
        ld    (hl),a
        inc   hl
        ld    a,b
        ld    (hl),a
        inc   hl
        ld    bc,(lo_wx)
        ld    a,c
        ld    (hl),a
        inc   hl
        ld    a,b
        ld    (hl),a
        inc   hl
        ld    bc,(lo_wy)
        ld    a,c
        ld    (hl),a
        inc   hl
        ld    a,b
        ld    (hl),a
        pop   bc                  ; the entry counter
        pop   hl                  ; the next entry's id lo
        ld    a,(lo_slot)
        inc   a
        ld    (lo_slot),a
        dec   b
        jp    nz,lo_entry         ; jr out of range: lo_clearw sits below
        ret
lo_slot:        defb 0
lo_x8:          defw 0
lo_y8:          defw 0
lo_wx:          defw 0
lo_wy:          defw 0

; BC = the object id: INVTAB[INVCNT] = id (word), INVCNT++.  The list holds
; INV_MAX entries (80 on the cart, ScummVM's limit - INV-80) - overflow
; drops.  A duplicate id does NOT append twice: the reference's list holds
; one entry per object (addObjectToInventory removes before adding).
inv_append:
        push  bc                   ; save the object id (inv_remove clobbers BC)
        call  inv_remove
        ld    a,(INVCNT)
        cp    INV_MAX
        jr    nc,ia_full           ; overflow: drop the saved id
        ld    e,a
        ld    d,0
        push  de
        pop   hl
        add   hl,hl                 ; *2: the 16-bit entry stride
        ld    de,INVTAB            ; DE, not BC (the id is on the stack)
        add   hl,de
        pop   bc                   ; BC = the object id
        ld    (hl),c
        inc   hl
        ld    (hl),b
        ld    hl,INVCNT
        ld    a,(hl)
        inc   a
        ld    (hl),a
        ret
ia_full:
        pop   bc                   ; drop the saved id
        ret

 ifdef  PLAYABLE
; INV-GEN (2026-12-13): an inventory image input changed (INVTAB, an owner,
; INVOFF) - RD_DIRTY bit 3; rd_inventory walks INVTAB again (src/redraw.inc).
; Clobbers HL.
inv_mark:
        ld    hl,RD_DIRTY
        set   3,(hl)
        ret
 endif
; BC = the object id: the first INVTAB entry carrying it closes up
; (the engine's removeObjectFromInventory)
inv_remove:
 ifdef  PLAYABLE
        call  inv_mark             ; INV-GEN: inv_append comes through here
 endif
        ld    (inv_tmp),bc         ; save the object id (the scan clobbers BC)
        ld    a,(INVCNT)
        or    a
        ret   z
        ld    (inv_cnt),a
        xor   a
        ld    (inv_i),a
invr_scan:
        ld    a,(inv_i)
        ld    e,a
        ld    d,0
        push  de
        pop   hl
        add   hl,hl
        ld    bc,INVTAB
        add   hl,bc
        ld    a,(hl)              ; entry low
        push  hl
        ld    hl,inv_tmp
        cp    (hl)                ; vs the object id low
        pop   hl
        jr    nz,invr_next
        inc   hl
        ld    a,(hl)              ; entry high
        push  hl
        ld    hl,inv_tmp+1
        cp    (hl)                ; vs the object id high
        pop   hl
        jr    z,invr_hit
invr_next:
        ld    a,(inv_i)
        inc   a
        ld    (inv_i),a
        ld    c,a
        ld    a,(inv_cnt)
        cp    c
        jr    nz,invr_scan
        ret
invr_hit:
        ; the tail closes up: entries i+1..INVCNT-1 shift to i..
        ld    a,(inv_cnt)
        dec   a
        ld    (inv_cnt),a
        ld    a,(inv_i)
        ld    c,a
invr_shift:
        ld    a,(inv_cnt)       ; 'cp (nn)' is not a Z80 instruction - the
        cp    c                 ; old form compared against the CONSTANT
        jr    z,invr_end        ; 0x22, the label's low address byte
        ; INVTAB[c] = INVTAB[c+1] (INV-SHIFT, 2026-11-28: the copy ran the
        ; other way - INVTAB[c+1] = INVTAB[c] - so every removal smeared
        ; the removed slot's neighbour over the tail: duplicates (the bread
        ; 10x, the crumbs 17x by Mars) and lost entries - both helmets, the
        ; crystals, the shop's goods - found by E2E)
        ld    a,c
        inc   a
        ld    e,a
        ld    d,0
        push  de
        pop   hl
        add   hl,hl
        ld    de,INVTAB
        add   hl,de
        ld    a,(hl)
        ld    (inv_tmp),a
        inc   hl
        ld    a,(hl)
        ld    (inv_tmp+1),a
        ld    e,c
        ld    d,0
        push  de
        pop   hl
        add   hl,hl
        ld    de,INVTAB
        add   hl,de
        ld    a,(inv_tmp)
        ld    (hl),a
        inc   hl
        ld    a,(inv_tmp+1)
        ld    (hl),a
        inc   c
        jr    invr_shift
invr_end:
        ld    hl,INVCNT
        ld    a,(inv_cnt)
        ld    (hl),a
        ret
inv_cnt:        defb 0
inv_i:          defb 0
inv_tmp:        defw 0

; BC = the object id: carry clear when the inventory list carries it,
; HL = &OBJTAB[id] for the caller (owner = the low nibble); carry set = absent
inv_find:
        ld    a,(INVCNT)
        or    a
        scf
        ret   z
        ld    (inv_cnt),a
        xor   a
        ld    (inv_i),a
invf_scan:
        ld    a,(inv_i)
        ld    e,a
        ld    d,0
        push  de
        pop   hl
        add   hl,hl
        ld    de,INVTAB
        add   hl,de
        ld    a,(hl)
        cp    c
        jr    nz,invf_next
        inc   hl
        ld    a,(hl)
        cp    b
        jr    z,invf_hit
invf_next:
        ld    a,(inv_i)
        inc   a
        ld    (inv_i),a
        ld    hl,inv_cnt          ; INV-FIND-C: C keeps the id's low byte
        cp    (hl)                ; (the old `ld c,a` compared the next
        jr    nz,invf_scan        ; entries with the index)
        scf
        ret
invf_hit:
        call  obj_ent             ; HL = &OBJTAB[id] (OBJ-775; owner = low
        or    a                   ; nibble) - carry clear
        ret


; 0xF5 findObject: result byte (direct), x (var-or-direct byte, P1, *8),
; y (var-or-direct byte, P2, *2).  vars[result] = find_object(px, py):
; the room's objects in table order, the untouchable state skipped, the
; parent chain walked while each parent's intrinsic state (mask 0x08)
; equals the child's recorded parentstate, the rectangle test only at
; parent 0 on the ORIGINAL object; 0 on no hit (v1ref.find_object).
h_findobj:
        ld    a,(ix+1)            ; the result variable (always direct)
        ld    (fo_res),a
        ld    a,(ix+2)
        call  resolve_byte_p1     ; BC = x (raw)
        ld    a,c
        ld    (fo_x),a
        ld    c,3                 ; y is always at +3: x is always one byte
fo_yoff:
        ld    b,0
        push  ix
        pop   hl
        add   hl,bc
        ld    a,(hl)
        call  resolve_byte_p2     ; BC = y (raw)
        ld    a,c
        ld    (fo_y),a
        ld    a,(fo_x)            ; px = x * 8
        ld    l,a
        ld    h,0
        add   hl,hl
        add   hl,hl
        add   hl,hl
        ld    (fo_px),hl
        ld    a,(fo_y)            ; py = y * 2
        ld    l,a
        ld    h,0
        add   hl,hl
        ld    (fo_py),hl
        xor   a
        ld    (fo_slot),a
fo_loop:
        ld    a,(fo_slot)
        ld    e,a
        ld    d,0
        ld    a,(OBJCNT)
        cp    e
        jp    c,fo_none           ; the table is exhausted: no hit
        jp    z,fo_none           ; FINDOBJ-OBO: slot == OBJCNT is stale
        ld    a,e
        call  slot_id             ; BC = the candidate's full id (OBJ-775)
        call  obj_ent
        ld    a,(hl)
        and   0x20                ; untouchable (2 << 4)
        jp    nz,fo_next          ; untouchable: skipped
        ld    a,(fo_slot)
        ld    (fo_b),a            ; the chain walk starts at this object
fo_walk:
        ld    a,(fo_b)
        call  slot_id             ; BC = the slot's full id (OBJ-775)
        call  obj_obcd
        jp    c,fo_next           ; a loaded slot without a directory entry:
                                  ; cannot happen, treated as no hit
        ld    bc,8
        add   hl,bc
        ld    a,(hl)              ; the y byte at OBCD+8: bit 7 = parent-state
        and   0x80
        jr    z,fo_ps0
        ld    a,0x80              ; OBJ-775: intrinsic 8 << 4
        jr    fo_ps1
fo_ps0:
        xor   a
fo_ps1:
        ld    (fo_psv),a          ; parentstate = 0x80 if bit 7 set, else 0
        ld    bc,2
        add   hl,bc               ; HL = OBCD+10
        ld    a,(hl)              ; the parent byte at OBCD+10
        ld    (fo_p),a
        or    a
        jp    z,fo_rect           ; parent 0: the rectangle test
 ifdef  PLAYABLE
        ld    a,(fo_p)            ; KAZOO H1: the parent is a 1-based INDEX
        dec   a                   ; into the room's object list (ScummVM
        ld    e,a                 ; _objs[parent]) = slot parent - 1
        ld    a,(OBJCNT)
        dec   a
        cp    e
        jp    c,fo_next           ; past the room's objects: chain ends
        ld    a,e
        ld    (fo_b),a
        call  slot_id             ; BC = the parent's id
        call  obj_ent
        ld    a,(hl)
        and   0x80                ; the parent's intrinsic state (8 << 4)
        ld    c,a
        ld    a,(fo_psv)
        cp    c
        jp    nz,fo_next          ; the parent's state differs: chain ends
        jp    fo_walk
 else
        ld    a,(fo_p)            ; the parent byte, zero-extended, as an
        ld    c,a                 ; object id (v1ref; FINDOBJ-PARENT)
        ld    b,0
        call  obj_ent
        ld    a,(hl)
        and   0x80                ; the parent's intrinsic state (8 << 4)
        ld    c,a
        ld    a,(fo_psv)
        cp    c
        jp    nz,fo_next          ; the parent's state differs: chain ends
        ; b = parent: the reference looks the FULL id up (objs[b]) - the
        ; parent byte zero-extended.  A parent byte can only ever name an
        ; object whose id is below 256, exactly like the reference's dict.
        ld    a,(fo_p)
        ld    e,a
        ld    d,0
        push  de
        pop   bc
        call  obj_obcd
        jp    c,fo_next           ; not in objs: chain ends
        call  obj_live            ; A = slot + 1 (both id bytes, OBJ-775)
        jp    z,fo_next           ; belt: a live id without a slot
        dec   a
        ld    (fo_b),a
        jp    fo_walk
 endif
fo_rect:
        ; the ORIGINAL object's rectangle: x/y from its OBJXY slot, w/h from
        ; its OBCD header (*8)
        ld    a,(fo_slot)
        ld    l,a
        ld    h,0
        add   hl,hl
        add   hl,hl
        add   hl,hl               ; slot*8
        ld    de,OBJXY
        add   hl,de               ; OBJXY + slot*8
        ld    (fo_sp),hl
        ld    a,(fo_slot)         ; the original's OBCD: w/h and the result id
        call  slot_id             ; BC = the full id (OBJ-775)
        call  obj_obcd
        jp    c,fo_next
        ld    (fo_id),bc          ; the result candidate: the full id
        ld    bc,9
        add   hl,bc
        ld    a,(hl)              ; w in cells at OBCD+9
        ld    l,a
        ld    h,0
        add   hl,hl
        add   hl,hl
        add   hl,hl
        ld    (fo_w),hl
        ld    hl,(OBJDATA_PTR)    ; h: height<<3 | actordir at OBCD+13
        add   hl,de               ; DE = the OBCD offset (obj_obcd)
        ld    bc,13
        add   hl,bc
        ld    a,(hl)
        and   0xF8                ; height in pixels (already <<3)
        ld    l,a
        ld    h,0
        ld    (fo_h),hl
        ld    hl,(fo_sp)          ; the rect x/y from the OBJXY slot
        ld    a,(hl)
        ld    (fo_ox),a
        inc   hl
        ld    a,(hl)
        ld    (fo_ox+1),a
        inc   hl
        ld    a,(hl)
        ld    (fo_oy),a
        inc   hl
        ld    a,(hl)
        ld    (fo_oy+1),a
        ; px >= x
        ld    hl,(fo_px)
        ld    de,(fo_ox)
        or    a
        sbc   hl,de
        jp    c,fo_next
        ; px < x + w
        ld    hl,(fo_ox)
        ld    de,(fo_w)
        add   hl,de
        ex    de,hl
        ld    hl,(fo_px)
        or    a
        sbc   hl,de
        jp    nc,fo_next
        ; py >= y
        ld    hl,(fo_py)
        ld    de,(fo_oy)
        or    a
        sbc   hl,de
        jp    c,fo_next
        ; py < y + h
        ld    hl,(fo_oy)
        ld    de,(fo_h)
        add   hl,de
        ex    de,hl
        ld    hl,(fo_py)
        or    a
        sbc   hl,de
        jp    nc,fo_next
        ; hit: vars[result] = the object's full id
        ld    a,(fo_res)
        call  varaddr
        ld    a,(fo_id)
        ld    (hl),a
        inc   hl
        ld    a,(fo_id+1)
        ld    (hl),a
        jr    fo_stride
fo_none:
        ld    a,(fo_res)
        call  varaddr
        ld    (hl),0
        inc   hl
        ld    (hl),0
fo_stride:
        ld    de,4                ; stride = opcode + result + x + y (4 always)
        jp    adv_ix
fo_next:
        ld    a,(fo_slot)
        inc   a
        ld    (fo_slot),a
        jp    fo_loop
fo_res:         defb 0
fo_x:           defb 0
fo_y:           defb 0
fo_px:          defw 0
fo_py:          defw 0
fo_slot:        defb 0
fo_b:           defb 0
fo_ps:          defb 0
fo_p:           defb 0
fo_psv:         defb 0
fo_sp:          defw 0
fo_id:          defw 0
fo_w:           defw 0
fo_h:           defw 0
fo_ox:          defw 0
fo_oy:          defw 0

; 0x05/0x45/0x85/0xC5 drawObject (ScummEngine_v2::o2_drawObject): obj
; (var-or-direct word, P1), x (var-or-direct byte, P2), y (direct byte - P3
; 0x20 is never set in these opcodes).  getObjectIndex: not in the room ->
; consume only.  If x != 0xFF: walk_x += x*8 - x_pos, x_pos = x*8, and the
; same for y (walk_y += y*8 - y_pos, y_pos = y*8).  Then every local object
; with the same x/y/w/h (this one included) loses the intrinsic bit 0x08,
; and this one gets it.  OBJXY slot = [x y walk_x walk_y], 16-bit pixels;
; w = OBCD+9 (cells), h = OBCD+13 & 0xF8 (pixels) - compared as raw bytes.
; Rewritten 2026-11-20 (BOARD Z80-DRAWOBJ): the old body stored y as yr*2
; through a clobbered HL (a stray write; OBJXY.y never changed), popped
; x_old/y_old swapped, read w/h at pre-v4 offsets, misaligned the other
; object's y read and scanned one slot past OBJCNT.
h_drawobj:
        ld    e,(ix+1)
        ld    d,(ix+2)
        call  resolve_word_p1     ; BC = obj
        ld    (do_obj),bc
        ld    a,(ix+0)
        and   0x80
        ld    c,2                 ; the var-form obj consumed one byte at +1,
        jr    nz,do_xyoff         ; so x sits at +2 (var) or +3 (direct)
        inc   c
do_xyoff:
        ld    b,0
        push  ix
        pop   hl
        add   hl,bc
        ld    a,(hl)
        call  resolve_byte_p2     ; C = x: a var under 0x40 (0x45/0xC5)
        ld    a,c
        ld    (do_xr),a
        inc   hl
        ld    a,(hl)
        call  resolve_byte_p3     ; AIRPORT-TERMINAL: y a var under 0x20
        ld    a,c                 ; (0x25/0x65/0xA5/0xE5)
        ld    (do_yr),a
        ld    bc,(do_obj)         ; getObjectIndex: the object's slot
        call  obj_live            ; (both id bytes, OBJ-775)
        jp    z,do_out            ; not in this room: consume only
        dec   a
        ld    (do_slot),a
        call  do_whs              ; D = w cells, E = h pixels (DRAWOBJ-WH)
        ld    (do_wh),de
        ld    a,(do_xr)
        cp    0xFF
        jr    z,do_scan           ; xpos == 0xFF: no move
        ld    a,(do_slot)
        call  do_xyp              ; HL = &OBJXY[slot].x
        ld    a,(do_xr)
        call  do_mv               ; x and walk_x; HL -> &y
        ld    a,(do_yr)
        call  do_mv               ; y and walk_y
do_scan:
        ld    a,(do_slot)
        call  do_xyp
        ld    de,do_xy
        ld    bc,4
        ldir                      ; do_xy = this object's x, y
        ; DRAWOBJ-SCAN (2026-12-10): every live slot by a pointer (B = the
        ; slots left, C = the slot), rejected on its x low byte; a match
        ; goes to do_same (fx_code.inc) for the full compare.  OBJCNT >= 1:
        ; the object itself is live.
        ld    a,(do_xy)
        ld    e,a                 ; E = x low
        ld    hl,OBJCNT
        ld    b,(hl)
        ld    c,0
        ld    hl,OBJXY
do_loop:
        ld    a,(hl)
        cp    e
        jr    nz,do_next
        push  bc
        push  de
        push  hl
        call  do_same
        pop   hl
        pop   de
        pop   bc
do_next:
        ld    a,l
        add   a,8
        ld    l,a
        jr    nc,do_nc
        inc   h
do_nc:  inc   c
        djnz  do_loop
do_setbit:
        ld    bc,(do_obj)         ; objstate[obj] |= 0x08 (OBJTAB bit 7)
        call  obj_ent
        set   7,(hl)
 ifdef  PLAYABLE
        ld    (DM_ID),bc          ; DREAM-POS: the staged record follows the
        ld    hl,(do_xr)          ; move and the window is its rectangle
        ld    (DM_X),hl           ; (L = x, H = y)
        ld    a,(do_slot)         ; DRAWOBJ-SLOT: the record by slot
        ld    hl,dm_b1
        call  snd_b1
 else
 if     RENDER_EN
        call  obj_dirty           ; GFX-GLITCH step 2: redraw (markObjectRectAsDirty)
 endif
 endif
do_out:
        ld    a,(ix+0)            ; stride = opcode + x + y + obj's width
        ld    c,4                 ;   (1 + 1 + 1 + 1 var / 2 direct)
        and   0x80
        jr    nz,do_s
        inc   c
do_s:
        ld    b,0
        push  bc
        pop   de
        jp    adv_ix

; A = slot -> HL = &OBJXY[slot] (DE clobbered)
do_xyp:
        ld    l,a
        ld    h,0
        add   hl,hl
        add   hl,hl
        add   hl,hl
        ld    de,OBJXY
        add   hl,de
        ret

; (do_whs: src/fx_code.inc, DRAWOBJ-WH H2 - the fsrc block is full)

; HL = &coord (x or y in an OBJXY slot), A = the new cell byte:
; walk (at coord+4) += A*8 - coord; coord = A*8.  Out: HL = &coord + 2.
do_mv:
        push  hl
        ld    l,a
        ld    h,0
        add   hl,hl
        add   hl,hl
        add   hl,hl
        ex    de,hl               ; DE = new
        pop   hl
        ld    c,(hl)
        ld    (hl),e
        inc   hl
        ld    b,(hl)              ; BC = old
        ld    (hl),d              ; coord = new
        push  hl
        ex    de,hl
        or    a
        sbc   hl,bc
        ex    de,hl               ; DE = new - old
        pop   hl
        inc   hl
        inc   hl
        inc   hl                  ; HL = &walk
        ld    c,(hl)
        inc   hl
        ld    b,(hl)              ; BC = walk
        push  hl
        ld    h,b
        ld    l,c
        add   hl,de
        ex    de,hl               ; DE = walk + delta
        pop   hl
        ld    (hl),d
        dec   hl
        ld    (hl),e
        dec   hl
        dec   hl                  ; HL = &coord + 2
        ret

do_obj:         defw 0
do_xr:          defb 0
do_yr:          defb 0
do_slot:        defb 0
do_xy:          defs 4
do_wh:          defw 0
; scummLoop_updateScummVars: var 30 = vm.x >> 3 (0..39); var 31 =
; (vm.y - 16) clamped to [-1,127] >> 1 (the main virtscreen's topline 16
; and height 128; outside -> -1 = 0xFFFF)
update_scumm_vars:
        ld    hl,(MX)
        srl   h
        rr    l
        srl   h
        rr    l
        srl   h
        rr    l                  ; MX >> 3 (the old body shifted twice)
        ld    a,l
        ld    (VARS+60),a        ; var 30 = MX >> 3
        xor   a
        ld    (VARS+61),a        ; the high byte 0 (the old body stored the
                                 ; low byte here too)
        ld    hl,(MY)
        ld    bc,16
        or    a
        sbc   hl,bc              ; HL = MY - 16 (the virtual mouse y)
        jr    c,usv_neg
        push  hl                 ; MY-16, saved across the range test
        ld    de,128
        or    a
        sbc   hl,de              ; >= 128?
        pop   hl                 ; restores MY-16; the carry survives the pop
        jp    nc,usv_negval      ; outside the band -> -1
        srl   h                  ; HL >> 1 (positive)
        rr    l
        jr    usv_store
usv_neg:
usv_negval:
        ld    hl,0xFFFF          ; -1
usv_store:
        ld    a,l
        ld    (VARS+62),a        ; var 31 = the virtual mouse y >> 1
        ld    a,h
        ld    (VARS+63),a
        ret

; ScummEngine::findVerbAtPos: the slots scanned high to low; curmode == 1,
; verbid != 0, saveid == 0, x in [left,right), y in [top,bottom).  The
; port's right/bottom stay 0 (drawVerbBitmap is display-only and never
; modelled), so the scan never matches - faithfully like the reference.
; Returns carry clear: HL = the matching verb's id; carry set: no hit.
find_verb_at_pos:
        ld    hl,(MX)
        srl   h
        rr    l
        srl   h
        rr    l
        srl   h
        rr    l                   ; x in 8-px cells: VERBTAB's left/right
        ld    (fvp_x),hl          ; are cells (exact - every edge is x * 8)
        ld    hl,(MY)
        ld    (fvp_y),hl
        ld    a,15                ; the slots scanned high to low
fvp_loop:
        ld    (fvp_i),a
        ld    e,a
        ld    d,0
        push  de
        pop   hl
        add   hl,hl
        add   hl,hl
        add   hl,hl               ; *8: the VERBTAB entry stride
        ld    bc,VERBTAB
        add   hl,bc
        ld    a,(hl)              ; verbid
        ld    (fvp_v),a
        or    a
        jp    z,fvp_next
        inc   hl
        ld    a,(hl)              ; key (unused by findVerbAtPos)
        inc   hl
        ld    a,(hl)              ; curmode
        dec   a
        jp    nz,fvp_next         ; curmode != 1: skip
        inc   hl
        ld    a,(hl)              ; saveid
        or    a
        jp    nz,fvp_next
        inc   hl
        ld    a,(hl)              ; left
        ld    (fvp_l),a
        inc   hl
        ld    a,(hl)              ; top
        ld    (fvp_t),a
        inc   hl
        ld    a,(hl)              ; right
        ld    (fvp_r),a
        inc   hl
        ld    a,(hl)              ; bottom
        ld    (fvp_b),a
        ld    a,(fvp_l)
        ld    c,a
        ld    a,(fvp_x)
        cp    c                   ; x - left: carry = x < left
        jp    c,fvp_next
        ld    a,(fvp_r)
        ld    c,a
        ld    a,(fvp_x)
        cp    c                   ; x - right: carry = x < right
        jp    nc,fvp_next
        ld    a,(fvp_t)
        ld    c,a
        ld    a,(fvp_y)
        cp    c                   ; y - top: carry = y < top
        jp    c,fvp_next
        ld    a,(fvp_b)
        ld    c,a
        ld    a,(fvp_y)
        cp    c                   ; y - bottom: carry = y < bottom
        jp    nc,fvp_next
        ; hit: HL = the verb's id
        ld    a,(fvp_v)
        ld    h,0
        ld    l,a
        or    a
        ret
fvp_next:
        ld    a,(fvp_i)
        or    a
        scf
        ret   z                   ; slot 0 was the last: no hit
        dec   a
        jp    fvp_loop
fvp_x:          defw 0
fvp_y:          defw 0
fvp_l:          defb 0
fvp_t:          defb 0
fvp_r:          defb 0
fvp_b:          defb 0
fvp_v:          defb 0
fvp_i:          defb 0

; ScummEngine::findInventory: the idx-th (1-based) object owned by `owner`
; in the inventory list's append order, 0 when absent.  (OF_OWNER_ROOM is
; 15, not 0; a room object is never in INVTAB, so it never matches.)  BC = the owner, E = idx;
; returns HL = the object's id (word) or 0.
find_inventory:
        ld    a,c
        ld    (fi_own),a          ; the owner byte (an actor number 1..12)
        ld    a,(INVCNT)
        or    a
        ld    hl,0
        ret   z
        ld    (fi_cnt),a
        ld    a,e
        ld    (fi_idx),a
        ld    a,1
        ld    (fi_n),a
        xor   a
        ld    (fi_i),a
fi_loop:
        ld    a,(fi_i)
        ld    e,a
        ld    d,0
        push  de
        pop   hl
        add   hl,hl               ; *2: the 16-bit entry stride
        ld    de,INVTAB
        add   hl,de
        ld    c,(hl)
        inc   hl
        ld    b,(hl)              ; BC = the entry's object id
        ld    a,b
        or    c
        jr    z,fi_next
        push  bc
        call  obj_ent             ; HL = &OBJTAB[id] (OBJ-775)
        ld    a,(hl)
        and   0x0F                ; the entry's owner
        ld    c,a
        ld    a,(fi_own)
        cp    c
        pop   bc
        jr    nz,fi_next
        ld    a,(fi_idx)
        ld    l,a                  ; L = the idx (not C: BC still holds the
        ld    a,(fi_n)             ; object id for the return below)
        cp    l                    ; fi_n vs idx
        jr    nz,fi_n1
        push  bc                   ; BC = the object id
        pop   hl                   ; HL = the object id
        ret
fi_n1:
        ld    a,(fi_n)
        inc   a
        ld    (fi_n),a
fi_next:
        ld    a,(fi_i)
        inc   a
        ld    (fi_i),a
        ld    c,a
        ld    a,(fi_cnt)
        cp    c
        jr    nz,fi_loop
        ld    hl,0
        ret
fi_own:         defb 0
fi_cnt:         defb 0
fi_idx:         defb 0
fi_n:           defb 0
fi_i:           defb 0

; ScummEngine_v2::checkExecVerbs, measured (v1ref.check_exec_verbs): gated
; on userPut > 0 and stat != 0.  Keys (stat < 0x200): every Zak DOS verb
; carries key 0 so the verb-key match never fires; 'u'/'j' consume
; (inventory scroll), 'i'/'o'/'k'/'l' = inventory items 1-4, anything else
; is the generic key click.  Clicks: my >= 144 -> the sentence line
; (my <= 152, area 5) / the inventory boxes (my >= 176, left only) / the
; verb rectangles (152 < my < 176, area 1 on a hit else area 2); my < 144
; -> area 2 (the main band, my >= 16) or area 1 (the text band).
check_exec_verbs:
        ld    a,(USERPUT)
        or    a
        ret   z
        ld    a,(STAT+1)
        or    a
        jp    nz,ce_click         ; stat >= 0x100: the left click (0x8000)
        ld    a,(STAT)
        or    a
        ret   z
        ld    a,(STAT)
        cp    117                 ; 'u': scroll up, consume
        ret   z
        cp    106                 ; 'j': scroll down, consume
        ret   z
        ld    e,1                 ; 'i': inventory item 1
        cp    105
        jp    z,ce_inv
        ld    e,2                 ; 'o': item 2
        cp    111
        jp    z,ce_inv
        ld    e,3                 ; 'k': item 3
        cp    107
        jp    z,ce_inv
        ld    e,4                 ; 'l': item 4
        cp    108
        jp    z,ce_inv
        ; the generic key click: run_input_script(4, stat, 1)
        ld    c,a
        ld    a,(STAT+1)
        ld    b,a
        ld    a,4
        call  run_input_script
        ret
ce_inv:
        ld    a,(VARS)            ; var 0 = VAR_EGO (the inventory's owner)
        ld    c,a
        ld    a,(VARS+1)
        ld    b,a
        call  find_inventory
        ld    a,h
        or    l
        ret   z
        push  hl
        pop   bc
        ld    a,3                 ; area 3, val = the object
        call  run_input_script
        ret
ce_click:
        ld    hl,(MY)
        ld    de,144
        or    a
        sbc   hl,de
        jp    c,ce_main           ; my < 144: the main/text band
        ld    hl,(MY)
        ld    de,153              ; (152 itself is the sentence line too -
        or    a                   ; v1ref my <= 152; was `- 152`, 2026-11-20)
        sbc   hl,de
        jp    c,ce_sent           ; my <= 152: the sentence line
        ld    hl,(MY)
        ld    de,176
        or    a
        sbc   hl,de
        jp    p,ce_ivscr          ; my >= 176: the inventory boxes
        ; 152 < my < 176: the verb rectangles
        call  find_verb_at_pos
        jp    c,ce_vscr
        push  hl
        pop   bc
        ld    a,1                 ; area 1, val = the verb's id
        call  run_input_script
        ret
ce_vscr:
        ld    bc,0
        ld    a,2                 ; the verb screen without a verb hit: area 2
        call  run_input_script
        ret
ce_sent:
        ld    bc,0
        ld    a,5                 ; the sentence line: area 5
        call  run_input_script
        ret
ce_ivscr:
        ; checkV2Inventory: left click only (code 1); ly = my - 144 in
        ; 32..47; the boxes (0,32,144,40) (176,32,320,40) (0,40,144,48)
        ; (176,40,320,48); a hit -> find_inventory(var 0, box + 1)
        ld    hl,(MY)
        ld    de,144
        or    a
        sbc   hl,de
        ld    a,l
        cp    32
        ret   c                   ; ly < 32: nothing
        cp    48
        ret   nc                  ; ly >= 48: nothing
        sub   32                  ; BUS H1: slot = 2 * row + column + 1
        and   8                   ; (A = ly: 0 the upper row, 8 the lower)
        rrca
        rrca
        ld    e,a                 ; 0 / 2
        ld    a,(MX+1)
        or    a
        jr    nz,ce_ivr           ; x >= 256: the right column
        ld    a,(MX)
        cp    144
        jr    c,ce_ivl            ; x < 144: the left column
        cp    176
 ifdef  PLAYABLE
        jp    c,inv_arrow_click   ; INV-SCROLL: 144..175 = the arrows
 else
        ret   c                   ; 144..175: between the boxes - nothing
 endif
ce_ivr:
        inc   e                   ; the right column
ce_ivl:
        inc   e                   ; slot 1..4
ce_ivgo:
        ld    a,(VARS)
        ld    c,a
        ld    a,(VARS+1)
        ld    b,a
 ifdef  PLAYABLE
        call  ivo_find            ; INV-SCROLL: the box + the offset
 else
        call  find_inventory
 endif
        ld    a,h
        or    l
        ret   z
        push  hl
        pop   bc
        ld    a,3                 ; area 3, val = the object
        call  run_input_script
        ret
ce_main:
        ; the main band (16..143) -> area 2; the text band (<16) -> area 1;
        ; findVerbAtPos never matches (the verb rectangles are empty)
        call  find_verb_at_pos
        jp    nc,ce_mverb
        ld    hl,(MY)
        ld    de,16
        or    a
        sbc   hl,de
        ld    a,1
        jp    c,ce_mgo
        ld    a,2
        jp    ce_mgo
ce_mverb:
        push  hl
        pop   bc
        ld    a,1                 ; area 1, val = the verb's id
ce_mgo:
        call  run_input_script
        ret

; ScummEngine::checkAndRunSentenceScript for v<=2: a running sentence
; script (2) blocks; else the LAST queued sentence pops (the pop happens
; before the preposition check), objB != 0 && objB == objA returns, vars
; 8/9/10 = verb/objectA/objectB, var 18 = getVerbEntrypoint(objA, verb)
; != 0, then the sentence script 2 runs inline.
check_and_run_sentence_script:
        ld    c,2
        call  script_running_q    ; carry set = script 2 is live
        ret   c
        ld    a,(SENTQC)
        or    a
        ret   z
        dec   a
        ld    (SENTQC),a          ; pop the last entry
        ld    hl,SENTNUM          ; WAKE-WALK: and _sentenceNum-- (the
        dec   (hl)                ; engine's queue depth)
        ld    e,a
        ld    d,0
        push  de
        pop   hl
        add   hl,hl
        add   hl,de               ; *3
        add   hl,hl               ; *6: the SENTQ entry stride
        ld    bc,SENTQ
        add   hl,bc
        ld    a,(hl)              ; the verb
        ld    (cs_verb),a
        inc   hl
        ld    c,(hl)
        inc   hl
        ld    b,(hl)              ; BC = objectA
        inc   hl
        ld    e,(hl)
        inc   hl
        ld    d,(hl)              ; DE = objectB
        ld    a,d
        or    e
        jr    z,cars_go
        ld    a,d
        cp    b
        jr    nz,cars_go
        ld    a,e
        cp    c
        ret   z                   ; objB == objA != 0: return
cars_go:
        ld    a,(cs_verb)
        ld    (VARS+16),a         ; var 8 = the sentence verb
        xor   a
        ld    (VARS+17),a
        ld    hl,VARS+18
        ld    (hl),c              ; var 9 = objectA
        inc   hl
        ld    (hl),b
        ld    hl,VARS+20
        ld    (hl),e              ; var 10 = objectB
        inc   hl
        ld    (hl),d
        push  de
        ld    a,(cs_verb)
        call  get_verb_entry      ; BC = objectA, A = the verb
        ld    hl,VARS+36          ; var 18 = the preposition flag
        or    a
        jr    z,cars_v18
        ld    a,1
cars_v18:
        ld    (hl),a
        xor   a
        inc   hl
        ld    (hl),a
        pop   de
        ld    c,2                 ; the FIXED sentence script 2
        call  ssi_b5             
        ret
cs_verb:        defb 0

; The harness-only bodies of the Stage D cutscene/cursorCommand handlers
; (their main-block halves stay in the verified shared code).  USERSTATE
; (2026-11-22): the full cart's copies live in the camera RAM block (bank
; 5 had no room), with the interface state added.
 if     !RENDER_EN
cutscene_f:
        call  reset_sentence    ; o2_cutscene's resetSentence
        xor   a
        ld    (USERPUT),a       ; userPut = 0, the cursor goes off
        ld    (CURST),a
        jp    freeze_scripts    ; every other slot freezes; the executing
                                  ; slot is exempt (CURSLOT is its &status)
; BC = the cmd word: SET_CURSOR (bit 1 of the high byte) with CURSOR_ON
; (bit 4) sets userPut/cursor state 1/1 else 0/0; SET_FREEZE (bit 0) with
; FREEZE_ON (bit 3) freezes (the executing slot exempt) else unfreezes
; (v1ops.cursor_command).
cursor_f:
        ld    a,b
        and   0x02              ; SET_CURSOR
        jr    z,cf_fz           ; CURSOR-FREEZE: the freeze is independent
        ld    a,b
        and   0x10              ; CURSOR_ON
        jr    z,cf_set           ; A = 0
        ld    a,1
cf_set:
        ld    (USERPUT),a
        ld    (CURST),a
cf_fz:  ld    a,b
        and   0x01              ; SET_FREEZE
        ret   z
        ld    a,b
        and   0x08              ; FREEZE_ON
        jp    nz,freeze_scripts
        jp    unfreeze_scripts
 endif

; The harness-only verbOps bodies (the cursor_f/cutscene_f pattern: main
; keeps the dispatch and the consume tails, the Stage F block holds the
; bodies - main sits at its 8K ceiling with the playF three-room
; directory).  verb_new_f takes the slot in C and the live IX; all three
; preserve IX and end by tail-jumping to main's shared consume tail.
verb_new_f:
        ld    a,b
        ld    (vn_len),a        ; the name's length (B, from vb_scan)
        ld    a,c               ; VERB-OVERLAP: the slot is var-or-direct
        call  resolve_byte_p1   ; (0xFA) - C = the slot
        ld    a,c
        cp    16
        ret   nc                ; beyond the port's 16-slot table: consume
                                ; only - the call site's next line IS vb_adv
 if     RENDER_EN
        call  vr_kill           ; CREDITS: the slot's old name erased
 endif
        ; VERB-PICK (2026-11-21): the verb's drawn name - up to the '@'
        ; padding, at most VNAME_SZ-1 chars - into VNAMES[slot] (the full
        ; cart only: the harness draws no verbs)
 if     RENDER_EN
        push  bc
        add   a,a
        add   a,a
        add   a,a
        add   a,a                   ; A = 16 * slot (C = slot < 16)
        ld    e,a
        ld    d,VNAMES>>8           ; DE = VNAMES[slot] (256-aligned)
        push  ix
        pop   hl
        ld    bc,6
        add   hl,bc                 ; HL = the name in the script (ix+6)
        ld    b,VNAME_SZ-1
vnc_lp:
        ld    a,(hl)
        or    a
        jr    z,vnc_end
        cp    '@'
        jr    z,vnc_end
        ld    (de),a
        inc   hl
        inc   de
        djnz  vnc_lp
vnc_end:
        call  vn_tail               ; CREDITS: the NUL / a long name's pool
        pop   bc                    ; copy (the dialogue blob)
 endif
        ld    e,c                   ; E = the slot (VERB-PICK H3: from C - the
                                    ; name copy above leaves A = 0)
        ld    d,0
        push  de
        pop   hl
        add   hl,hl
        add   hl,hl
        add   hl,hl             ; *8: the VERBTAB entry stride
        ld    bc,VERBTAB
        add   hl,bc
        ld    a,(ix+1)
        ld    (hl),a            ; verbid
        inc   hl
        xor   a
        ld    (hl),a            ; key = 0 (every Zak DOS verb)
        inc   hl
        ld    a,1
        ld    (hl),a            ; curmode = 1
        inc   hl
        xor   a
        ld    (hl),a            ; saveid = 0
        inc   hl
        ; the rectangle (v1ops.verb_ops / drawVerb, 2026-11-20): left/right
        ; in 8-px CELLS - x * 8 wrapped a byte from x = 32 ("Turn on" at
        ; 256) - and top/bottom in pixels: right = x + len(name) (cells),
        ; bottom = top + 8.  The old body stored right = bottom = 0 (an older
        ; reference model), so no verb click ever registered (PLAYGAME-DIV3).
        ld    a,(vb_x)
        ld    (hl),a            ; left (cells)
        inc   hl
        ld    a,(vb_y)
        add   a,a
        add   a,a
        add   a,a               ; top = y * 8 (pixels)
        ld    (hl),a
        inc   hl
        ld    a,(vn_len)
        ld    b,a
        ld    a,(vb_x)
        add   a,b
        ld    (hl),a            ; right = x + len (cells)
        inc   hl
        dec   hl
        dec   hl
        ld    a,(hl)            ; top
        inc   hl
        inc   hl
        add   a,8
        ld    (hl),a            ; bottom = top + 8
        ret
vn_len:         defb 0
verb_del_f:
        ld    a,(ix+2)          ; VERB-OVERLAP: the slot is var-or-direct
        call  resolve_byte_p1   ; (0xFA: a variable - the scripts' delete
        ld    a,c               ; loops); ScummVM getVarOrDirectByte(PARAM_1)
        cp    16
        ret   nc                ; the call site's next line IS vb_del2
 if     RENDER_EN
        call  vr_kill           ; CREDITS: killVerb's restoreVerbBG
 endif
        ld    e,a
        ld    d,0
        push  de
        pop   hl
        add   hl,hl
        add   hl,hl
        add   hl,hl
        ld    bc,VERBTAB
        add   hl,bc
        push  hl
        pop   de
        inc   de
        ld    (hl),0
        ld    bc,7
        ldir
        ret
verb_onoff_f:
        ld    a,(ix+2)          ; the verb id
        ld    (vb_vid),a
        ld    a,(ix+3)          ; the state
        ld    (vb_state),a
        xor   a
        ld    (vb_i),a
vb_oo:
        ld    a,(vb_i)
        cp    16
        jp    z,vb_oo_done
        ld    e,a
        ld    d,0
        push  de
        pop   hl
        add   hl,hl
        add   hl,hl
        add   hl,hl
        ld    bc,VERBTAB
        add   hl,bc
        ld    a,(hl)            ; verbid
        ld    b,a               ; hold it: 'cp (nn)' is not a Z80
        ld    a,(vb_vid)        ; instruction - the old form compared
        cp    b                 ; against the CONSTANT 0x93, the label's
        jr    nz,vb_oo_next     ; low address byte
        inc   hl
        inc   hl
        inc   hl                ; &saveid
        ld    a,(hl)
        or    a
        jr    nz,vb_oo_next     ; saveid != 0: skip
        dec   hl
        ld    a,(vb_state)
        ld    (hl),a            ; curmode = state
        jp    vb_oo_done        ; first match wins (the original's flow)
vb_oo_next:
        ld    a,(vb_i)
        inc   a
        ld    (vb_i),a
        jr    vb_oo
vb_oo_done:
        ret

 if     !RENDER_EN
; The CPC keyboard scan (PPI port A 0xF40E = the row, port B 0xF500 = the
; columns, active low; the MAME amstrad.cpp matrix, measured).  One key per
; pass queues in KEYHIT (the engine's _keyPressed is a single value); the
; F-codes fold to 1..9 at the source (equivalent to the engine's stat
; 315..323, see the processInput note).  The arrow keys move the cursor -
; a PORT ADDITION, not engine-verifiable (the engine has a real mouse).
keyboard_scan:
        ld    e,0                 ; the row counter
ks_row:
        ld    a,e
        ld    bc,0xF40E           ; port A: the keyboard row line
        out   (c),a
        ld    bc,0xF500           ; port B: the keyboard columns
        in    a,(c)
        cpl
        and   0x1F                ; the five columns, active low
        jp    z,ks_next
        ld    d,a                 ; the pressed bits
        ld    b,0                 ; the column index
ks_col:
        bit   0,d
        jr    nz,ks_map
        srl   d
        inc   b
        jp    ks_col
ks_map:
        ld    hl,KMAP
        ld    a,e
        ld    (ks_r),a
        add   a,a
        add   a,a
        add   a,e                 ; *5: the keymap row stride
        ld    c,a                 ; 'add a,(nn)' is not a Z80 instruction -
        ld    a,b                 ; the old form added the CONSTANT 0x75,
        add   a,c                 ; the ks_o label's low address byte
        ld    e,a
        ld    d,0
        push  de
        pop   hl
        ld    de,KMAP
        add   hl,de
        ld    a,(hl)              ; the key's code
        or    a
        jp    z,ks_next           ; an unmapped position
        cp    1
        jp    z,ks_up
        cp    2
        jp    z,ks_right
        cp    3
        jp    z,ks_down
        cp    4
        jp    z,ks_left
        ld    (KEYHIT),a          ; an ordinary key: queued (the first found
        ret                      ; key wins; the engine's one-value model)
ks_up:
        ld    hl,(MY)
        ld    de,2
        or    a
        sbc   hl,de
        ld    (MY),hl
        ret
ks_right:
        ld    hl,(MX)
        ld    de,4
        add   hl,de
        ld    (MX),hl
        ret
ks_down:
        ld    hl,(MY)
        ld    de,2
        add   hl,de
        ld    (MY),hl
        ret
ks_left:
        ld    hl,(MX)
        ld    de,4
        or    a
        sbc   hl,de
        ld    (MX),hl
        ret
ks_next:
        inc   e
        ld    a,e
        cp    9                   ; rows 0-8 (row 9's only key is Del at
        jp    c,ks_row            ; bit 7, unreachable through port B)
        ret
ks_r:           defb 0
; the keymap: KMAP[row * 5 + column] = the key's code, 0 = unmapped.  The
; F-codes are pre-folded (f1..f9 -> 1..9); the arrow codes 1-4 move the
; cursor.  Rows 0-8; row 9's Del sits at bit 7, beyond port B's reach.
KMAP:
        defb 1,2,3,9,6               ; row 0: UP RIGHT DOWN f9 f6
        defb 4,0,7,8,5               ; row 1: LEFT - f7 f8 f5
        defb 0,0,13,0,0              ; row 2: - - Return - -
        defb 94,45,64,112,59         ; row 3: ^ - @ p ;
        defb 48,57,111,105,108       ; row 4: 0 9 o i l
        defb 56,55,117,121,104       ; row 5: 8 7 u y h
        defb 54,53,114,116,103       ; row 6: 6 5 r t g
        defb 52,51,101,119,100       ; row 7: 4 3 e w d
        defb 49,50,27,9,0            ; row 8: 1 2 Esc q Tab



 endif
; ---- Stage F: the per-pass input path ---------------------------------------
; The engine's measured order (v1ref.tick): apply_schedule (the ZAKINPUT
; synthetic user) then processInput BEFORE updateScummVars' vars 30/31;
; checkExecVerbs and checkAndRunSentenceScript AFTER runAllScripts.  The
; schedule's key events write KEYHIT directly (the same field the real
; keyboard scan writes), so both sources feed processInput identically.

; SCHED_T: 8-byte entries [pass(2) kind(1) a(2) b(2) spare(1)], terminated
; by a pass of 0xFFFF; the walk index SCHED_I advances past every applied
; entry.  Events keyed on the pass number, exactly like the ZAKINPUT hook
; (tools/input_schedule.txt).  kinds: 1 key (ascii -> KEYHIT), 2 click
; (MX/MY + the left button's pulse), 3 right click (RBTN pulse), 4 move
; (MX/MY).
apply_schedule:
 ifdef  E2E_HOOKS
        call  e2e_gate            ; E2E-3 / ROOM-SWEEP v4: MBOX (p0ops.inc)
 endif
        ld    hl,SCHED_T
        ld    de,(SCHED_I)
        add   hl,de
        ld    (as_ptr),hl
as_loop:
        ld    hl,(as_ptr)
        ld    c,(hl)              ; the entry's pass, low
        inc   hl
        ld    b,(hl)              ; the entry's pass, high
        inc   hl
        ld    a,(hl)              ; kind
        inc   hl
        ld    (as_kind),a
        cp    0xFF                ; the terminator
        jp    z,as_exit
        ld    a,(hl)              ; a, low
        inc   hl
        ld    e,a
        ld    a,(hl)              ; a, high
        inc   hl
        ld    d,a
        ld    a,(hl)              ; b, low
        inc   hl
        ld    (as_b),a
        ld    a,(hl)              ; b, high
        inc   hl
        ld    (as_b+1),a
        ; the entry's pass vs TICKS
        push  de
        push  bc
        pop   de                  ; DE = the entry's pass (word)
        ld    hl,(TICKS)
        or    a
        sbc   hl,de               ; TICKS - entry.pass
        pop   de
        jp    c,as_exit           ; ahead: wait
        jp    nz,as_skip          ; behind: advance past it
        ; apply the event
        ld    a,(as_kind)
        cp    2
        jp    z,as_click
        cp    3
        jp    z,as_rclick
        cp    4
        jp    z,as_move
        ; kind 1: KEYHIT = the key's ascii (the F-codes arrive pre-folded
        ; to 1..9 - equivalent to the engine's stat 315..323, see STATUS)
        ld    a,e
        ld    (KEYHIT),a
        jp    as_adv
as_move:
        jp    as_setpos
as_var:
        ld    a,e
        call  varaddr             ; HL = &var
        ld    a,(as_b)
        ld    (hl),a
        inc   hl
        ld    a,(as_b+1)
        ld    (hl),a
        jp    as_adv
as_click:
        ld    a,(LBTN)
        or    0x03                ; the pulse (bit 1) + the pressed level
        ld    (LBTN),a
        jp    as_setpos
as_rclick:
        ld    a,(RBTN)
        or    0x03
        ld    (RBTN),a
as_setpos:
        ld    hl,MX
        ld    a,e
        ld    (hl),a
        inc   hl
        ld    a,d
        ld    (hl),a
        ld    hl,MY
        ld    a,(as_b)
        ld    (hl),a
        inc   hl
        ld    a,(as_b+1)
        ld    (hl),a
as_adv:
        ld    hl,(SCHED_I)
        ld    de,8
        add   hl,de
        ld    (SCHED_I),hl
        ld    hl,(as_ptr)
        ld    de,8
        add   hl,de
        ld    (as_ptr),hl
        jp    as_loop
as_skip:
        ld    hl,(SCHED_I)
        ld    de,8
        add   hl,de
        ld    (SCHED_I),hl
        ld    hl,(as_ptr)
        ld    de,8
        add   hl,de
        ld    (as_ptr),hl
        jp    as_loop
as_exit:
        ret
as_ptr:         defw 0
as_kind:        defb 0
as_b:           defw 0
 if     !RENDER_EN

; ScummEngine::processInput + the v2 processKeyboard tail, measured
; (v1ref.process_input): the mouse clips to 320x200; the right click's
; pulse = the ESC key (KEYHIT 27); the left click's pulse = stat 0x8000;
; the button pulses clear after the read; the key -> stat (RETURN with the
; cursor on = a left click); stat != 0 -> var 39 (the F-codes arrive
; pre-folded to 1..9, equivalent to the engine's stat 315..323 because the
; scripts only see var 39 and the generic key click's var 32); var 39
; LATCHES (the engine never clears it).
process_input:
        ; clip MX to 0..319 (the full cart's logic, v1ref max(0, min(x,
        ; 319))).  The old body zeroed MX on EVERY pass - `sbc hl,0` never
        ; borrows and `ld hl,0` came before its `jp nc` - and clamped a
        ; negative MX to 319 (HYPOTHESES 2026-11-20, var 30/31).
        ld    hl,(MX)
        ld    a,h
        or    a
        jp    m,pi_mx0            ; MX < 0 -> 0
        ld    de,319
        or    a
        sbc   hl,de               ; CY = 1 if MX < 319
        ld    hl,319
        jr    nc,pi_mx3           ; MX >= 319 -> 319
        ld    hl,(MX)             ; inside
        jr    pi_mx3
pi_mx0:
        ld    hl,0
pi_mx3:
        ld    (MX),hl
        ; clip MY to 0..199
        ld    hl,(MY)
        ld    a,h
        or    a
        jp    m,pi_my0
        ld    de,199
        or    a
        sbc   hl,de
        ld    hl,199
        jr    nc,pi_my2
        ld    hl,(MY)
        jp    pi_my2
pi_my0:
        ld    hl,0
pi_my2:
        ld    (MY),hl
        ; stat = 0, then the buttons
        xor   a
        ld    (STAT),a
        ld    (STAT+1),a
        ld    a,(RBTN)
        bit   1,a                ; the right click's pulse
        jr    z,pi_nor
        ld    a,27
        ld    (KEYHIT),a          ; right click = the ESC key (v<=3)
pi_nor:
        ld    a,(RBTN)
        and   0xFD                ; the pulse clears
        ld    (RBTN),a
        ld    a,(LBTN)
        bit   1,a
        jr    z,pi_nol
        ld    hl,0x8000
        ld    (STAT),hl           ; stat = MBS_LEFT_CLICK
pi_nol:
        ld    a,(LBTN)
        and   0xFD
        ld    (LBTN),a
        ; the key: stat = the code; RETURN with the cursor on = a click
        ld    a,(KEYHIT)
        or    a
        jr    z,pi_kdone
        ld    (pi_k),a
        cp    27                  ; ESC with var 40 (cutsceneExitKey) set:
        jr    nz,pi_nesc          ; abortCutscene, stat = var 40
        ld    hl,(VARS+80)        ; (v1ref.process_input)
        ld    a,h
        or    l
        jr    z,pi_nesc
        call  cut_abort
        ld    hl,(VARS+80)
        ld    (STAT),hl
        jr    pi_kvar
pi_nesc:
        ld    a,(pi_k)
        cp    13                  ; RETURN
        jr    nz,pi_k1
        ld    a,(CURST)
        or    a
        jr    z,pi_k1
        ld    hl,0x8000
        ld    (STAT),hl
        jr    pi_kvar
pi_k1:
        ld    a,(pi_k)
        ld    hl,STAT
        ld    (hl),a              ; stat = the key's code (the high byte is 0)
        xor   a
        inc   hl
        ld    (hl),a
pi_kvar:
        ; the v2 tail: stat != 0 -> var 39 = stat (LATCHING)
        ld    a,(STAT)
        ld    (VARS+78),a         ; var 39 = VAR_KEYPRESS
        ld    a,(STAT+1)
        ld    (VARS+79),a
pi_kdone:
        xor   a
        ld    (KEYHIT),a          ; the key is consumed (one event per press)
        ret
pi_k:           defb 0
 endif

; ScummEngine_v2::runInputScript: vars 32 = the click area, area 1 ->
; var 33 = the verb id, area 3 -> var 35 = the object, then the FIXED
; input script 4 runs inline (v1ref.run_input_script; the val argument
; only matters for areas 1 and 3).
run_input_script:
        ld    (ris_val),bc
        ld    (ris_area),a
        ld    (VARS+64),a         ; var 32 = CLICK_AREA (A = the area)
        xor   a
        ld    (VARS+65),a
        ld    a,(ris_area)
        cp    1
        jr    z,ris_1
        cp    3
        jr    z,ris_3
        jr    ris_go
ris_1:
        ld    a,(ris_val)
        ld    (VARS+66),a         ; var 33 = CLICK_VERB
        ld    a,(ris_val+1)
        ld    (VARS+67),a
        jr    ris_go
ris_3:
        ld    a,(ris_val)
        ld    (VARS+70),a         ; var 35 = CLICK_OBJECT
        ld    a,(ris_val+1)
        ld    (VARS+71),a
ris_go:
        ld    c,4                 ; the FIXED input script 4
        call  ssi_b5             
        ret
ris_area:       defb 0
ris_val:        defw 0

; --- the room-entry runner (main was over its 8K budget; the call
     ; from h_loadroom is cross-block)
; ============== sentence line: the composed sentence (vars 26/27/28) =========
; Renders "verb objectA objectB" into the sentence line (row 18, pen 3).  The
; verb id (var 26) maps through verb_tab; the object ids (vars 27/28) through
; the room's OBJDATA directory (block 2, the bundle window - the same scan
; obj_obcd does, but self-contained here so no bank-5 paging is needed).
; Missing pieces render nothing.  IX preserved; AF BC DE HL clobbered.
 if     RENDER_EN
sentence_render:
        push  ix
        ; ---- clear the sentence line (40 cells of spaces) ----
        ld    hl,v_spaces
        ld    d,18
        ld    e,0
        ld    c,3
        call  draw_text
        ld    a,(VARS+52)          ; var 26 = the sentence verb
        or    a
        jp    z,sn_done
        call  b0_in                ; bank 0 for draw_text's font (the verb's
                                   ; name itself is VNAMES, base RAM)
        call  verb_name            ; HL = the verb's name
        push  hl                  ; save it (draw_text clobbers HL)
        ld    d,18
        ld    e,0
        ld    c,3
        call  draw_text
        pop   hl                  ; restore it for str_len
        call  str_len              ; A = the verb's length
        call  b0_out
        inc   a                    ; + the separating space
        ld    (SR_COL),a
        ; ---- objectA (var 27) ----
        ld    a,(VARS+54)
        or    a
        jr    nz,sr_obja
        ld    a,(VARS+55)
        or    a
        jp    z,sn_done
sr_obja:
        ld    a,(VARS+54)          ; BC = objectA (var 27, a word)
        ld    c,a
        ld    a,(VARS+55)
        ld    b,a
        call  obj_name             ; HL = the object's name
        push  hl                  ; save it (draw_text clobbers HL)
        ld    a,(SR_COL)
        ld    e,a
        ld    d,18
        ld    c,3
        call  draw_text
        pop   hl                  ; restore it for str_len
        call  str_len
        inc   a
        ld    hl,SR_COL
        add   a,(hl)
        ld    (hl),a
 ifdef  PLAYABLE
        call  sr_prep              ; SENTENCE-PREP: var 29's preposition
 endif
        ; ---- objectB (var 28) ----
        ld    a,(VARS+56)
        or    a
        jr    nz,sr_objb
        ld    a,(VARS+57)
        or    a
        jr    z,sn_done
sr_objb:
        ld    a,(VARS+56)          ; BC = objectB (var 28, a word)
        ld    c,a
        ld    a,(VARS+57)
        ld    b,a
        call  obj_name
        ld    a,(SR_COL)
        ld    e,a
        ld    d,18
        ld    c,3
        call  draw_text
sn_done:
        pop   ix
        ret

; HL = NUL-terminated string -> A = its length (clobbers BC, HL)
str_len:
        ld    b,0
sl_loop:
        ld    a,(hl)
        or    a
        jr    z,sl_ret           ; A = 0 here; return the length, not A
        inc   hl
        inc   b
        jr    sl_loop
sl_ret:
        ld    a,b                 ; A = the length (the comment's contract)
        ret

; A = verb id -> HL = the drawn name of the live VERBTAB slot holding it
; (VNAMES, verbOps' copy - VERB-PICK: Zak's ids are not grid positions, and
; one slot's name can change, e.g. Walk to / Fly to); none -> the empty
; string.  Clobbers A, B, DE.
verb_name:
        or    a
        jr    z,vn_empty
        ld    hl,VERBTAB
        ld    b,16
vn_lp:
        cp    (hl)
        jr    z,vn_hit
        ld    de,8
        add   hl,de
        djnz  vn_lp
        jr    vn_empty
vn_hit:
        ld    a,l
        sub   VERBTAB&0xFF        ; 8 * slot
        add   a,a                 ; 16 * slot
        ld    l,a
        ld    h,VNAMES>>8
        ret
vn_empty:
        ld    hl,v_empty
        ret

; BC = object id -> HL = the object's name (NUL-terminated); absent -> empty.
; The OBJDATA blob is [count][count x 6-byte dir: id_lo id_hi off(2) len(2)]
; [OBCD blobs]; the OBCD's verb table (verb,entry pairs, zero-verb terminated)
; sits at +15 and the NUL-terminated name follows it.
obj_name:
        ld    hl,(OBJDATA_PTR)
        ld    a,(hl)
        or    a
        ifdef PLAYABLE
        jr    z,on_inv            ; TICKET-INV: no directory - an inventory
        else                      ; object of another room may still have one
        jr    z,vn_empty          ; no object directory
        endif
        ld    (ON_CNT),a
        inc   hl
on_dirscan:
        ld    a,(hl)              ; id lo
        cp    c
        jr    nz,on_next
        inc   hl
        ld    a,(hl)              ; id hi
        cp    b
        jr    z,on_have
        dec   hl
on_next:
        ld    de,6
        add   hl,de
        ld    a,(ON_CNT)
        dec   a
        ld    (ON_CNT),a
        jr    nz,on_dirscan
        ifdef PLAYABLE
on_inv:                           ; TICKET-INV: absent here - an inventory
        ld    (IV_ID),bc          ; object's name from its home room
        ld    hl,inv_name_b1      ; (src/actor_b1.inc): ON_BUF, the empty
        call  snd_b1              ; string when none; C = its low byte
on_tail:                          ; (gve_inv's tail too: IBUF shares the page)
        ld    l,c
        ld    h,ON_BUF >> 8
        ret
        else
        jr    vn_empty            ; absent
        endif
on_have:
        inc   hl                  ; past id hi -> off_lo
        ld    e,(hl)              ; off_lo
        inc   hl                  ; -> off_hi
        ld    d,(hl)              ; off_hi -> DE = the OBCD's offset within OBJDATA
        ld    hl,(OBJDATA_PTR)
        add   hl,de               ; HL = the OBCD
        ld    de,15
        add   hl,de               ; HL = &the verb table
on_verbscan:
        ld    a,(hl)
        or    a
        jr    z,on_name           ; zero verb -> the name at HL+1
        inc   hl
        inc   hl
        jr    on_verbscan
on_name:
        inc   hl                  ; HL = &the NUL-terminated name
        ret

v_empty: defb 0
v_spaces:
        defb  "                                        ", 0

; ===================== inv_render: the inventory band =====================
; Draws the four inventory boxes (ScummVM initV2MouseOver: two columns, two
; rows) from the live inventory list: find_inventory(EGO, box) -> the object's
; name at the box's fixed [col,row].  Empty boxes draw nothing (the band is
; baked blank).  Magenta (pen 3), like the sentence line.  Boxes, in cell
; coordinates: (0,22) (22,22) (0,23) (22,23).
inv_render:
        push  ix
        ld    a,1
        ld    (INV_BOX),a
        ld    hl,inv_boxes
        ld    (INV_POS),hl
inv_box:
        ; the box position, loaded first (find_inventory/obj_name clobber DE)
        ld    hl,(INV_POS)
        ld    a,(hl)               ; the column (cells)
        ld    (INV_COL),a
        inc   hl
        ld    a,(hl)               ; the row (cells)
        ld    (INV_ROW),a
        ; find_inventory(var 0 = VAR_EGO, box)
        ld    a,(VARS)             ; var 0 lo = VAR_EGO
        ld    c,a
        ld    a,(VARS+1)
        ld    b,a                  ; BC = the ego actor number
 ifdef  PLAYABLE
        call  ivo_box              ; INV-SCROLL: E = the box + the offset
 else
        ld    a,(INV_BOX)
        ld    e,a                  ; E = the 1-based item index
 endif
        call  find_inventory       ; HL = the object id (word) or 0
        ld    a,h
        or    l
        jr    z,inv_next           ; empty box: nothing to draw
        push  hl
        pop   bc                   ; BC = the object id
        call  obj_name             ; HL = the object's name
        ld    a,(INV_ROW)
        ld    d,a
        ld    a,(INV_COL)
        ld    e,a
        ld    c,3
        call  draw_text            ; HL = the name (draw_text saves it itself)
inv_next:
        ld    hl,(INV_POS)
        inc   hl
        inc   hl                   ; the next [col,row]
        ld    (INV_POS),hl
        ld    a,(INV_BOX)
        inc   a
        ld    (INV_BOX),a
        cp    5
        jr    nz,inv_box
        pop   ix
 ifdef  PLAYABLE
        jp    inv_arrows           ; INV-SCROLL: the scroll arrows
 else
        ret
 endif

inv_boxes:  defb 0, 22, 22, 22, 0, 23, 22, 23

 endif

 if     !RENDER_EN
; The harness's fx_code image -> XMAIN, run from RAM (FMAIN): it pages CART
; BANK 2 in at 0x0000 with the ASIC page hidden (RMR2 0xA2 - the copy must
; land in base RAM, not the ASIC registers), copies, and restores the boot's
; RMR2 0xB8 (cart bank 0, ASIC visible) before returning into the bank-0
; boot code.  The image starts at bank 2's offset 0 (tools/split_xsrc.py).
; The harness never enables interrupts, so 0x0038 cannot be fetched from
; bank 2 meanwhile.
xcopy:
        ld    a,0xA2               ; RMR2: cart bank 2 at 0x0000, ASIC hidden
        ld    bc,GA_PORT
        out   (c),a
        ld    hl,0
        ld    de,XMAIN
        ld    bc,xlen
        ldir
        ld    a,0xA0               ; RMR2: cart bank 0, ASIC HIDDEN - from
        ld    bc,GA_PORT           ; here on XMAIN must be visible: sd_code
        out   (c),a                ; (now in XMAIN) runs in the main init,
        ret                        ; before the steady state's 0xA1 (the
                                   ; harness touches no ASIC register after
                                   ; the early boot)
 endif
; ACTOR-DRAW S3b (2026-11-26): the animation event ring the costume slot
; replays (docs/HYPOTHESES.md S3b, docs/ACTOR-SLOT.md section 13): EVQ_N
; entries of [who, kind, arg] in bank 5, EVQ_P = the next entry's address
; (a word: one load).  Kinds: 1 CHORE (who = the actor record's low byte,
; arg = the frame), 2 WALK (who = the record's low byte, arg = 1: the
; facing differs from the target), 3 COLOUR (who = actor, arg = EGA), 4
; TALK (who = actor or 0xFF, arg = keep-text), 5 STOPTALK.  The core copies
; the ring every pass; the slot keeps its own read position.
ev_col:                           ; C = actor, B = the colour
        ld    a,c
        ld    c,b
        ld    b,3
        jr    ev_push
ev_walk:                          ; DE = the record, C = the facing differs
        ld    b,2
        jr    ev_rec
ev_chore:                         ; DE = the record, C = the frame
        ld    b,1
ev_rec: ld    a,e
ev_push:                          ; A = who, B = kind, C = arg; keeps BC DE HL
 if     RENDER_EN
        push  hl
        ld    hl,(EVQ_P)
        ld    (hl),a
        inc   l
        ld    (hl),b
        inc   l
        ld    (hl),c
        inc   l
        ld    a,l
        cp    (EVQ + 3 * EVQ_N) & 0xFF
        jr    c,evp_w
        ld    a,EVQ & 0xFF
evp_w:  ld    (EVQ_P),a
        pop   hl
 endif
        ret
 if     RENDER_EN
; CAPONIAN-WA (2026-12-01): ScummVM's o2_putActorInRoom WORKAROUND bug #2285
; (script_v2.cpp) - "Caponians dont disguise after using blue crystal": once
; script 96's cutscene has locked object 344, putting actor 7 in a room other
; than 10 / 16, while the current room is not 10, sets var 245 (script 5's
; Caponian costume) to 0x18, disguise on.  Called by h_putroom (sd_code.inc)
; after the room is stored: A = the new room; keeps A and HL.  Here (fsrc, bank 5
; 0x4000, 280 bytes free), not in sd_code.inc (SD_CODE: 20 bytes) nor the
; route block (the build's first, pre-DTAB pass leaves it 7 bytes).
cap_wa:
        push  af
        ld    b,a                 ; B = the new room
        ld    a,(pt_act)
        cp    7
        jr    nz,cw_x
        ld    a,(OBJTAB+344)
        and   0x40                ; kObjectStateLocked (4) << 4 in OBJTAB
        jr    z,cw_x
        ld    a,b
        cp    10
        jr    z,cw_x
        cp    16
        jr    z,cw_x
        ld    a,(CURRENT_ROOM)
        cp    10
        jr    z,cw_x
        ld    a,0x18
        ld    (VARS+2*245),a
        xor   a
        ld    (VARS+2*245+1),a
cw_x:   pop   af
        ret
; TEXT-KEEP (2026-12-04, HYPOTHESES.md H1): ScummVM draws each print at the
; print; the cart's drawer (dlg_update) draws once per pass, only the
; segment DLG_START holds - so a print ending in a keep, followed in the
; same pass by its continuation (a bill message split into three prints),
; was never drawn and the continuation started a fresh band.  dk_queue
; (actor_talk's entry, HL = the new string): the last print ended in a keep
; and the drawer has not handled its segment (DLG_START != DLG_SEEN) - its
; start and page are queued.  dlg_pend (cam_pass, in place of dlg_update;
; bank 5 in): the queued segments drawn in order by the drawer's own du_new
; (each one's keep sets DLG_APPEND), then dlg_update as before.  Here (fsrc,
; bank 5) for room; rule (a): TK_N / TK_Q below.
TK_MAX          equ   4
dk_queue:
        ld    a,(MSG_KEEP)
        or    a
        ret   z                   ; the last print did not end in a keep
        push  hl
        push  de
        ld    hl,(DLG_START)
        ld    de,(DLG_SEEN)
        sbc   hl,de               ; (carry clear: or a)
        jr    z,dkq_x             ; drawn: the next print appends already
        ld    a,(TK_N)
        cp    TK_MAX
        jr    nc,dkq_x            ; (never more than 2 in the game's run)
        ld    e,a
        add   a,a
        add   a,e
        ld    e,a
        ld    d,0
        ld    hl,TK_Q
        add   hl,de               ; HL = entry n (3 bytes)
        ld    de,(DLG_START)
        ld    (hl),e
        inc   hl
        ld    (hl),d
        inc   hl
        ld    a,(DLG_SPG)
        ld    (hl),a
        ld    hl,TK_N
        inc   (hl)
dkq_x:  pop   de
        pop   hl
        ret
dlg_pend:
        ld    a,(UROM_LIVE)       ; TEXT-GARBAGE: the room's page, put back
        push  af                  ; after the draw (dlg_map may map another)
        call  dlg_pend0
        pop   af
        jp    urom_set
dlg_pend0:
        ld    a,(TK_N)
        or    a
        jp    z,dlg_update
        ld    hl,(DLG_START)      ; the current segment, kept aside
        push  hl
        ld    a,(DLG_SPG)
        push  af
        ld    hl,TK_Q
dp_lp:  ld    e,(hl)
        inc   hl
        ld    d,(hl)
        inc   hl
        ld    (DLG_START),de
        ld    a,(hl)
        inc   hl
        ld    (DLG_SPG),a
        push  hl
        call  du_new              ; drawn; its keep sets DLG_APPEND
        pop   hl
        ld    a,(TK_N)
        dec   a
        ld    (TK_N),a
        jr    nz,dp_lp
        pop   af
        ld    (DLG_SPG),a
        pop   hl
        ld    (DLG_START),hl      ; != DLG_SEEN: dlg_update draws it, appended
        jp    dlg_update
; TEXT-ROW2 (2026-12-04, HYPOTHESES.md H1): du_put's row reached 40
; columns (HL = the next byte, bank 5 in under dlg_update).  ScummVM v2
; does not wrap - the strings are broken by hand at <= 40 - so a code 1
; right after a full row is that row's own end: consumed here, or it wrapped
; a second time (row 1 empty, the real second row lost past the last row).
; (A full row reached by du_put's inserted space falls into du_eol directly:
; no message in the game's run does that.)  Here for the dialogue block's room.
du_full:
        ld    a,(hl)
        and   0x7F
        cp    1
        jp    nz,du_eol
        inc   hl                    ; the code 1: this row's end
        jp    du_eol
; TEXT-GARBAGE (2026-12-04, HYPOTHESES.md H1): a string in the upper-ROM
; window (0xC000+, room data) is read through the page that was in it at the
; print - an EXCD prints after stop_talk, then the room changes in the same
; pass (ScummVM copies the text at the print, convertMessageToString).
; actor_talk (sd_code.inc, inline for room): DLG_SPG = the window's page
; (UROM_LIVE) for a window string, else the script page (SPAGE_CUR).
; dlg_map (du_new): a script string's page as before (spage_set); a window
; string's into the window (dlg_pend puts the room's back).  dd_win
; (dd_pass, A = MSG_PTR's high byte >= 0x40): the timing walk likewise.
; urom_set: A -> the window, UROM_LIVE first (a music read puts it back).
dlg_map:
        ld    a,(DLG_START+1)
        cp    0x40
        jr    nc,dm_w
        ld    a,(DLG_SPG)
        jp    spage_set
dm_w:   cp    0xC0
        ret   c                     ; RAM: nothing to map
        ld    a,(DLG_SPG)
urom_set:
        ld    (UROM_LIVE),a
        ld    b,0xDF
        out   (c),a
        ret
dd_win:
        cp    0xC0
        jp    c,display_dialog
        ld    a,(UROM_LIVE)
        push  af
        ld    a,(DLG_SPG)
        call  urom_set
        call  display_dialog
        pop   af
        jr    urom_set
TK_N:           defb  0
TK_Q:           defs  3 * TK_MAX
; ROS-ID (2026-12-02): a slot record keeps only an object id's low byte, so
; run_object_script's reuse check took any live room-local slot with that
; byte for the object (room 16's object 337 = 0x151 blocked object 81).
; v1ref.run_object_script reuses only the SAME object's slot.  FRFLAGS bits
; 2-3 (bits 0-1: frozen / freeze-resistant; every other writer masks) hold
; the id's high byte (ids < 775), written by ros_frhi when ros_alloc takes
; the slot.  Both in bank 5 (sd_code: 17 bytes free).
; ros_hi: a live room-local slot with the low byte, B = the scan counter
; (slot = NUM_SLOTS - B) -> A = 0 when its high byte differs (another
; object), nonzero when it is the same object.  Keeps B, HL; DE destroyed.
ros_hi:
        push  hl
        ld    a,NUM_SLOTS
        sub   b
        ld    e,a
        ld    d,0
        ld    hl,FRFLAGS
        add   hl,de
        ld    a,(hl)
        pop   hl
        rrca
        rrca
        and   3
        ld    e,a
        ld    a,(ros_obj+1)
        xor   e                   ; 0 = the same high byte
        sub   1                   ; carry only when it was 0
        sbc   a,a                 ; 0xFF same object, 0 another
        ret
; ros_frhi: A = the slot's FRFLAGS value (bits 0-1 set), HL = its entry ->
; bits 2-3 = the id's high byte, stored.  DE destroyed.
ros_frhi:
        and   0xF3
        ld    e,a
        ld    a,(ros_obj+1)
        and   3
        add   a,a
        add   a,a
        or    e
        ld    (hl),a
        ret
 endif
 if     RENDER_EN
        include "aymus.inc"       ; MUSIC-DMA: the 300 Hz player (bank 5)
 ifdef  PLAYABLE
; FX-PRERENDER (2026-12-11): fill_disp's effect branch (A = the half; bank 5
; and cart page 0 in, interrupts on).  Effects 83 / 87 / 114 (fxp_map) are
; pre-rendered music track (FXP_TRK, gm_started via fx_begin): the music's
; refill.  Any other effect: its program in cart page FX_PAGE (fxplay.asm).
; Here (the fsrc block, bank 5): sd_data.inc and the route block are full.
fd_fx:
        ld    c,a
        ld    a,(GM_TRACK)
        call  fxp_map             ; FX-PRERENDER2: 83 / 87 / 114 pre-rendered
        ld    a,c
        jp    z,dma_fill_half
        call  dma_fill_begin
        ld    a,0x80 + FX_PAGE
        ld    b,0xDF
        out   (c),a               ; (gm_ctx_out puts UROM_LIVE back)
        jp    FXR_FILL
 endif
 endif
fend:
        ent
flen            equ   fend-fmain
 if     RENDER_EN
        assert flen <= SD_CODE-IBANK    ; fsrc ends before the Stage D code
        assert sd_code_len <= SD_DATA-SD_CODE  ; Stage D code (+ the DMA stage) ends before data
        assert stage_d_data_end + 256 <= FRFLAGS  ; data + the lengths table end before the tables
        assert sd_data_last <= SENTQ            ; TICKET-INV: + the password UI, the bridges
        assert OBJIDH + OBJMAX <= EVQ_P && EVQ + 3 * EVQ_N <= SD_DISP && (EVQ & 0xFF) + 3 * EVQ_N < 0x100 ; ACTOR-DRAW S3b
        assert FRFLAGS < 0x8000         ; the tables stay inside bank 5
        assert SD_DISP + route_len <= 0x8000  ; the routing table stays in bank 5
        assert SENTQC < FRFLAGS && OBJCNT < OBJID  ; INV-80: SENTQ in SD_DATA's tail
        assert OBJID + OBJMAX <= OBJIDH      ; OBJ-775: OBJIDH after OBJID
        assert OBJIDH + OBJMAX <= SD_DISP    ; OBJIDH ends before the route
 else
        assert flen + route_len <= FRFLAGS-FMAIN  ; fsrc + routing fit before tables
        assert OBJCNT < SENTQ                ; OBJMAX slots fit before SENTQ
        assert OBJID + OBJMAX <= OBJIDH      ; OBJ-775: OBJIDH after OBJID
        assert OBJIDH + OBJMAX <= 0xBE00     ; OBJIDH ends before the 0xBE00 block
 endif

; --- the dispatch routing table (interaction opcodes): under RENDER_EN=1
; it lives in bank 5 (SD_DISP); under RENDER_EN=0 it relocates to fend
; (after the fsrc block).  route_src is the ROM source label (physical,
; after main_end).
route_src:
 if     RENDER_EN
        disp  SD_DISP           ; the routing table lives in bank 5
 else
        disp  fend              ; block 2, after the fsrc block (before FRFLAGS)
 endif
route_base:                     ; DTAB: the block's start (the table, then route_start)
 ifdef  DTAB_ON
; DTAB (SPEED-PLAN, 2026-11-26; PLAYABLE carts): the dispatch chain below as
; a precomputed jump table - tools/mkdtab.py runs the chain (assembled in
; build_playable.sh's first pass) for all 256 opcodes and writes the handler
; of each; the lookup costs ~80 T-states instead of ~150 compares.  The
; handlers see what the chain gave them: A = B = the opcode, HL DE kept.
        assert (dtab & 0xFF) == 0
dtab:
        include "build/dtab.inc"   ; 256 low bytes, then 256 high bytes
 endif
route_start:
 ifdef  DTAB_ON
        ld    b,a                 ; A = the opcode
        push  hl
        ld    l,a
        ld    h,dtab >> 8
        ld    a,(hl)
        inc   h
        ld    h,(hl)
        ld    l,a
        ex    (sp),hl             ; HL back, the handler on the stack
        ld    a,b
        ret
 else
 if     RENDER_EN
        include "dispatch_main.inc"  ; the main chain, moved here (B', full cart)
 endif
        ; --- the Stage D intro opcode set
 ifdef  PLAYABLE
        cp    0x30                ; BOXFLAGS: setBoxFlags (src/sd_data.inc)
        jp    z,h_setboxfl
        cp    0xB0
        jp    z,h_setboxfl
 endif
        ; --- restart (0x98): reboot the cartridge (full cart only)
 if     RENDER_EN
        cp    0x98
        jp    z,h_restart
 endif
        ; --- the Stage F interaction opcode set
        cp    0x49
        jp    z,h_face
        cp    0xC9
        jp    z,h_face
        cp    0x74
        jp    z,h_getdist
        cp    0xF4
        jp    z,h_getdist
        cp    0x22
        jp    z,h_saveload
        cp    0xA2
        jp    z,h_saveload
        cp    0x90
        jp    z,h_getowner
        cp    0x10
        jp    z,h_getowner
        cp    0x0E
        jp    z,h_putatobj
        cp    0x4E
        jp    z,h_putatobj
        cp    0x8E
        jp    z,h_putatobj
        cp    0xCE
        jp    z,h_putatobj
        cp    0x0D
        jp    z,h_walkact
        cp    0x4D
        jp    z,h_walkact
        cp    0x8D
        jp    z,h_walkact
        cp    0xCD
        jp    z,h_walkact
        cp    0x16
        jp    z,h_random
        cp    0x96
        jp    z,h_random
        cp    0x24
        jp    z,h_loadego
        cp    0x64
        jp    z,h_loadego
        cp    0xA4
        jp    z,h_loadego
        cp    0xE4
        jp    z,h_loadego
        cp    0x58
        jp    z,h_override
        cp    0xC0
        jp    z,h_endcut
        cp    0x54
        jp    z,h_setoname
        cp    0xD4
        jp    z,h_setoname
        cp    0x5B
        jp    z,h_setbit
        cp    0x9B
        jp    z,h_setbit
        cp    0x34
        jp    z,h_getdist
        cp    0xB4
        jp    z,h_getdist
        cp    0xC6
        jp    z,h_decr
        cp    0x03
        jp    z,h_actroom
        cp    0x83
        jp    z,h_actroom
        cp    0x3C
 ifdef  PLAYABLE
        jp    z,snd_h_stop          ; MUSIC-TRIGGERS
 else
        jp    z,h_stopsound
 endif
        cp    0x52
        jp    z,h_follow
        cp    0xD2
        jp    z,h_follow
        cp    0xBC
 ifdef  PLAYABLE
        jp    z,snd_h_stop          ; MUSIC-TRIGGERS
 else
        jp    z,h_stopsound
 endif
        cp    0xAD
        jp    z,h_putroom
        cp    0xED
        jp    z,h_putroom
        cp    0x36
        jp    z,h_walkobj
        cp    0x76
        jp    z,h_walkobj
        cp    0xB6
        jp    z,h_walkobj
        cp    0xF6
        jp    z,h_walkobj
        cp    0x0A
        jp    z,h_asgnwi
        cp    0x7A
        jp    z,h_verbops
        cp    0xAC
        jp    z,h_drawsent
        cp    0x4C
        jp    z,h_waitsent
        cp    0xCC
        jp    z,h_pseudoroom
        cp    0xDB
        jp    z,h_setbit
        cp    0xB1
        jp    z,h_getbit
        cp    0x4A
        jp    z,h_chain
        cp    0xF5
        jp    z,h_findobj
        cp    0xA6
        jp    z,h_setrange
        cp    0xDA
        jp    z,h_add
        cp    0xBB
        jp    z,h_waitactor
        cp    0x2D
        jp    z,h_putroom
        cp    0x6D
        jp    z,h_putroom
        cp    0x1E
        jp    z,h_walkto
        cp    0x3E
        jp    z,h_walkto
        cp    0x5E
        jp    z,h_walkto
        cp    0x3B
        jp    z,h_waitactor
        cp    0x43
        jp    z,h_getax
        cp    0xC3
        jp    z,h_getax
        cp    0x23
        jp    z,h_getay
        cp    0xA3
        jp    z,h_getay
        ld    b,a                 ; BUS H3: every doSentence form - 0x19 +
        and   0x1F                ; the P1/P2/P3 var bits (0x79 / 0xB9 were
        cp    0x19                ; unrouted: the phone bill's "use with")
        ld    a,b
        jp    z,h_dosent
 ifdef  PLAYABLE
        ld    b,a                 ; BUS H4: ifClassOfIs, the four forms
        and   0x3F
        cp    0x1D
        ld    a,b
        jp    z,h_ifclass
 endif
 ifdef  PLAYABLE
        cp    0x33
        jp    z,h_ro2               ; ROOM-COLOR: sub-op 2 recolours
        cp    0x73
        jp    z,h_ro2
 else
        cp    0x33
        jp    z,h_roomops
        cp    0x73
        jp    z,h_roomops
 endif
        cp    0x1C
 ifdef  PLAYABLE
        jp    z,snd_h_start         ; MUSIC-TRIGGERS: the player model
        cp    0x9C
        jp    z,snd_h_start
        cp    0x7C
        jp    z,snd_h_run
        cp    0xFC
        jp    z,snd_h_run
 else
        jp    z,h_startsound
        cp    0x9C
        jp    z,h_startsound
        cp    0x7C
        jp    z,h_issound
        cp    0xFC
        jp    z,h_issound
 endif
        cp    0xAE
        jp    z,h_waitmsg
        cp    0xA8
        jp    z,h_nezero
        cp    0x40
        jp    z,h_cutscene
        cp    0x60
        jp    z,h_cursor
        cp    0x94
 if     RENDER_EN
        jp    z,dlg_pr94          ; DIALOGUE: the talker, then h_print2
 else
        jp    z,h_print2
 endif
        cp    0xD8
 if     RENDER_EN
        jp    z,dlg_prego         ; DIALOGUE: the talker, then h_printego
 else
        jp    z,h_printego
 endif
        jp    h_getcostume_route ; back to main for the tail (bank 5 / inline)
 endif
 if     RENDER_EN
        ; the full cart's fx_code group: moved here from fsrc (2026-11-20
        ; space step) - bank 5 is paged in whenever the route chain runs,
        ; so its handlers keep the same environment; the route blob ships
        ; it with no boot or extract_bank5.py change
        include "fx_code.inc"
        include "fullcart_b5.inc" ; MAIN-SPACE: moved out of the main block
 endif
route_end:
        ent
route_len       equ   route_end - route_base   ; DTAB: from the block's start (the table precedes route_start)

; --- the fx_code block (harness only): assembled to run at XMAIN, copied
; there by the boot.  The full cart includes fx_code.inc in the route block.
 if     !RENDER_EN
xsrc:
        disp  XMAIN
xstart:
        include "fx_code.inc"
        include "sd_code.inc"   ; the Stage D model (harness): XMAIN, not the
                                ; main block (2026-11-20 main-block space step)
xend:
        ent
xlen            equ   xend-xstart
        assert XMAIN + xlen <= 0x8000
 endif

; --- the Stage D model + data, bank 5 under RENDER_EN=1 (the full cart).
; sd_code_src / sd_data_src are PHYSICAL ROM labels (after main_end) -
; tools/extract_bank5.py slices these blobs out of bank 0 into bank 1.
 if     RENDER_EN
sd_code_src:
        disp  SD_CODE
        include "sd_code.inc"
        include "aymusdma.inc"    ; MUSIC-DMA: the DMA output stage (bank 5)
        include "redraw.inc"      ; REDRAW-ON-CHANGE (bank 5)
sd_code_end:                      ; GAMEMUS-BOOT: the blob's real end (after
        ent                       ; the include - stage_d_end is sd_code's)
sd_code_len     equ   sd_code_end - SD_CODE
        assert DMA_RING + DMA_RING_LEN <= DMA_VARS        ; GATE3-IRQ H12
        assert DMA_VARS + DMA_VARS_LEN <= RD_DIRTY        ; REDRAW-ON-CHANGE
        assert DMA_VARS + DMA_VARS_LEN <= MUS_SCR && MUS_SCR + 13 <= RD_DIRTY  ; SEEK-KEEP
        assert MUS_RAM + MUS_RAM_LEN <= GM_ARM            ; SEEK-KEEP: MS_SIZE 43
        assert (MUS_REGS & 0xFF) + 14 <= 0x100           ; ITEM-DE: D' = MUS_REGS >> 8 for all 14
        assert RD_CR < 0xA000                             ; below CHARMAP
        assert SF_DM >= 1 && SF_DI >= 1 && SF_D >= 1       ; SPLIT-SYNC: every loop runs
        assert (VNAMES & 0xFF) == 0                       ; VERB-PICK: 256-aligned
        assert VNAMES + 16 * VNAME_SZ <= COSTUMES         ; within the freed area
        assert VPOOL + 3 * VPOOL_SZ <= VPOOL_N && VPOOL_N < COSTUMES ; CREDITS
        assert RR_BLANK < OBJTAB                          ; OBJ-775: the packed table
        assert OBJTAB + OBJ_N <= 0xA000                   ; after RD_*, below CHARMAP
sd_data_src:
        disp  SD_DATA
        include "sd_data.inc"
        ent
; STEP5D (DIR-BLOB, 2026-11-22): the RAM room directory (rule (a): read by
; room_lookup / entry_id_of / data_ptrs - RAM, never bank-0 ROM) as the
; fifth boot blob: extract_bank5.py moves this source to cart bank 4 (entry
; at 0x3FEC), main init copies it to DIRCODE, after the camera block
dir_src:
        disp  DIRCODE
dir_start:
        include "build/rooms_dir.inc"
; DIALOGUE: the dialogue blob's boot copy (bank 4 at 0x0000, its entry at
; 0x3FE8) - called once from main init, right after this blob's own copy
dlg_boot:
        ld    hl,0x3FE8
        ld    e,(hl)
        inc   hl
        ld    d,(hl)
        inc   hl
        ld    c,(hl)
        inc   hl
        ld    b,(hl)
        ex    de,hl
        ld    de,DLGCODE
        ldir
        ret                         ; (BANK4-FULL: the sound blob's copy
 ifdef  PLAYABLE                    ; moved to the actor page's boot copy)
; BUS H9 (2026-11-23): A = a room -> A = the room whose resource it shows: a
; pseudo room (>= 0x80, script 108's pseudoRoom aliases) through RESMAP
; (bank 5 - every room_lookup caller has it in).  DE kept.
rl_alias:
        cp    0x80
        ret   c
        push  de
        and   0x7F
        ld    e,a
        ld    d,0
        ld    hl,RESMAP
        add   hl,de
        pop   de
        ld    a,(hl)
        ret
 endif
dir_end:
        ent
dir_len         equ   dir_end - dir_start
        assert DIRCODE + dir_len <= 0xB2A0      ; block 2's freed RAM (2b; B200-RAM: to COMMON)
; DIALOGUE (2026-11-22): the dialogue code as the sixth boot blob (bank 0
; is full): extract_bank5.py moves it to cart bank 4 (entry at 0x3FE8), main
; init copies it to DLGCODE, after the room directory
dlg_src:
        disp  DLGCODE
dlg_start:
; DIALOGUE (2026-11-22): the message text in the dialogue band (rows 0-1
; of the 0xC000 screen).  actor_talk / display_dialog (bank 5) store each
; segment's start in DLG_START and the string's script page in DLG_SPG;
; here, once per pass (bank 5 in), a new segment is drawn - up to its next
; code 2 / 3 / NUL; code 1 = a new line, codes 4-7 skip a byte, an 0x80
; byte adds a space; 40 columns, 2 rows - and the band clears when the
; message is over (MSG_HAVE = 0).  A render's band copy resets DLG_DS.
; Rule (a): DLG_* below; ACT_TILE is the line buffer (the actor pass, which
; owns it, runs after this and rebuilds it from scratch).
DLG_START:      defw  0             ; the current segment's first byte
DLG_SPG:        defb  0             ; the script page holding the string
DLG_DS:         defw  0             ; the segment drawn (0 = none)
DLG_ON:         defb  0             ; the band holds text
DLG_ACT:        defb  0             ; the talking actor (the print operand)
DLG_INK:        defw  0x0FFF        ; its talk colour as a Plus ink (pen 1)
; The print opcodes' routes come here first (bank 5 in, A = the opcode):
; the talker is recorded, the handler runs unchanged.
dlg_pr14:
        call  dlg_actor
        jp    h_print
dlg_pr94:
        call  dlg_actor
        jp    h_print2
dlg_prego:
        ld    a,(VARS)              ; VAR_EGO
        ld    (DLG_ACT),a
        ld    a,(ix+0)
        jp    h_printego
dlg_actor:
        ld    a,(ix+1)
        call  resolve_byte_p1       ; C = the actor (var-or-direct)
        ld    a,c
        ld    (DLG_ACT),a
        ld    a,(ix+0)
        ret
; DLG_ACT's talk colour (actor record +22, an EGA index) -> DLG_INK.
dlg_ink:
        ld    a,(DLG_ACT)
        call  actor_rec
        ld    a,(STR0COL)           ; TALK-COLOR H1: no such actor (255):
        jr    c,dk_col              ; the default talk colour (actorOps 0/5)
        ld    de,22
        add   hl,de
        ld    a,(hl)
dk_col:
        and   0x0F
        add   a,a
        ld    e,a
        ld    d,0
        ld    hl,dlg_ega
        add   hl,de
        ld    a,(hl)
        inc   hl
        ld    h,(hl)
        ld    l,a
        ld    (DLG_INK),hl
        ret
; the EGA palette as Plus inks: (red << 4) | blue, then green
dlg_ega:                            ; TALK-COLOR H1: indexed by the C64
                                    ; colour (v1): entry i = EGA zakmap[i]
        defb  0x00,0x00, 0xFF,0x0F, 0xA0,0x00, 0x0A,0x0A
        defb  0xAA,0x00, 0x00,0x0A, 0x0A,0x00, 0xF5,0x0F
        defb  0xF5,0x05, 0xA0,0x05, 0xFF,0x05, 0x55,0x05
        defb  0xAA,0x0A, 0x55,0x0F, 0x5F,0x05, 0xAA,0x0A
dlg_update:
 ifdef  PLAYABLE
        call  snd_tick              ; MUSIC-TRIGGERS: the sounds age
 endif
du_room:
        ld    hl,(DLG_START)        ; CAPTION H3: a new segment is drawn even
        ld    de,(DLG_SEEN)         ; when it ended in its own pass (a keep)
        or    a
        sbc   hl,de
        jr    nz,du_new
        ld    a,(MSG_HAVE)
        or    a
        jr    nz,du_msg
        ld    a,(DLG_APPEND)        ; CAPTION: kept text (code 2) stays
        or    a                     ; between the prints
        ret   nz
        ld    a,(DLG_ON)            ; no message: clear once
        or    a
        ret   z
        xor   a
        ld    (DLG_ON),a
        ld    h,a
        ld    l,a
        ld    (DLG_DS),hl
        jp    dlg_clear
du_msg:
        ld    hl,(DLG_START)
        ld    de,(DLG_DS)
        or    a
        sbc   hl,de
        ret   z                     ; this segment is on screen
du_new:
        ld    hl,(DLG_START)
        ld    (DLG_SEEN),hl
        ld    (DLG_DS),hl
        ld    a,1
        ld    (DLG_ON),a
        call  dlg_ink               ; the talker's colour for pen 1
        call  dlg_map               ; the string's page (TEXT-GARBAGE: dlg_map)
        ld    a,(DLG_APPEND)        ; CAPTION: after a keep the text goes on
        or    a                     ; where it stopped; else a fresh band
        jr    nz,du_app
        call  dlg_clear
        xor   a
        ld    (DLG_ER),a
        ld    (DLG_EC),a
du_app:
        xor   a
        ld    (DLG_APPEND),a        ; (set again if this one ends in a keep)
        ld    a,(DLG_ER)
        ld    d,a                   ; D = the row
        ld    hl,(DLG_START)
du_line:
        ld    a,(DLG_EC)
        cp    40
        jr    c,du_lc
        xor   a                     ; a full row: the next one
        ld    (DLG_EC),a
        inc   d
        ld    a,d
        cp    2
        ret   nc
        xor   a
du_lc:
        ld    (DLG_C0),a            ; this line's first column
        push  de
        ld    e,a
        ld    a,40
        sub   e
        ld    b,a                   ; B = the room left on the row
        ld    de,ACT_TILE
du_ch:
        ld    a,(hl)
        or    a
        jr    z,du_last             ; NUL: the string ends
        inc   hl
        ld    c,a
        and   0x7F
        cp    8
        jr    nc,du_put
        cp    1
        jr    z,du_eol              ; a new line
        cp    4
        jr    c,du_codes
 ifdef  PLAYABLE
        jp    du_c47                ; code 4: the number; 5-7 skipped
 else
        inc   hl                    ; codes 4-7 carry a byte
        jr    du_ch
 endif
du_codes:
        or    a
        jr    z,du_ch               ; code 0: nothing
        cp    2
        jr    nz,du_last            ; code 3: the segment ends
        ld    a,1                   ; code 2 (keep): the next print appends
        ld    (DLG_APPEND),a
        jr    du_last
du_put:
        ld    (de),a
        inc   de
        dec   b
        jp    z,du_full             ; the row is full: wrap (TEXT-ROW2: du_full)
        bit   7,c
        jr    z,du_ch
        ld    a,' '                 ; an inserted space
        ld    (de),a
        inc   de
        dec   b
        jr    nz,du_ch
du_eol:
        call  du_row                ; this row; the next one follows
        xor   a
        ld    (DLG_EC),a            ; (from column 0)
        inc   d
        ld    a,d
        cp    2
        jr    c,du_line
        dec   d                     ; past the last row: it stays the end
        ld    a,d
        ld    (DLG_ER),a
        ld    a,40
        ld    (DLG_EC),a
        ret
du_last:
        call  du_row                ; the last row drawn (DLG_EC = its end)
        ld    a,d
        ld    (DLG_ER),a
        inc   d
        ld    a,d
        cp    2
        ret   nc
        ld    a,(DLG_APPEND)        ; kept: the row below stays as it is
        or    a
        ret   nz
        xor   a                     ; ... else it is emptied
        jr    dlg_trim
; ACT_TILE's line (B = the room left) -> row D (on the stack) from column
; DLG_C0; DLG_EC = its end; the cells past it that the row held before are
; cleared.  Pops D, keeps HL.
du_row:
        pop   ix                    ; (the return address)
        xor   a
        ld    (de),a                ; NUL
        ld    a,(DLG_C0)
        ld    c,a
        ld    a,40
        sub   b                     ; 40 - B = C0 + the characters
        ld    (DLG_EC),a
        pop   de                    ; D = the row
        push  hl
        push  de
        push  af
        push  ix
du_draw:                            ; E2E-TEXT: kc_e2e.py reads the row here -
        ld    hl,ACT_TILE           ; ACT_TILE (NUL-ended), D the row, C its column
        ld    e,c                   ; from column C0
        ld    c,1
        call  draw_text             ; (draw_text preserves IX)
        pop   ix
        pop   af
        pop   de
        call  dlg_trim              ; A = the row's new width
        pop   hl
        push  ix                    ; return (sweep_indirect forbids jp (ix))
        ret
DLG_APPEND:     defb  0             ; CAPTION: the last segment ended in a keep
DLG_SEEN:       defw  0             ; CAPTION H3: the last DLG_START handled
DLG_ER:         defb  0             ; where the text ends: the row
DLG_EC:         defb  0             ; ... and the column
DLG_C0:         defb  0             ; the line being drawn starts here
; DLGW-CLEAR (DIALOGUE-PACE): row D keeps A cells; the cells it drew before
; past A are cleared.  Write-only (the upper-ROM window is on at 0xC000).
dlg_trim:
        ld    e,a                   ; E = the new width
        ld    a,d
        ld    hl,DLG_W
        add   a,l
        ld    l,a
        jr    nc,dtr_h
        inc   h
dtr_h:
        ld    a,(hl)                ; the old width
        ld    (hl),e
        sub   e
        ret   z
        ret   c                     ; nothing past the new text
        ld    c,a                   ; C = cells to clear
        ld    a,d                   ; HL = 0xC000 + row*80 + 2*E
        add   a,a
        add   a,a
        add   a,d                   ; row*5
        ld    l,a
        ld    h,0
        add   hl,hl
        add   hl,hl
        add   hl,hl
        add   hl,hl                 ; row*80
        ld    a,e
        add   a,a
        add   a,l
        ld    l,a
        ld    a,h
        adc   a,0xC0
        ld    h,a
        ld    b,8                   ; eight raster lines
dtr_line:
        push  bc
        push  hl
        ld    b,c
        xor   a
dtr_c:
        ld    (hl),a
        inc   hl
        ld    (hl),a
        inc   hl
        djnz  dtr_c
        pop   hl
        ld    bc,0x800
        add   hl,bc
        pop   bc
        djnz  dtr_line
        ret
DLG_W:          defb  0, 0          ; the cells each row holds
; The whole band: both rows emptied.
dlg_clear:
        ld    d,0
        xor   a
        call  dlg_trim
        ld    d,1
        xor   a
        jr    dlg_trim
 ifdef  DMA_IRQ_TEST
; The [irq] test: DMA 1 runs REPEAT 4095 / PAUSE 154 / INT / LOOP / STOP -
; 154 + 1 + 1 = 156 lines a loop = exactly 2 interrupts per 312-line frame,
; next to the 2 raster interrupts.  Called with the ASIC visible.  (DIALOGUE:
; moved into the dialogue blob - bank 0 had no room for it any more.)
dma_irq_test_arm:
        xor   a
        ld    (DMAT_ARM),a
        ld    hl,0
        ld    (DMA_TLOOPS),hl
        ld    hl,dmat_list
        ld    de,DMA_TLIST
        ld    bc,12
        ldir
        xor   a
        ld    (ASIC_DMA1+2),a      ; prescaler 0
        ld    hl,DMA_TLIST
        ld    (ASIC_DMA1),hl
        ld    a,(DCSR_SH)
        or    0x02                 ; channel 1 on
        ld    (DCSR_SH),a
        ld    (ASIC_DCSR),a
        ret
dmat_list:
        defw  0x1000 + 44, 0x2FFF, 0x1000 + 154, 0x4000, 0x4001, 0x4020   ; GATE3-IRQ: a 44-line lead; NO-DMA-INT: no INT (0x4000 = a 1-line NOP)
 endif
 ifndef PLAYABLE
; CREDITS: the playable carts carry the long verb names (credits.inc, in
; the sound blob); here the 15-char copy stays (as before 2026-11-22)
vn_tail:
        xor   a
        ld    (de),a                ; NUL
vr_pool:
vr_kill:
        ret
 endif
dlg_end:
        ent
dlg_len         equ   dlg_end - dlg_start
DLGCODE         equ   DIRCODE + dir_len
        assert DLGCODE + dlg_len <= 0xB2A0      ; block 2's freed RAM (2b; B200-RAM: to COMMON)
 ifdef  PLAYABLE
; MUSIC-TRIGGERS (2026-11-22): the v2 sound player's state, as the game's
; scripts see it (Player_V2::startSound / stopSound / getSoundStatus): one
; current sound and one queued (restartable) sound, by priority, each
; running for its length (tools/sndlen.py's table, cart page 31 at window
; 0xF000: [len lo, len hi, prio, restartable, track+1] x 120; len 0xFFFF =
; loops).  A mapped sound plays its Tandy track.  The seventh boot blob
; (bank 4, entry 0x3FE4) at SNDCODE - 0x9E67-0x9FFF audited free (rule (a),
; HYPOTHESES.md SND-RAM H1).  PLAYABLE only: the verification builds keep
; the reference trace's sounds, which never end (captured without audio).
snd_src:
        disp  SNDCODE
snd_start_:
SND_CUR:        defb  0             ; the current sound (0 = none)
SND_NEXT:       defb  0             ; the queued sound
SND_LEFT:       defw  0             ; the current sound's frames left
SND_FRM:        defb  0             ; SPR_FRM at the last tick
SND_NR:         defb  0
SND_PRIO:       defb  0
SND_RST:        defb  0
SND_CPRIO:      defb  0
SND_NPRIO:      defb  0
SND_T:          defb  0
SND_TP:         defb  0
SND_E:          ds    7             ; the table entry read last
SND_EL:         defw  0             ; DREAM-WAIT: the current sound's frames
; the opcode shims (bank 5 in, IX = the pc, A = the opcode)
snd_h_start:                        ; 0x1C / 0x9C startSound
        ld    a,(ix+1)
        call  resolve_byte_p1
        xor   a
        ld    (VARS+34),a           ; var 17 = VAR_MUSIC_TIMER = 0
        ld    (VARS+35),a
        jr    shs_go
snd_h_music:                        ; 0x02 / 0x82 startMusic
        ld    a,(ix+1)
        call  resolve_byte_p1
shs_go:
        ld    a,c
        ld    hl,snd_start
        call  snd_b1
        ld    de,2
        jp    adv_ix
snd_h_stop:                         ; 0x3C / 0xBC stopSound
        ld    a,(ix+1)
        call  resolve_byte_p1
        ld    a,c
        ld    hl,snd_stop
        call  snd_b1
        ld    de,2
        jp    adv_ix
snd_h_run:                          ; 0x7C / 0xFC isSoundRunning
        ld    a,(ix+2)
        call  resolve_byte_p1
        ld    a,c
        ld    hl,snd_running
        call  snd_b1
        ld    c,a
        ld    b,0
        ld    a,(ix+1)
        call  varaddr
        ld    (hl),c
        inc   hl
        ld    (hl),b
        ld    de,3
        jp    adv_ix
snd_route:                          ; the fallback route's tail
        cp    0xD0                  ; KAZOO H2: pickupObject, the var form
        jp    z,h_pickup
        cp    0xEC                  ; BUS H2: getObjPreposition
        jp    z,h_getobjprep
        cp    0x6C
        jp    z,h_getobjprep
        cp    0x02
        jr    z,snd_h_music
        cp    0x82
        jr    z,snd_h_music
        cp    0x20
        jp    nz,h_default
        xor   a                     ; 0x20 stopMusic: stopAllSounds
        ld    (SND_CUR),a
        ld    (SND_NEXT),a
        ld    de,1
        jp    adv_ix
; HL = a block-1 routine (the model, src/actor_b1.inc), A = its argument:
; it runs with base block 1 in, then bank 5 again (the callers' state).
; Returns its A and C.
snd_b1:
        push  af
        push  hl
        ld    a,0xC0
        call  cfg_set
        ld    a,(RMR2_BASE)
        and   0xE7
        call  rm_set
        pop   hl
        pop   af
        ld    de,sb1_back
        push  de
        push  hl
        ret                         ; -> the routine; it returns to sb1_back
sb1_back:
        push  af
        push  bc
        call  ibank_in
        pop   bc
        pop   af
        ret
; Once a pass (dlg_update, bank 5 in): the model ages the sounds (snd_age,
; C = the track wanted, 0xFF = none); a change starts / stops the music.
snd_tick:
        ld    hl,snd_age
        call  snd_b1
        ld    a,(GM_TRACK)
        cp    c
        ret   z
        push  bc
        call  ibank_out             ; the normal mapping (the DMA set-up)
        pop   bc
        call  gms_have              ; C = the track (0xFF = silence)
        jp    ibank_in
        include "credits.inc"     ; CREDITS (2026-11-22): the long verb names
; ZOOM-SWAP (2026-11-22): rr_objredraw with the view frozen around a large
; window (bb_freeze decides, in the actor core)
bb_objredraw:
        ld    a,(FW_ST)             ; DARK-B: the flashlight window (on, or a
        ld    hl,OBJ_REDRAW         ; lights change to check) runs the pass
        or    (hl)                  ; too - fw_pass at its end (rects empty:
        ret   z                     ; fw_pass leaves them so)
        ld    (hl),a
        ld    hl,bb_freeze
        call  snd_b1
        call  rr_objredraw
        ld    hl,bb_thaw
        jp    snd_b1
snd_end_:
        ent
snd_len_        equ   snd_end_ - snd_start_
SNDCODE         equ   0x9E70
        assert SNDCODE + snd_len_ <= 0xA000
        assert OBJTAB + OBJ_N <= SNDCODE
 endif
; ACTOR-SYS (2026-11-22): the actor page's three blobs (extract_bank5.py ->
; build/actpage.bin -> cart page ACT_PAGE; copied at boot, main init)
act_b2_src:
        disp  ACT_B2
act_b2_start:
        include "actor_b2.inc"
        ent
act_b2_len      equ   act_b2_end - act_b2_start
        assert rc_on_boot == RC_ON && ACT_B2 + act_b2_len == RC_ON + 1  ; ROOM-COLOR: the blob zeroes RC_ON
        assert PAL_RAM + 32 <= BB_COVER && BB_COVER < DM_ID && OM_PL + 2 <= DM_ID
act_core_src:
        disp  ACT_CORE
act_core_start:
        include "actor_b1.inc"
        ent
act_core_len    equ   act_core_end - act_core_start
        assert ACT_CORE + act_core_len <= SLOT_BASE
act_slot_src:
        disp  SLOT_BASE
act_slot_start:
        include "actor_slot.inc"
        include "actor_clip.inc"    ; PERF-CLIP: the core's overflow (kept out
act_slot_end:                       ; of actor_slot.inc: [slotz80] assembles it alone)
        ent
act_slot_len    equ   act_slot_end - act_slot_start
        assert SLOT_BASE + act_slot_len <= AC_MASKMAP
; BANK-1 space (2026-11-23): the ACT_TILE stubs that stay in ROM - shipped
; at the actor page's offset ST_OFF (window ST_WIN), copied per use
act_stubs_src:
        include "actor_stubs.inc"
act_stubs_end:
act_stubs_len   equ   act_stubs_end - act_stubs_src
ST_OFF          equ   0x2700        ; (0x2000 until ACTOR-DRAW S3a, 0x2400 until TURN-JITTER, 0x2500 until PERF-CLIP, 0x2600 until ACTOR-COMMIT: the slot grew)
ST_WIN          equ   0xC000 + ST_OFF
        assert ST_OFF + act_stubs_len <= 0x3000   ; below the sound table
; SLOT-CACHE (2026-12-17): c6_copy - sp_copy with RAM bank 6 at 0x4000 (the
; costume cache), the caller's config back after (CFG_LIVE first, cfg_set:
; an interrupt restores it).  tools/extract_bank5.py writes it at SP_HEAD
; into every script page's free head, beside sp_copy, so the slot in block 1
; can call it (assembled here, outside bank 0's 16 KB).
SP_HEAD         equ   0x0000
C6_COPY         equ   SP_HEAD
c6_copy_src:
        disp  SP_HEAD
c6_copy:
        ld    a,(CFG_LIVE)
        push  af
        ld    a,0xC6
        call  cfg_set
        call  sp_copy
        pop   af
        jp    cfg_set
        ent
c6_copy_len     equ   $ - c6_copy_src
        assert SP_HEAD + c6_copy_len <= SP_COPY
 endif
