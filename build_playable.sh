#!/bin/sh
# SPDX-FileCopyrightText: 2026 asic79
# SPDX-License-Identifier: GPL-3.0-or-later
# The PLAYABLE full cart (2026-11-20): build_fullE.sh's build (boot script 1,
# rooms 46 + 58, the music on DMA) with -DPLAYABLE=1 - no trace handshake, so
# it runs on any emulator or real hardware without the MAME test probe.  Not
# a check (no comparison).  Output: build/zak_playable.cpr (+ its own
# bank0p.sym / .lst for debugging).
set -e
rm -f build/boot.txt   # AY-FIX-RUN: a test's leftover boot.txt must not pick the boot script
cd "$(dirname "$0")"
./tools/prebuild.sh   # BUILD-UNTRACK: data/prebuilt -> build/ (build/ is not in git)
# INPUT (2026-11-21): ./build_playable.sh game -> build/zak_playgame.cpr, the
# GAME's closure (boot script 1, rooms 46/58/1/2 - Esc skips the intro into
# Zak's bedroom); the default stays the intro cart (zak_playable.cpr).
MODE="${1:-intro}"
# ROOM-SWEEP (2026-11-22): ./build_playable.sh sweep -> build/zak_sweep.cpr,
# the world cart booting test script 241 (tools/mksweep.py: every room in
# turn) instead of script 1
SWEEP=0
if [ "$MODE" = sweep ]; then MODE=world; SWEEP=1; fi
# ROOM-SWEEP v2: ./build_playable.sh sweepvar -> build/zak_sweepvar.cpr, the
# world cart booting the real game, with the dormant script 241
if [ "$MODE" = sweepvar ]; then MODE=world; SWEEP=2; fi
# ROOM-SWEEP v4 (COLOUR-PARITY, 2026-11-27): ./build_playable.sh sweepsched ->
# build/zak_sweepsched.cpr: the real game with script 241 = loadRoom(var
# 240) and the test hooks (E2E_HOOKS); tools/emuharness/kc_sweep.py posts
# var 240 = the room and runScript(241) through MBOX once per room - a fresh
# start each room (a cutscene that froze the last one cannot stop it)
if [ "$MODE" = sweepsched ]; then MODE=world; SWEEP=3; SJFLAGS="$SJFLAGS -DE2E_HOOKS=1"; fi
# E2E-3 (2026-11-27): ./build_playable.sh e2e -> build/zak_e2e.cpr, the world
# cart with the test driver's hooks (E2E_HOOKS: MBOX, schedule kinds 5 / 6 -
# the release cart's main block has no room for them)
E2E=0
if [ "$MODE" = e2e ]; then MODE=world; E2E=1; SJFLAGS="$SJFLAGS -DE2E_HOOKS=1"; fi
rm -f build/input_sched.bin   # CHECK-LANES: never a schedule in this cart (a stale one from an aborted [fullF] was baked in)
# PLAY-SCRIPT (2026-11-23): SCHED=<schedule.txt> ./build_playable.sh world bakes
# a scripted input (tools/mksched.py format, pass-keyed) into a TEST cart named
# build/zak_world_sched.cpr - never into the release cart; deleted again below
if [ -n "$SCHED" ]; then .venv/bin/python tools/mksched.py "$SCHED" > /dev/null; fi
PY=.venv/bin/python
export ZAK_BLANK_TEXT=1   # TICKET: the playable carts boot with blank text bands
SJ=tools/sjasmplus
# STEP5D (2026-11-22): ./build_playable.sh world -> build/zak_world.cpr,
# every room and every global script (the closure = all of data/scripts_dos)
ALLROOMS=$(ls data/rooms/room*.res | sed 's/.*room0*\([0-9]*\)\.res/\1/' | sort -n | grep -v '^46$' | tr '\n' ' ')
if [ "$MODE" = world ]; then
  $PY -c "import json,pathlib,sys; json.dump(sorted(int(f.stem[6:]) for f in pathlib.Path('data/scripts_dos').glob('script*.bin')) + ([241] if sys.argv[1] != '0' else []), open('build/boot_closureW.json','w'))" $SWEEP
  if [ $SWEEP = 1 ]; then
    $PY tools/mksweep.py ${SWEEP_PASSES:-30} ${SWEEP_FIRST:-1} ${SWEEP_LAST:-58} > /dev/null
    echo 241 > build/boot.txt
  fi
  [ $SWEEP = 2 ] && $PY tools/mksweep.py var ${SWEEP_PASSES:-30} > /dev/null
  [ $SWEEP = 3 ] && $PY tools/mksweep.py var ${SWEEP_PASSES:-30} > /dev/null
  $PY tools/mkbundle.py 46 build/boot_closureW.json > /dev/null
  rm -f build/boot.txt   # ROOM-SWEEP: never left for another build
