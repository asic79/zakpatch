#!/bin/bash
# SPDX-FileCopyrightText: 2026 asic79
# SPDX-License-Identifier: GPL-3.0-or-later
# BUILD-UNTRACK (2026-11-26): build/ is ignored by git.  The few derived
# INPUTS no build step makes (reference dumps, hand-made test scripts -
# their sources are gone or external) live in data/prebuilt/ and are copied
# into build/ here before any build or check (cheap, idempotent).
set -e
cd "$(dirname "$0")/.."
mkdir -p build/extra   # the test-script generators write there
[ -d data/prebuilt ] && cp -r data/prebuilt/. build/
exit 0
