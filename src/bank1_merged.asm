; SPDX-FileCopyrightText: 2026 asic79
; SPDX-License-Identifier: GPL-3.0-or-later
; Cartridge bank 1 for the merged cart: the script bundle at 0x0000 (copied to
; SCRIPT = 0x9740 by the interpreter at boot), followed by the room resource
; (staged to 0x4000 by the renderer).  The layout constants come from
; build/bank1_layout.inc, written by build_interp.sh.
        org   0
        incbin "build/bank1_merged.bin"
