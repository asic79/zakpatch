#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 asic79
# SPDX-License-Identifier: GPL-3.0-or-later
"""PATCHER (2026-12-20): build the cartridge from the owner's original files.

The published tree carries no game data (docs/PATCHER.md).  Whoever owns the
original release turns a clean checkout into the finished cart with

    ./patch_cart.sh [--src DIR] [--out FILE]        (this tool, `patch`)

DIR (default ./originals) holds the source set tools/patch_release.json
lists: the DOS files 00.lfl-58.lfl and zak.exe - nothing else (TANDY-EXTRACT:
the Tandy 1000 music is rendered from them by the game's own driver,
tools/tandydrv.py).  Steps, each stopping with a non-zero
exit that names the file on any problem - no fallback, no guessing, no
network, no question:

  1. validate: every listed file present, its size and SHA-256 the listed
     ones, 00.lfl's index magic 0x0A31 (after XOR 0xFF);
  2. place the originals where the verified build reads them - dos/ (a
     file already there must be the same, never overwritten);
  3. extract and convert into data/ (git-ignored): the room resources
     (data/rooms), the global scripts (data/scripts_dos), the font, the
     boot state, the twelve Tandy music tracks (data/music_tandy/NN.vgz,
     zak.exe's driver run on the sound resources, tools/tandy_tracks.json
     the timing) and their 50 Hz AY frames the build's old music table reads,
     the test scripts built from game scripts (tools/patch_recipes.json),
     and the owner's own inputs the tools read from data/
     (tools/patch_fixtures/); every output's SHA-256 checked against
     tools/patch_release.json;
  4. ./build_playable.sh world (the verified build, unchanged: costumes,
     music pages, effects, sound table come from dos/ and data/ there);
  5. in the maintainer's tree only (tools/nodata.py present): the leak
     guard's hash manifest (tools/nodata.py build, data/nodata/);
  6. verify: the cart's 32 pages against the recorded patched release
     (tools/patch_release.json "cart"); a difference names the pages and,
     inside each, the first differing offsets.

Other commands:
  tools/patcher.py extract [--src DIR]   steps 1-3 only
  tools/patcher.py verify FILE           step 6 on a cart
  tools/patcher.py recipe FILE           derive a recipe for FILE (game
                                         script runs of 8+ bytes + literals)
  tools/patcher.py record FILE           write FILE's page hashes as the
                                         "cart" record (after a reviewed change)
  tools/patcher.py extract --record-outputs [--src DIR]
                                         steps 1-3, storing every output's
                                         hash as the record (after a
                                         reviewed change)
"""
import argparse
import gzip
import hashlib
import json
import os
import pathlib
import shutil
import struct
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "tools"))
RELEASE = ROOT / "tools" / "patch_release.json"
RECIPES = ROOT / "tools" / "patch_recipes.json"
FIXTURES = ROOT / "tools" / "patch_fixtures"
DATA = ROOT / "data"

N_ROOMS = 58          # 01.lfl - 58.lfl
N_SCRIPTS = 155       # the index's script directory
N_COSTUMES = 37
N_OBJECTS = 775
INDEX_MAGIC = 0x0A31
# the index (00.lfl, XOR 0xFF): magic, the object bytes, the room table (61
# bytes + 61 words), the costume directory (37 bytes + 37 words), then the
# script directory (155 room bytes + 155 offset words) - tools/mkcostpage.py,
# tools/sndlen.py
SCRIPT_DIR = 2 + N_OBJECTS + 61 + 2 * 61 + 3 * N_COSTUMES
# the engine's state when the boot script starts, beyond the index's object
# owners / states (ScummVM's resetScummVars / the actor reset; the record
# tools/mkbootstate.py made from ScummVM's dump): var 6 = 32767, actor n's
# costume = n for actors 1-12
BOOT_VARS = [(6, 32767)]
BOOT_COSTUMES = [(n, n) for n in range(1, 13)]


def die(msg):
    print(f"patch_cart: {msg}", file=sys.stderr)
    sys.exit(1)


def sha(b):
    return hashlib.sha256(b).hexdigest()


def release():
    return json.loads(RELEASE.read_text())


