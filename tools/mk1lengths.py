#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 asic79
# SPDX-License-Identifier: GPL-3.0-or-later
"""Generate build/v1_lengths.bin: the V1 instruction length for all 256 opcodes.

h_default (the Z80 fallback) and the Python reference's consume-only path both
use this table, so one derivation feeds both implementations and the two can be
compared against each other in a synthetic test.

Derivation: the operand fetches are scraped from the reference engine's handler
bodies (engines/scumm/script_v2.cpp, whose opcode table is shared by V1 and V2;
handler bodies may come from script_v5.cpp for handlers v2 reuses).  Each fetch
maps to bytes consumed, and var-or-direct fetches are resolved per opcode from
the opcode byte's own bits (PARAM_1 = 0x80, PARAM_2 = 0x40, PARAM_3 = 0x20):

    getResultPos()                 1 byte (V1/V2 read one byte)
    getVar()                       1 byte
    getVarOrDirectByte(PARAM_x)    1 byte (both forms are one byte wide)
    getVarOrDirectWord(PARAM_x)    1 byte if opcode & mask, else 2
    fetchScriptByte()              1 byte
    fetchScriptWord[Signed]()      2 bytes
    jumpRelative(...)              2 bytes (the signed jump word)

A handler that fetches operands after its body branches (setVarRange's value
loop, verbOps' sub-opcode switch, print's string, delay's 3-byte loop) cannot be
sized statically and gets length 0: the Z80 stops loudly through h_default on
those, which is safe because every dynamic opcode the verified paths execute has
an explicit handler.  A handler whose operand preamble completes before the
first branch is sized normally.

Two checks guard the derivation:

* engine trace: the sizes measurable from data/trace_engine.log's pc spacing -
  including the conditional family, where a jump target depends on the
  instruction length, which the Z80's verified boot replay pins down (0x88's
  var-form 5-byte frame lands the machine where the engine jumped) - must equal
  the derived length.
* reference handlers: every opcode in tools/v1ops.py's OP_TABLE is run through
  an instrumented Vm with a synthetic script, and the bytes it consumes (pc
  delta) must equal the derived length (for entries the derivation could size).
"""
from __future__ import annotations

import sys as _zsys, pathlib as _zp; _zsys.path.insert(0, str(_zp.Path(__file__).resolve().parent))
from zakpaths import ROOT, SCUMMVM, SCRATCH  # REPO-PATHS
import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "tools"))

SCUMM = (SCUMMVM / "engines/scumm")
# PATCHER (2026-12-20): a checkout without the ScummVM reference tree (the
# owner's originals patched in by ./patch_cart.sh, nothing else) keeps the
# table tools/prebuild.sh copied in (tools/patch_fixtures/prebuilt/
# v1_lengths.bin - ScummVM's operand rules, no game data); with the tree,
# the table is derived and checked as before
# the importers (opparity, test_opsem, e2e_names) need only handler_of: the
# fixture tools/patch_fixtures/v2_opcodes.json holds ScummVM's handler for
# each opcode (equal to the tree's for all 256, SPLIT H3)
HAVE_TREE = (SCUMM / "script_v2.cpp").is_file()
if HAVE_TREE:
    V2 = (SCUMM / "script_v2.cpp").read_text()
    BODIES_SRC = "\n".join((SCUMM / n).read_text()
                           for n in ("script_v2.cpp", "script_v3.cpp", "script_v5.cpp"))
else:
    import json as _json
    _FIX = _json.loads((ROOT / "tools" / "patch_fixtures" / "v2_opcodes.json").read_text())

# Sizes measured from data/trace_engine.log's pc spacing, or pinned down by the
# Z80's verified boot replay (a conditional's jump target depends on its length).
MEASURED = {
    0x1A: 4,                    # move, direct form
    0x44: 6, 0x04: 6, 0x08: 6, 0x48: 6, 0x38: 6,   # conditionals, direct
    0x88: 5,                    # isNotEqual, var form (Z80 replay)
    0x28: 4,                    # equalZero
    0x0C: 3, 0x13: 4, 0xFA: 3, 0x46: 2,
    0x42: 2, 0x62: 2, 0x68: 3, 0x71: 3, 0xF1: 3,
    0x72: 2, 0x50: 3, 0x51: 3, 0x58: 4, 0x60: 3, 0x32: 2,
    0x29: 4, 0x80: 1, 0x00: 1, 0xA0: 1, 0x18: 3, 0x70: 4,
}

