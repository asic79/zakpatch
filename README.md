# zakpatch

Builds a cartridge image of *Zak McKracken and the Alien Mindbenders* for
the **Amstrad CPC 6128 Plus and GX4000 (Expanded to 128KB RAM)** from your own copy of the original
DOS game.

The cartridge is an independent port: a SCUMM interpreter written in Z80
assembly that runs the original game's scripts and data on the Plus, with
its hardware sprites, split screen and sound DMA. It plays the Tandy 1000
version of the music and sound, made from your copy by the game's own sound
driver. You can save to a Pico GX's SD card or to a disk.

This repository holds **no game data**. The cartridge is built on your
machine from your files. It is for your own use; do not share it.

This is version 1.1; see `CHANGELOG.md` for what changed.

## What you need

- Linux on x86-64 (the bundled Z80 assembler is a Linux binary).
- Python 3.11 or newer, and git.
- The original DOS release of the game (the EGA version): its files
  `00.lfl` to `58.lfl` and `zak.exe`. The patcher accepts exactly one
  release and checks every file's size and SHA-256 first, so any other
  version is refused before anything is built.

## Build the cartridge

```sh
git clone https://github.com/asic79/zakpatch.git
cd zakpatch
python3 -m venv .venv
.venv/bin/pip install -r requirements.txt

mkdir originals
cp /path/to/your/game/*.lfl /path/to/your/game/zak.exe originals/

./patch_cart.sh --out zak.cpr
```

The file names may be in upper or lower case. Use `--src DIR` to read them
from another directory instead of `originals/`. A run takes about two
minutes, most of it rendering the music, and needs no network.

The patcher:

1. checks your 60 files (a missing, unrecognised or corrupt file is named
   and nothing is written);
2. extracts the rooms, scripts, font and sound from them into `data/`, and
   renders the twelve music tracks with the game's own Tandy driver;
3. builds the cartridge (`build/zak_world.cpr`, copied to `--out`);
4. checks the result page by page against the reference build.

The last line should read:

    patch_cart: VERIFIED - all 32 pages = the recorded patched release ...

That means your cartridge is byte for byte the tested one. Any other
result names what differs, and the exit status is non-zero.

`data/`, `dos/`, `build/` and `originals/` hold game data and are ignored
by git.

## Playing

Write `zak.cpr` to a cartridge for a CPC 6128 Plus or GX4000 (a flash
cartridge such as the Pico GX), or load it in an emulator that supports
Plus cartridges. A save made with one build is refused by another build
("This save is from another version").

#### Controls:
- A / Fire1: Action
- S / Fire2: Cancel / Double-tap skips cutscenes / Cursor double speed when held down
- Cursor keys / DPad: Cursor movement
- P / GX4000 Pause button: Save/Load menu

#### Save/Load:
- The game will recognise the PicoGX and will use its save to SD card feature. If another flashcart is used, such as the C4CPC, the save/load function will use Drive A:
- PicoGX is the only way to save a game on a GX4000

## Licence

GPL-3.0-or-later; see `LICENSE` and `NOTICE.md`. The game is not included
and is not covered. This is an unofficial, non-commercial fan project, not
affiliated with or endorsed by the game's rights holders.