# ---------------------------------------------------------------- validate
def resolve(src, path):
    """A listed path in src (a glob pattern must match exactly one file).
    -> (the file or None, a problem or None)"""
    if "*" not in path:
        p = src / path
        if p.is_file():
            return p, None
        # DOS copies often carry upper-case names (00.LFL, ZAK.EXE)
        hits = sorted(q for q in src.glob("*") if q.is_file() and q.name.lower() == path.lower()) \
            if src.is_dir() else []
        if len(hits) == 1:
            return hits[0], None
        if hits:
            return None, f"AMBIGUOUS {p}: {', '.join(q.name for q in hits)}"
        return None, f"MISSING {p}"
    hits = sorted(q for q in src.glob(path) if q.is_file())
    if len(hits) == 1:
        return hits[0], None
    if not hits:
        return None, f"MISSING {src / path}"
    return None, f"AMBIGUOUS {src / path}: {len(hits)} files match"


def validate(src):
    rel = release()
    bad = []
    for f in rel["files"]:
        p, why = resolve(src, f["path"])
        if why:
            bad.append(why)
            continue
        b = p.read_bytes()
        if len(b) != f["size"]:
            bad.append(f"UNRECOGNISED {p}: {len(b)} bytes, the accepted release's is {f['size']}")
        elif sha(b) != f["sha256"]:
            bad.append(f"CORRUPT {p}: SHA-256 {sha(b)[:16]}..., the accepted release's is {f['sha256'][:16]}...")
    idx = resolve(src, "00.lfl")[0]
    if idx is not None:
        d = idx.read_bytes()
        if len(d) < 2 or (d[0] ^ 0xFF) | (d[1] ^ 0xFF) << 8 != INDEX_MAGIC:
            bad.append(f"UNRECOGNISED {idx}: not a v1 index (magic 0x{INDEX_MAGIC:04X} after XOR 0xFF)")
    if bad:
        for m in bad:
            print(f"patch_cart: {m}", file=sys.stderr)
        die(f"{len(bad)} of {len(rel['files'])} source files missing, unrecognised or corrupt "
            f"in {src} - nothing was written")
    print(f"patch_cart: {len(rel['files'])} source files valid ({rel['release']})")
    return rel


# ---------------------------------------------------------------- extract
def lfl(src, n):
    return bytes(b ^ 0xFF for b in resolve(src, f"{n:02d}.lfl")[0].read_bytes())


def rooms(src):
    out = {}
    for n in range(1, N_ROOMS + 1):
        d = lfl(src, n)
        size = d[0] | d[1] << 8
        if size < 4 or size > len(d):
            die(f"{n:02d}.lfl: room resource size {size} outside the file ({len(d)} bytes)")
        out[n] = d[:size]
    return out


def scripts(src):
    idx = lfl(src, 0)
    p = SCRIPT_DIR
    out = {}
    cache = {}
    for i in range(N_SCRIPTS):
        room = idx[p + i]
        off = idx[p + N_SCRIPTS + 2 * i] | idx[p + N_SCRIPTS + 2 * i + 1] << 8
        if not room:
            continue
        d = cache.setdefault(room, lfl(src, room))
        if off + 2 > len(d):
            continue
        size = d[off] | d[off + 1] << 8
        if size < 4 or off + size > len(d):
            continue                      # 56, 57, 154: stale entries
        out[i] = d[off:off + size]
    return out


def boot_state(src):
    ob = lfl(src, 0)[2:2 + N_OBJECTS]
    out = bytearray()
    for i, v in BOOT_VARS:
        out += bytes([1, i, v & 0xFF, v >> 8])
    for i, v in BOOT_COSTUMES:
        out += bytes([2, i, v & 0xFF, v >> 8])
    for i in range(256):                  # object ids >= 256: not representable
        if ob[i] & 15:
            out += bytes([3, i, ob[i] & 15, 0])
    for i in range(256):
        if ob[i] >> 4:
            out += bytes([4, i, ob[i] >> 4, 0])
    return bytes(out + b"\xFF")


