#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 asic79
# SPDX-License-Identifier: GPL-3.0-or-later
"""zakcpc paths (REPO-PATHS, 2026-11-25): every location the tools use, derived
from this file's own place in the checkout - the project can live anywhere
(any directory) without editing a tool.

    from zakpaths import ROOT, SCUMMVM, SCRATCH

ROOT     the checkout (this file is ROOT/tools/zakpaths.py)
SCUMMVM  the patched ScummVM source tree, ROOT/cache/scummvm (git-ignored;
         tools/build_scummvm.sh clones and builds it there).  Override with
         the environment variable ZAKCPC_SCUMMVM.
SCRATCH  a throw-away working directory, ROOT/cache/scratch (git-ignored;
         created on first use).  Override with ZAKCPC_SCRATCH.

Nothing outside ROOT is needed; never add an absolute path to a tool - the
[paths] check in check.sh fails on one."""
import os
import pathlib

ROOT = pathlib.Path(__file__).resolve().parent.parent
SCUMMVM = pathlib.Path(os.environ.get("ZAKCPC_SCUMMVM", str(ROOT / "cache" / "scummvm")))
SCRATCH = pathlib.Path(os.environ.get("ZAKCPC_SCRATCH", str(ROOT / "cache" / "scratch")))
SCRATCH.mkdir(parents=True, exist_ok=True)

if __name__ == "__main__":
    print(f"ROOT    {ROOT}\nSCUMMVM {SCUMMVM}\nSCRATCH {SCRATCH}")