PARAMS = {"PARAM_1": 0x80, "PARAM_2": 0x40, "PARAM_3": 0x20}
FETCH = [
    (r"getResultPos\s*\(", "pos"),       # one byte in V1/V2
    (r"getResultPosIndirect\s*\(", "pos"),  # script_v2.cpp: _resultVarNumber =
                                         # _scummVars[fetchScriptByte()] - one
                                         # byte, the var NUMBER read from a var
    (r"getActiveObject\s*\(", "activeobj"),   # = getVarOrDirectWord(PARAM_1)
    (r"getVarOrDirectWord\s*\(\s*(PARAM_\d)\s*\)", "vword"),
    (r"getVarOrDirectByte\s*\(\s*(PARAM_\d)\s*\)", "vbyte"),
    (r"getVar\s*\(", "byte"),
    (r"fetchScriptWordSigned\s*\(", "word"),
    (r"fetchScriptWord\s*\(", "word"),
    (r"fetchScriptByte\s*\(", "byte"),
]
CONTROL = ("if", "switch", "while", "for", "return", "goto", "case", "do ")


def handler_of(opcode: int) -> str | None:
    if not HAVE_TREE:
        return (_FIX.get(str(opcode)) or {}).get("handler")
    m = re.search(rf"OPCODE\(\s*0x{opcode:02x}\s*,\s*(\w+)\s*\)", V2)
    return m.group(1) if m else None


def body_of(handler: str) -> str | None:
    m = re.search(rf"\w+::{handler}\s*\([^)]*\)\s*\{{[^\n]*\n(.*?)^\}}",
                  BODIES_SRC, re.S | re.M)
    return m.group(1) if m else None


def scrape_body(opcode: int, body: str | None) -> int:
    """Total instruction bytes including the opcode byte; 0 = dynamic/unsized.

    A fetch seen after the body has branched makes the length depend on
    runtime data, which the scrape cannot resolve: those return 0.  A handler
    that fetches nothing directly delegates its operand fetches to a helper
    (o2_ifStateLocked -> ifStateNotZeroCommon -> getActiveObject): one level
    of delegation is followed, preferring a helper that actually fetches.
    """
    if body is None:
        return 0

    def walk(text: str) -> tuple[int, bool]:
        n = 1
        branched = False
        for line in text.splitlines():
            stripped = line.strip()
            if not stripped or stripped.startswith(("//", "/*", "*")):
                continue
            if stripped.startswith(CONTROL):
                branched = True
                continue
            fetched = False
            for pat, kind in FETCH:
                for m in re.finditer(pat, stripped):
                    fetched = True
                    if kind == "vword":
                        n += 1 if opcode & PARAMS[m.group(1)] else 2
                    elif kind == "activeobj":
                        n += 1 if opcode & PARAMS["PARAM_1"] else 2
                    elif kind == "word":
                        n += 2
                    else:
                        n += 1
            if "jumpRelative" in stripped:
                n += 2
                fetched = True
            if fetched and branched:
                return 0, True            # runtime-sized: unsized in the table
        return n, False

    n, dynamic = walk(body)
    if n == 1 and not dynamic:
        # no fetches here: follow one level of delegation
        for m in re.finditer(r"(?:\w+::)?(\w+)\s*\(", body):
            callee = m.group(1)
            if callee in ("jumpRelative",):
                continue
            hbody = body_of(callee)
            if hbody:
                n2, dyn2 = walk(hbody)
                if n2 > 1 or dyn2:
                    return 0 if dyn2 else n2
    return 0 if dynamic else n