def font(src):
    import extract_font as ef
    exe = resolve(src, "zak.exe")[0].read_bytes()
    f = exe[ef.FONT_OFF:ef.FONT_OFF + ef.GLYPHS * 8]
    a = (ord("A") - 32) * 8
    if f[a:a + 8] != ef.A_GLYPH:
        die("zak.exe: the font's 'A' glyph is not where the accepted release has it")
    return f


def apply_recipe(steps, room, script):
    out = bytearray()
    for s in steps:
        if "script" in s:
            b = script[s["script"]]
        elif "room" in s:
            b = room[s["room"]]
        elif "hex" in s:
            out += bytes.fromhex(s["hex"])
            continue
        elif "zeros" in s:
            out += bytes(s["zeros"])
            continue
        else:
            die(f"recipe step {s}: unknown kind")
        if s["at"] + s["len"] > len(b):
            die(f"recipe step {s}: past the end of its source")
        out += b[s["at"]:s["at"] + s["len"]]
    return bytes(out)


def music():
    """The twelve Tandy tracks (tools/tandydrv.py: zak.exe's driver on the
    sound resources) -> {"music_tandy/NN.vgz": bytes}."""
    import tandydrv
    return {f"music_tandy/{k}": b for k, b in tandydrv.tracks(exe=ROOT / "dos" / "zak.exe").items()}


def ay50(tracks):
    """The tracks' 50 Hz AY frames (tools/vgm2ay.py --rate 50), as the old
    music table (tools/mkmusic.py) reads them: path -> bytes."""
    import vgm2ay
    out = {}
    tmpd = ROOT / "build" / "patcher_vgz"
    tmpd.mkdir(parents=True, exist_ok=True)
    try:
        for k in sorted(tracks):
            p = tmpd / pathlib.Path(k).name
            p.write_bytes(tracks[k])
            meta, frames = vgm2ay.convert(str(p), 50.0)
            stem = p.stem
            tmp = tmpd / "ay.bin"
            vgm2ay.write_ay(frames, str(tmp))
            out[f"prebuilt/ay/{stem}.ay.bin"] = tmp.read_bytes()
            tmp.unlink()
            out[f"prebuilt/ay/{stem}.ay.bin.json"] = json.dumps(meta, indent=2).encode()
            out[f"prebuilt/ay/{stem}.ayc.bin"] = vgm2ay.compact_frames(frames)
            p.unlink()
    finally:
        shutil.rmtree(tmpd, ignore_errors=True)
    return out


def place(src, rel):
    """The originals where the verified build reads them."""
    for f in rel["files"]:
        s = resolve(src, f["path"])[0]
        d = ROOT / "dos" / f["path"]
        if d.exists():
            if d.resolve() == s.resolve():
                continue
            if d.read_bytes() != s.read_bytes():
                die(f"{d.relative_to(ROOT)} exists and differs from {s} - move it aside first")
            continue
        d.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(s, d)


def extract(src, record_outputs=False):
    rel = validate(src)
    place(src, rel)
    room = rooms(src)
    script = scripts(src)
    out = {}
    recipes = json.loads(RECIPES.read_text())
    for n, b in room.items():
        out[f"rooms/room{n:03d}.res"] = b
    for i, b in script.items():
        out[f"scripts_dos/script{i:03d}.bin"] = b
    for path, steps in recipes.items():
        if path.startswith("_"):
            continue
        out[path] = apply_recipe(steps, room, script)
    out["prebuilt/font8.bin"] = font(src)
    out["prebuilt/boot_state.bin"] = boot_state(src)
    tracks = music()
    out.update(tracks)
    out.update(ay50(tracks))
    for p in sorted(FIXTURES.rglob("*")):
        if p.is_file():
            out[p.relative_to(FIXTURES).as_posix()] = p.read_bytes()
    if record_outputs:
        old = rel["outputs"]
        rel["outputs"] = {k: sha(out[k]) for k in sorted(out)}
        RELEASE.write_text(json.dumps(rel, indent=1) + "\n")
        print(f"patch_cart: recorded {len(out)} outputs ({sum(1 for k in out if k not in old)} new, "
              f"{sum(1 for k in old if k not in out)} gone, "
              f"{sum(1 for k in out if k in old and old[k] != sha(out[k]))} changed)")
    want = rel["outputs"]
    bad = [k for k in sorted(set(want) | set(out)) if sha(out.get(k, b"")) != want.get(k)]
    for k in bad:
        print(f"patch_cart: OUTPUT {'MISSING' if k not in out else 'UNEXPECTED' if k not in want else 'DIFFERS'} "
              f"data/{k}", file=sys.stderr)
    if bad:
        die(f"{len(bad)} extraction outputs differ from the recorded ones - nothing was written")
    for k, b in out.items():
        d = DATA / k
        d.parent.mkdir(parents=True, exist_ok=True)
        if not d.exists() or d.read_bytes() != b:
            d.write_bytes(b)
    print(f"patch_cart: {len(out)} files extracted into data/ - every one as recorded "
          f"({len(room)} rooms, {len(script)} scripts, {sum(1 for k in out if k.startswith('prebuilt/'))} prebuilt)")
    return out


