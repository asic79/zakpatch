# SPDX-FileCopyrightText: 2026 asic79
# SPDX-License-Identifier: GPL-3.0-or-later

"""Bundle ids of the rooms' entry (ENCD) and exit (EXCD) scripts - ONE table
for tools/mkbundle.py, tools/mkbank1.py and tools/compare_play.py
(2026-11-20, the [playGame] cart: the comparator used to assume 200 + the
room's index, which only held for the 46/58/50 builds).  Room data blobs
stay positional: BOXDATA 210 + 2k, OBJDATA 211 + 2k for the k-th listed
room.  Ids are bytes; 210+ is the room-data range, so rooms here stay < 210.
"""
ENTRY_IDS = {46: 200, 58: 201, 50: 202, 1: 206, 2: 207, 16: 196}   # engine 10002 (16: Z80-GAMEPATH; globals end at 153)
EXIT_IDS = {46: 203, 58: 204, 50: 205, 1: 208, 2: 209, 16: 197}    # engine 10001
