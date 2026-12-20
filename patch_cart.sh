#!/bin/sh
# SPDX-FileCopyrightText: 2026 asic79
# SPDX-License-Identifier: GPL-3.0-or-later
# PATCHER (2026-12-20): build the cartridge from the owner's original files.
#   ./patch_cart.sh [--src DIR] [--out FILE]
# DIR (default ./originals): the DOS files 00.lfl-58.lfl and zak.exe
# (tools/patch_release.json); the Tandy music is rendered from them.
# Validates them, extracts into data/, runs ./build_playable.sh world, builds
# the leak guard's manifest and verifies the cart (tools/patcher.py,
# docs/PATCHER.md).  No network, no questions; any problem is a non-zero
# exit naming the file.
set -e
cd "$(dirname "$0")"
[ -x .venv/bin/python ] || { echo "patch_cart: .venv missing (docs/USER-GUIDE.md section 2)" >&2; exit 1; }
exec .venv/bin/python tools/patcher.py patch "$@"