# ---------------------------------------------------------------- the cart
def pages(cpr):
    b = cpr.read_bytes()
    if b[:4] != b"RIFF" or b[8:12] != b"AMS!":
        die(f"{cpr}: not a .cpr")
    out, i = {}, 12
    while i < len(b):
        cid, n = b[i:i + 4], struct.unpack_from("<I", b, i + 4)[0]
        if cid.startswith(b"cb"):
            out[int(cid[2:])] = b[i + 8:i + 8 + n]
        i += 8 + n + (n & 1)
    return out


def verify(cpr):
    rec = release().get("cart")
    pg = pages(cpr)
    print(f"patch_cart: {cpr.relative_to(ROOT) if cpr.is_relative_to(ROOT) else cpr} "
          f"SHA-256 {sha(cpr.read_bytes())}")
    if not rec:
        die("tools/patch_release.json has no cart record (tools/patcher.py record)")
    bad = 0
    idnote = ""
    for k in range(32):
        a, h = pg.get(k), rec["pages"][k]
        if a is not None and sha(a) == h:
            continue
        if k == 0 and a is not None:
            # a checkout that still holds the first PoC's files (the owner's
            # own data/prebuilt) hashes them into BUILD_ID: page 0 equal
            # but for BUILD_ID's places is reported, not failed
            ours = build_id()
            if ours is not None and ours != rec["build_id"]:
                sub = page0_with_id(a, ours, rec["build_id"], h)
                if sub:
                    idnote = (f" but for BUILD_ID 0x{ours:04X} at {sub} place(s) in page 0 (recorded "
                              f"0x{rec['build_id']:04X}): this checkout's build/ hashes the first PoC's files, "
                              "which the published tree does not carry (docs/PATCHER.md)")
                    continue
        bad += 1
        print(f"patch_cart: DIFFERS cart page {k}: SHA-256 {sha(a)[:16] if a else 'absent'}..., "
              f"recorded {h[:16]}...")
    if bad or (not idnote and sha(cpr.read_bytes()) != rec["sha256"]):
        die(f"the cart differs from the recorded patched release in {bad} page(s) "
            f"(the source tree changed since the record, or the build did)")
    print(f"patch_cart: VERIFIED - all 32 pages = the recorded patched release{idnote} ({rec['note']})")


def build_id():
    p = ROOT / "build" / "buildid.inc"
    if not p.is_file():
        return None
    import re
    m = re.search(r"BUILD_ID\s+equ\s+0x([0-9A-Fa-f]+)", p.read_text())
    return int(m.group(1), 16) if m else None


def page0_with_id(page, ours, theirs, want):
    """The number of places where swapping BUILD_ID `ours` for `theirs` in
    page 0 gives the recorded page (its SHA-256 `want`), else 0."""
    import itertools
    a, b = ours.to_bytes(2, "little"), theirs.to_bytes(2, "little")
    at = [i for i in range(len(page) - 1) if page[i:i + 2] == a]
    if len(at) > 12:
        return 0
    for n in range(1, len(at) + 1):
        for sub in itertools.combinations(at, n):
            p = bytearray(page)
            for i in sub:
                p[i:i + 2] = b
            if sha(bytes(p)) == want:
                return n
    return 0


