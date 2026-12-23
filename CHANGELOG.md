# Changelog

## Version 1.1 (2026-12-23)

### Game

- **Faster lighter and flashlight.** Moving the light in the dark rooms
  is quicker: about 18 % for the flashlight and 26 % for the lighter. The
  lit area looks exactly as in version 1.

### Saves

Saves made with version 1 are refused by version 1.1 ("This save is from
another version").

### Reference build

`patch_cart: VERIFIED` means your cartridge is byte for byte this one:
SHA-256 `594a7c5a204db5faac31068f43ecca21f993732b83f4acfd766b788ab96fe406`.

## Version 1 (2026-12-23)

The first release. Changes since release candidate 5 (RC5, 2026-12-20):

### Game

- **Lighter and flashlight.** In the dark rooms the lit area is now the
  original game's: the same size and shape (rounded corners) and the same
  position relative to the pointer.
- **No flashing when the light moves.** Each part of the lit area is now
  drawn off-screen and copied in one go, so unlit graphics no longer flash
  while the lighter or flashlight moves. A move takes a little longer.
- **Percussion in the centre.** In every track with drums, all three drums
  now play on the middle sound channel.
- **Music from the game's own driver.** The music is rendered from your
  files by the game's own Tandy sound driver. "Hare Krishna Devotee" and
  "Modern Airport" now play correctly; RC5's versions of them had errors.

### Patcher

- New: the cartridge is built on your machine from your own copy of the
  DOS game (`./patch_cart.sh`). The repository holds no game data.
- The patcher checks all 60 game files before building, and checks the
  finished cartridge page by page against the reference build.
- Game file names are accepted in upper or lower case (`00.LFL`,
  `ZAK.EXE`).
- Licensed GPL-3.0-or-later.

### Saves

Saves made with a release candidate are refused by version 1 ("This save
is from another version").

### Reference build

`patch_cart: VERIFIED` means your cartridge is byte for byte this one:
SHA-256 `c900a9db1620c2b46968734909ff6f4907f20aa11c0ebb5fb4b6a346869d3dd0`.