elif [ "$MODE" = game ]; then
  $PY tools/mkbundle.py 46 build/boot_closureG.json roomdata 58,1,2 > /dev/null
else
  $PY tools/mkbundle.py 46 build/boot_closureE.json roomdata 58 > /dev/null
fi
$PY tools/make_split.py 46 > /dev/null
cp build/bank1_res.bin build/bank1_res046.bin
$PY tools/make_split.py 58 _58 > /dev/null
if [ "$MODE" = world ]; then
  for r in $ALLROOMS; do
    [ "$r" = 58 ] || $PY tools/make_split.py $r _$r > /dev/null
  done
  $PY tools/mkbank1.py 46 $ALLROOMS spages
  OUTCPR=build/zak_world.cpr
  [ $SWEEP = 1 ] && OUTCPR=build/zak_sweep.cpr
  [ $SWEEP = 2 ] && OUTCPR=build/zak_sweepvar.cpr
  [ -n "$SCHED" ] && OUTCPR=build/zak_world_sched.cpr
  [ $SWEEP = 3 ] && OUTCPR=build/zak_sweepsched.cpr
  [ $E2E = 1 ] && OUTCPR=build/zak_e2e.cpr
elif [ "$MODE" = game ]; then
  $PY tools/make_split.py 1 _1 > /dev/null
  $PY tools/make_split.py 2 _2 > /dev/null
  $PY tools/mkbank1.py 46 58 1 2 spages > /dev/null
  OUTCPR=build/zak_playgame.cpr
else
  $PY tools/mkbank1.py 46 58 spages > /dev/null
  OUTCPR=build/zak_playable.cpr
fi
$PY tools/mkinvhome.py > /dev/null   # TICKET-INV: the home-room table (needs rooms_dir.inc)
$PY tools/mk1lengths.py > /dev/null
$PY tools/mkmusic.py > /dev/null
$PY tools/mkbuildid.py > /dev/null   # PICOGX-SAVE: this build's id (the save header)
$SJ --raw=build/bank0m.bin --sym=build/bank0m.sym --lst=build/bank0m.lst \
    -DRENDER_EN=1 -DPLAYABLE=1 ${VISA:+-DVISA_CHECK=1} $SJFLAGS src/zak.asm > /dev/null
# DTAB (SPEED-PLAN, 2026-11-26): the dispatch chain -> a jump table (the
# first pass above assembles the chain; tools/mkdtab.py runs it per opcode)
# (DTAB=0 keeps the chain - the A/B test builds)
if [ "${DTAB:-1}" = 1 ]; then
  $PY tools/mkdtab.py build/bank0m.lst build/bank0m.sym > /dev/null
  $SJ --raw=build/bank0m.bin --sym=build/bank0m.sym --lst=build/bank0m.lst \
      -DRENDER_EN=1 -DPLAYABLE=1 -DDTAB_ON=1 ${VISA:+-DVISA_CHECK=1} $SJFLAGS src/zak.asm > /dev/null
fi
$PY tools/mkmusbanks.py 8 > /dev/null
$PY tools/mkfxrom.py --cart > /dev/null   # SFX-DOS: the effect player + programs -> cart page 7 (needs bank0m.sym, bank7m.bin)
$PY tools/sndlen.py --table > /dev/null   # MUSIC-TRIGGERS: the sound table (page 31; needs musbanks.json)
$PY tools/extract_bank5.py > /dev/null
$SJ --raw=build/bank1m.bin src/bank1_merged.asm > /dev/null
# COSTUME-PAGE (2026-11-24): the raw DOS costumes for the costume slot - page
# 15 (directory at 0xC000, build/cost_syms.inc) + page 14 after the music;
# replaces the stale 300 Hz musbank_15.bin.  Verified in the .cpr below.
$PY tools/mkcostpage.py > /dev/null
$PY tools/mkcpr.py $OUTCPR build/bank0m.bin build/bank1m.bin \
    build/bank2s.bin build/bank3s.bin build/bank4m.bin build/bank5m.bin build/bank6m.bin build/bank7m.bin \
    build/musbank_08.bin build/musbank_09.bin build/musbank_10.bin build/musbank_11.bin build/musbank_12.bin build/musbank_13.bin build/musbank_14c.bin build/costpage15.bin $(cat build/respages.args)   # GATE B: the room pages (16+)
$PY tools/mkcostpage.py --verify $OUTCPR
rm -f build/input_sched.bin   # PLAY-SCRIPT: never left for another build
cp build/bank0m.sym build/bank0p.sym
cp build/bank0m.lst build/bank0p.lst
md5sum $OUTCPR