def main() -> int:
    if not HAVE_TREE:
        if not (ROOT / "build" / "v1_lengths.bin").is_file():
            raise SystemExit(f"[lengths] {SCUMM} absent and no build/v1_lengths.bin")
        print(f"[lengths] {SCUMM} absent: build/v1_lengths.bin kept (the patcher's fixture)")
        return 0
    lengths = bytearray(256)
    dynamic = []
    for op in range(256):
        handler = handler_of(op)
        if handler is None:
            continue
        n = scrape_body(op, body_of(handler))
        lengths[op] = n
        if n == 0:
            dynamic.append(f"  {op:#04x} {handler}: dynamic/unsized")

    bad = 0
    for op, want in sorted(MEASURED.items()):
        got = lengths[op]
        if got == 0:
            # dynamic by design: the Z80 dispatches these with its own verified
            # handlers, so h_default never serves them - nothing to check
            continue
        if got != want:
            print(f"  engine-trace check: {op:#04x} derived {got}, "
                  f"measured {want}  MISMATCH")
            bad += 1

    # The print family is variadic by design: the handler walks the embedded
    # string (bytes until NUL, codes < 8), so no static length exists.  The
    # scrape cannot see that (o5_print's fetch count before the string looks
    # fixed), so force them dynamic - the Z80's h_print/h_printEgo and the
    # reference's parse_string handle the stream, and h_default never serves
    # these opcodes on any verified path.
    for op in (0x14, 0x94, 0xD8):
        if lengths[op]:
            dynamic.append(f"  {op:#04x} print-family: variadic (forced dynamic)")
            lengths[op] = 0

    # Engine-derived corrections where the scrape's rules cannot see the truth:
    # - setBitVar (0x1B/0x5B/0x9B/0xDB, script_v2.cpp o2_setBitVar):
    #   fetchScriptWord + getVarOrDirectByte(PARAM_1) + getVarOrDirectByte
    #   (PARAM_2).  The PARAM_2 fetch sits inside the closing `if` condition,
    #   which the scrape's CONTROL rule skips - but the condition byte is
    #   fetched unconditionally on every pass through the body.  Both
    #   var-or-direct byte forms are one byte wide, so every form is
    #   5 bytes total.  The reference handler set_bit_var consumes 4 operands.
    # - pseudoRoom (0xCC, o5_pseudoRoom): the resource-mapper list runs until
    #   a zero byte IN THE DATA - runtime-sized, dynamic (0).  The scrape saw
    #   only the leading fetch and sized it 2, which is wrong for any list
    #   longer than one entry.  The reference handler pseudo_room models the
    #   loop (engine-verified by [v1playF]); on the Z80 a 0 entry stops
    #   loudly through h_default until it has a real handler.
    SET_BIT_VAR_FORMS = (0x1B, 0x5B, 0x9B, 0xDB)
    for op in SET_BIT_VAR_FORMS:
        if lengths[op] != 5:
            dynamic.append(f"  {op:#04x} setBitVar: scrape corrected to 5 "
                           f"(word + byte + byte, if-condition fetch)")
            lengths[op] = 5
    if lengths[0xCC] != 0:
        dynamic.append("  0x00cc pseudoRoom: zero-terminated list in data "
                       "(forced dynamic)")
        lengths[0xCC] = 0

    # actorFollowCamera (0x52/0xD2, o5_actorFollowCamera) reads
    # getVarOrDirectByte(0x80) — a LITERAL mask, which the FETCH pattern
    # (PARAM_\d only) does not match, so the scrape sizes it 1 (opcode only).
    # It is one var-or-direct byte: 2 bytes total.
    for op in (0x52, 0xD2):
        if lengths[op] != 2:
            dynamic.append(f"  {op:#04x} actorFollowCamera: literal 0x80 mask, "
                           "corrected to 2")
            lengths[op] = 2

    # setObjectName (0x54/0xD4) reads a NUL-terminated name string via
    # loadPtrToResource(..., nullptr) — runtime-sized, so dynamic (0), the same
    # class as the print family (the scrape only sees the leading obj word).
    for op in (0x54, 0xD4):
        if lengths[op]:
            dynamic.append(f"  {op:#04x} setObjectName: name string in data "
                           "(forced dynamic)")
            lengths[op] = 0

    # reference-handler check: every OP_TABLE opcode must consume exactly the
    # derived number of bytes (static entries only); consumption counts every
    # byte() and word() fetch, so jumps' pc movement does not pollute it
    from v1ops import OP_TABLE, Stop, Yield
    from v1ref import Vm, Machine

    for op, handler in sorted(OP_TABLE.items()):
        got = lengths[op]
        if got == 0:
            continue
        script = bytes([op]) + bytes(range(0x10, 0x30)) + b"\x00"
        m = Machine({1: script})
        vm = Vm(script, m, 1)
        vm.pc = 4
        vm.opcode = op
        consumed = [0]

        def counting(name, orig):
            def hook(*a, **k):
                consumed[0] += 1 if name == "byte" else 2
                return orig(*a, **k)
            return hook

        vm.byte = counting("byte", vm.byte)
        vm.word = counting("word", vm.word)
        try:
            handler(vm)
        except (Stop, Yield):
            pass                          # stop/break/delay end the dispatch
        except Exception as e:
            print(f"  reference check: {op:#04x} raised {e!r}")
            bad += 1
            continue
        if consumed[0] != got - 1:
            print(f"  reference check: {op:#04x} handler fetched "
                  f"{consumed[0]} bytes, table says {got - 1} (plus opcode)  MISMATCH")
            bad += 1

    if bad:
        print(f"[lengths] {bad} MISMATCHES - not written")
        return 1

    (ROOT / "build" / "v1_lengths.bin").write_bytes(bytes(lengths))
    static = sum(1 for v in lengths if v)
    print(f"[lengths] {static} opcodes sized, {256 - static} dynamic/unknown "
          f"(0 = the Z80 stops loudly), engine-trace and reference checks pass")
    for line in dynamic:
        print(line)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