def record(cpr):
    rel = release()
    pg = pages(cpr)
    rel["cart"] = {"sha256": sha(cpr.read_bytes()), "pages": [sha(pg[k]) for k in range(32)],
                   "build_id": build_id_of(cpr), "note": rel.get("cart", {}).get("note", "")}
    RELEASE.write_text(json.dumps(rel, indent=1) + "\n")
    print(f"recorded {cpr}: {rel['cart']['sha256']}")


def build_id_of(cpr):
    """BUILD_ID of the build that made cpr (its build/buildid.inc)."""
    p = cpr.parent / "buildid.inc"
    import re
    m = re.search(r"BUILD_ID\s+equ\s+0x([0-9A-Fa-f]+)", p.read_text()) if p.is_file() else None
    if not m:
        die(f"{p}: no BUILD_ID - record a cart from its own build/")
    return int(m.group(1), 16)


def recipe(path):
    b = pathlib.Path(path).read_bytes()
    pool = {int(p.stem[6:]): p.read_bytes() for p in (DATA / "scripts_dos").glob("script*.bin")}
    steps, i = [], 0
    while i < len(b):
        best = (0, None, None)
        for k, s in pool.items():
            for ln in range(min(len(b) - i, len(s)), best[0], -1):
                j = s.find(b[i:i + ln])
                if j >= 0:
                    best = (ln, k, j)
                    break
        if best[0] >= 8:
            steps.append({"script": best[1], "at": best[2], "len": best[0]})
            i += best[0]
        else:
            if steps and "hex" in steps[-1]:
                steps[-1]["hex"] += b[i:i + 1].hex()
            else:
                steps.append({"hex": b[i:i + 1].hex()})
            i += 1
    print(json.dumps(steps))


def main(argv):
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest="cmd", required=True)
    for c in ("patch", "extract"):
        s = sub.add_parser(c)
        s.add_argument("--src", default=str(ROOT / "originals"))
        if c == "patch":
            s.add_argument("--out")
        else:
            s.add_argument("--record-outputs", action="store_true")
    for c in ("verify", "recipe", "record"):
        sub.add_parser(c).add_argument("file")
    a = ap.parse_args(argv)
    if a.cmd in ("patch", "extract"):
        src = pathlib.Path(a.src).resolve()
        extract(src, getattr(a, "record_outputs", False))
        if a.cmd == "extract":
            return 0
        r = subprocess.run(["./build_playable.sh", "world"], cwd=ROOT)
        if r.returncode:
            die(f"./build_playable.sh world failed (exit {r.returncode})")
        cart = ROOT / "build" / "zak_world.cpr"
        if (ROOT / "tools" / "nodata.py").is_file():
            guard_manifest(src)
        verify(cart)
        if a.out:
            shutil.copyfile(cart, a.out)
            print(f"patch_cart: written {a.out}")
        return 0
    if a.cmd == "verify":
        verify(pathlib.Path(a.file).resolve())
    elif a.cmd == "recipe":
        recipe(a.file)
    else:
        record(pathlib.Path(a.file).resolve())
    return 0


def guard_manifest(src):
    """The maintainer's tree only (tools/nodata.py present - the release
    tree has no leak guard): the guard's hash manifest of the originals and
    of every extraction output that carries game data."""
    outs = []
    for pat in ("musbank_*.bin", "respage_*.bin", "split_screen_*.bin", "bank1_res_*.bin",
                "costpage15.bin"):
        outs += [str(p) for p in sorted((ROOT / "build").glob(pat))]
    # exactly the extraction outputs that carry game data: the recorded
    # outputs but the owner's fixtures and the .json metadata (a
    # directory would also take whatever else the owner keeps there)
    fixed = {p.relative_to(FIXTURES).as_posix() for p in FIXTURES.rglob("*") if p.is_file()}
    outs += [str(DATA / k) for k in sorted(release()["outputs"])
             if k not in fixed and not k.endswith(".json")]
    r = subprocess.run([sys.executable, str(ROOT / "tools/nodata.py"), "build", "--src", str(src),
                        "--extra", *outs], cwd=ROOT)
    if r.returncode:
        die("the leak guard's manifest (tools/nodata.py build) failed")


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
