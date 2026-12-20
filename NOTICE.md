<!-- SPDX-FileCopyrightText: 2026 asic79 -->
<!-- SPDX-License-Identifier: GPL-3.0-or-later -->

# Notice

zakpatch - builds a port of a SCUMM v1 game for the Amstrad CPC 6128 Plus /
GX4000 from the user's own copy of the game.
Copyright (C) 2026 asic79

This program is free software: you can redistribute it and/or modify it
under the terms of the GNU General Public License as published by the Free
Software Foundation, either version 3 of the License, or (at your option)
any later version.

This program is distributed in the hope that it will be useful, but WITHOUT
ANY WARRANTY; without even the implied warranty of MERCHANTABILITY or
FITNESS FOR A PARTICULAR PURPOSE.  See the GNU General Public License for
more details.

You should have received a copy of the GNU General Public License along
with this program (`LICENSE`).  If not, see <https://www.gnu.org/licenses/>.

Every file in this repository is GPL-3.0-or-later - its SPDX header, or
`REUSE.toml` for files that cannot carry one - unless listed below.

## Third-party material

| Path | What it is | Licence |
|---|---|---|
| `tools/patch_fixtures/v2_opcodes.json`, `tools/patch_fixtures/prebuilt/v1_lengths.bin` | tables derived from ScummVM's SCUMM v2 opcode table and operand rules | GPL-3.0-or-later; ScummVM is the legal property of its developers (https://www.scummvm.org) |
| `tools/pv2_tables.py`, `tools/mkfx.py`, `src/fxplay.asm`, `src/fx_code.inc` | the sound-effect player: tables copied from, and code ported from, ScummVM's Player_V2Base | GPL-3.0-or-later; derived from ScummVM, the legal property of its developers |
| `tools/sjasmplus` | the SjASMPlus Z80 cross-assembler v1.24.0 (https://github.com/z00m128/sjasmplus), binary | BSD-3-Clause, Copyright (c) 2016 aprisobal - `LICENSES/BSD-3-Clause.txt` |

## The game

No part of the original game - its data, scripts, graphics, text, music or
program - is in this repository.  `./patch_cart.sh` builds the cartridge
from a copy of the original DOS release that the user supplies; the
resulting cartridge image contains that game data and is for the owner of
that copy only - do not distribute it.

This is an unofficial, non-commercial fan project.  It is not affiliated
with, endorsed or sponsored by Lucasfilm Ltd., LucasArts, Lucasfilm Games
or The Walt Disney Company.  Game titles and trademarks belong to their
respective owners and are used only to identify the game this software
works with.
