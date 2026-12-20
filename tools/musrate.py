# SPDX-FileCopyrightText: 2026 asic79
# SPDX-License-Identifier: GPL-3.0-or-later

"""MUSIC-150HZ (2026-11-24): the game carts' music rate - one place.

The Tandy tracks are converted at MUS_HZ (tools/vgm2ay.py) and the DMA ring
plays SLOTS slots per 312-line frame, TICK_LINES lines each
(src/aymusdma.inc: 3 x 104 by default, 6 x 52 with `define MUS_300`).
Owner 2026-11-24: 150 Hz (no audible difference in the 300 / 150 Hz
listening test; half the music refill).  The prototype music carts
(build_aymus300.sh, build_aymusF.sh, build_aymusdma.sh) stay at 300 Hz.
"""
MUS_HZ = 150
SLOTS = MUS_HZ // 50          # slots per 50 Hz frame
TICK_LINES = 312 // SLOTS     # scan lines per slot
