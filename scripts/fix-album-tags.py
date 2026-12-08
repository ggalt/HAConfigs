#!/usr/bin/env python3
"""Fix album-artist and album-title tags in an  <Album Artist>/<Album>/*.mp3  library.

Music Assistant credits every album without an ALBUMARTIST (ID3 TPE2) tag to
"Various Artists", and splits a folder into several albums when its tracks'
album titles differ. This script plans and applies the fixes, reversibly.

  fix-album-tags.py plan  ROOT [-o DIR]       read-only: DIR/plan.json + DIR/report.txt
  fix-album-tags.py apply ROOT PLAN [--undo FILE] [--group G ...] [--limit N]
  fix-album-tags.py undo  ROOT UNDO           put back the old values from an undo log
  fix-album-tags.py verify ROOT PLAN          check every planned value is on disk

ROOT is the folder holding the artist folders. Plans and undo logs store paths
relative to ROOT, so the same plan can be applied on Linux or Windows.

Only these text frames are ever written: TPE2 (album artist), TPE1 (track
artist, only where empty or a known truncation), TALB (album title) and TIT2
(song title) and TRCK (track number), the last two only from hand-made
plans that repair missing or broken values, plus
TPOS (disc number) where a disc suffix is removed from a title and the file has
none. Tags are loaded untranslated and saved in the file's own ID3 version
(2.3 stays 2.3), so other frames are written back unchanged, except that
mutagen drops frames with empty text. An ID3v1 tag is kept byte-for-byte. Before each file
is written, its current values must still equal the plan's "old" values (else
it is skipped), and an undo record is flushed to disk.

Needs: mutagen (pip install mutagen).
"""
import argparse, collections, json, os, re, sys, time, unicodedata
from pathlib import Path

from mutagen.id3 import ID3, ID3NoHeaderError, TALB, TIT2, TPE1, TPE2, TPOS, TRCK

FRAMES = {"TPE2": TPE2, "TPE1": TPE1, "TALB": TALB, "TPOS": TPOS, "TIT2": TIT2, "TRCK": TRCK}
VARIOUS = "Various Artists"
VARIOUS_FOLDERS = {"various", "various artists"}

# Albums whose album artist is decided by hand (folder/album -> fixes).
#   albumartist: value for every track (replaces a wrong existing value)
#   artist_fill: value for tracks with an empty track artist
OVERRIDES = {
    ("Alison Moyet", "ALF"):
        {"albumartist": "Alison Moyet", "artist_fill": "Alison Moyet",
         "why": "album artist was 'Various Artists' and tracks had no artist"},
    ("Dvorak, Antonin", "Symphony No. 9 & Slavonic Dances [Masur]"):
        {"albumartist": "Dvorak, Antonin", "why": "album artist was 'Various Artists'"},
    ("Pyotr Ilyich Tchaikovsky", "The Nutcracker - Disc 1"):
        {"albumartist": "Pyotr Ilyich Tchaikovsky", "why": "album artist was 'Various Artists'"},
    ("Schoolhouse Rock", "America Rock"):
        {"albumartist": "Schoolhouse Rock", "why": "album artist was 'Various Artists'"},
    ("Arthur Rubinstein", "Nocturnes - Chopin"):
        {"albumartist": "Arthur Rubinstein", "why": "album artist was 'The Nocturnes'"},
    ("Audio Books", "20,000 Leagues under the Sea"):
        {"albumartist": "Jules Verne", "why": "folder is 'Audio Books'; track artist 'Jules Verne/Harlan Ellison'"},
}
# Track artists cut short (ID3v1's 30-character limit) -> full name.
ARTIST_FIXES = {"Maitrise Saint-Pierre Aux Lien": "Maitrise Saint-Pierre Aux Liens De Bulle"}

DISC_RE = re.compile(r"\s*(?:[-,]\s*)?[(\[]?\s*(?:disc|disk|cd)\s*0*(\d+)(?:\s*of\s*\d+)?\s*[)\]]?\s*$", re.I)


def norm(x):
    x = unicodedata.normalize("NFKD", x or "").encode("ascii", "ignore").decode().lower()
    return re.sub(r"[^a-z0-9]", "", x.replace("&", "and"))


def text(tags, fid):
    f = tags.get(fid) if tags is not None else None
    return str(f.text[0]).strip() if f is not None and f.text else ""


def load(path):
    # translate=False: keep v2.3 frames as v2.3; load_v1=False: don't merge
    # ID3v1 fields into the v2 tag (mutagen would otherwise add e.g. Genre).
    try:
        return ID3(path, translate=False, load_v1=False)
    except ID3NoHeaderError:
        return None


# ---------------------------------------------------------------- plan
def plan_album(folder_artist, folder_album, tracks):
    """tracks: [(relparts, tags)] -> list of change dicts"""
    changes = []
    key = (folder_artist, folder_album)
    ov = OVERRIDES.get(key, {})
    artists = [text(t, "TPE1") for _, t in tracks]
    aas = [text(t, "TPE2") for _, t in tracks]
    albums = [text(t, "TALB") for _, t in tracks]

    def add(rel, fid, old, new, group, why):
        if old != new:
            changes.append({"file": rel, "frame": fid, "old": old or None, "new": new,
                            "group": group, "album": f"{folder_artist}/{folder_album}", "why": why})

    # --- track artist: known truncations, then empty ones (filled below)
    fixed_artists = [ARTIST_FIXES.get(a, a) for a in artists]
    for (rel, _), a, fa in zip(tracks, artists, fixed_artists):
        if fa != a:
            add(rel, "TPE1", a, fa, "artist-fix", "track artist was truncated")

    # --- album artist
    present = [a for a in aas if a]
    real_artists = [a for a in fixed_artists if a]
    spellings = collections.Counter(real_artists)
    one_artist = len({norm(a) for a in real_artists}) == 1
    if ov.get("albumartist"):
        target, group, why = ov["albumartist"], "clear-error", ov["why"]
    elif len(present) == len(aas):
        target = None                                   # every track tagged: leave alone
    elif folder_artist.lower() in VARIOUS_FOLDERS:
        target, group, why = VARIOUS, "compilation", "compilation folder without album artist"
    elif len(set(present)) == 1 and (norm(present[0]) in (norm(folder_artist), *map(norm, real_artists))):
        target, group, why = present[0], "partial", "album artist on some tracks only"
    elif one_artist:
        if len(spellings) == 1:
            target = real_artists[0]
        elif norm(folder_artist) == norm(real_artists[0]):
            target = folder_artist                      # spellings differ only in case etc.
        else:
            target = spellings.most_common(1)[0][0]
        group = "missing" if norm(target) == norm(folder_artist) and not present else "review"
        why = ("no album artist; every track by the same artist"
               + ("" if norm(target) == norm(folder_artist) else f" (folder is '{folder_artist}')")
               + ("" if not present else f"; replaces partial {sorted(set(present))}"))
    else:
        target, group = folder_artist, "review"
        why = f"no album artist; several track artists {sorted(spellings)[:3]}; using the folder name"
    if target:
        for (rel, _), aa in zip(tracks, aas):
            add(rel, "TPE2", aa, target, group, why)

    # --- empty track artists (not in compilations: "Various Artists" isn't a track's artist)
    fill = ov.get("artist_fill") or (target if target else (present[0] if len(set(present)) == 1 else ""))
    if folder_artist.lower() in VARIOUS_FOLDERS or norm(fill) == norm(VARIOUS):
        fill = ""
    if fill and any(not a for a in fixed_artists) and len({norm(a) for a in real_artists}) <= 1:
        for (rel, _), a in zip(tracks, fixed_artists):
            if not a:
                add(rel, "TPE1", "", fill, "artist-fill", "track had no artist")

    # --- album title: one title per folder
    distinct = set(albums)
    if len(distinct) > 1:
        stripped, discs = [], []
        for a in albums:
            m = DISC_RE.search(a)
            stripped.append(a[:m.start()].strip() if m else a)
            discs.append(int(m.group(1)) if m else None)
        bases = [s for s in stripped if s]
        if len({norm(s) for s in bases}) == 1:
            base = collections.Counter(bases).most_common(1)[0][0]
            why = ("disc number moved out of the title" if any(discs) else "") or "same title, different spelling"
            for (rel, t), a, d in zip(tracks, albums, discs):
                add(rel, "TALB", a, base, "album-title", why if a else "track had no album title")
                if d and not text(t, "TPOS"):
                    add(rel, "TPOS", "", str(d), "album-title", "disc number taken from the old title")
        else:
            changes.append({"file": None, "frame": None, "old": None, "new": None, "group": "review",
                            "album": f"{folder_artist}/{folder_album}",
                            "why": f"album titles differ and couldn't be merged: {sorted(distinct)[:4]}"})
    return changes


def cmd_plan(root, outdir):
    outdir.mkdir(parents=True, exist_ok=True)
    albums, skipped, t0 = collections.defaultdict(list), [], time.time()
    files = sorted(p for p in root.rglob("*") if p.is_file() and p.suffix.lower() == ".mp3")
    for i, p in enumerate(files, 1):
        rel = p.relative_to(root).parts
        if len(rel) != 3:
            skipped.append(("not in <artist>/<album>/", "/".join(rel))); continue
        tags = load(p)
        if tags is None:
            skipped.append(("no ID3v2 tag", "/".join(rel))); continue
        albums[(rel[0], rel[1])].append((list(rel), tags))
        if i % 2000 == 0:
            print(f"  read {i}/{len(files)} files...", file=sys.stderr)
    changes = []
    for (fa, fb), tr in sorted(albums.items()):
        changes += plan_album(fa, fb, sorted(tr, key=lambda x: x[0]))
    plan = {"root": str(root), "created": time.strftime("%Y-%m-%d %H:%M:%S"),
            "changes": [c for c in changes if c["file"]],
            "review": [c for c in changes if not c["file"]], "skipped": skipped}
    (outdir / "plan.json").write_text(json.dumps(plan, indent=1, ensure_ascii=False))
    write_report(plan, len(files), len(albums), outdir / "report.txt")
    print(f"read {len(files)} files in {len(albums)} album folders in {time.time() - t0:.0f}s")
    print(f"wrote {outdir / 'plan.json'} and {outdir / 'report.txt'}")
    print((outdir / "report.txt").read_text().split("\n\n")[0])


GROUP_TITLES = {
    "missing": "No album artist; every track by the folder's artist (the main fix)",
    "partial": "Album artist on some tracks only",
    "compilation": "Compilation folders without album artist -> 'Various Artists'",
    "clear-error": "Clear errors (hand-picked)",
    "review": "Judgement calls: check these",
    "artist-fix": "Truncated track artists",
    "artist-fill": "Tracks without an artist",
    "album-title": "One album title per folder",
}


def write_report(plan, nfiles, nalbums, path):
    by = collections.defaultdict(lambda: collections.defaultdict(list))
    for c in plan["changes"]:
        by[c["group"]][c["album"]].append(c)
    out = [f"Plan for {plan['root']} ({plan['created']}): {nfiles} files, {nalbums} album folders",
           f"{len(plan['changes'])} tag changes in {len({tuple(c['file']) for c in plan['changes']})} files"]
    for g in GROUP_TITLES:
        if by.get(g):
            out.append(f"  {g:12} {len(by[g]):4} albums  {sum(map(len, by[g].values())):5} changes")
    out.append(f"  not changed: {len(plan['review'])} albums to review by hand, {len(plan['skipped'])} files skipped")
    out.append("")
    for g, title in GROUP_TITLES.items():
        if not by.get(g):
            continue
        out.append(f"== {title} ({len(by[g])} albums)")
        for album, cs in sorted(by[g].items()):
            moves = collections.Counter((c["frame"], c["old"] or "(empty)", c["new"]) for c in cs)
            out.append(f"  {album}  [{cs[0]['why']}]")
            for (fid, old, new), n in sorted(moves.items()):
                out.append(f"      {fid} {old!r} -> {new!r}  x{n}")
        out.append("")
    if plan["review"]:
        out.append("== Not changed: review by hand")
        out += [f"  {r['album']}: {r['why']}" for r in plan["review"]]
        out.append("")
    if plan["skipped"]:
        out.append("== Skipped files")
        out += [f"  {why}: {f}" for why, f in plan["skipped"]]
    path.write_text("\n".join(out) + "\n")


# ---------------------------------------------------------------- apply / undo / verify
def set_frame(tags, fid, value):
    if value is None:
        tags.delall(fid)
    else:
        tags.setall(fid, [FRAMES[fid](encoding=3, text=[value])])


class Unsupported(Exception):
    pass


def save(tags, path):
    """Write the ID3v2 tag in the file's own version; leave ID3v1 byte-for-byte.

    mutagen would rebuild an existing ID3v1 tag from the v2 data, so it is
    removed for the save and the original 128 bytes are appended again."""
    with open(path, "rb") as f:
        f.seek(0, 2)
        size = f.tell()
        f.seek(max(0, size - 355))
        tail = f.read()
    v1 = tail[-128:] if tail[-128:-125] == b"TAG" else b""
    if v1 and len(tail) >= 355 and tail[-355:-351] == b"TAG+":
        raise Unsupported("has an extended ID3v1 (TAG+) block")
    tags.save(path, v2_version=tags.version[1] if tags.version[1] in (3, 4) else 4, v1=0)
    if v1:
        with open(path, "ab") as f:
            f.write(v1)


def cmd_apply(root, plan_path, undo_path, groups, limit):
    plan = json.loads(Path(plan_path).read_text())
    per_file = collections.OrderedDict()
    for c in plan["changes"]:
        if not groups or c["group"] in groups:
            per_file.setdefault(tuple(c["file"]), []).append(c)
    items = list(per_file.items())[:limit] if limit else list(per_file.items())
    done = skipped = 0
    with open(undo_path, "a", encoding="utf-8") as undo:
        for rel, cs in items:
            path = root.joinpath(*rel)
            tags = load(path)
            current = {c["frame"]: text(tags, c["frame"]) or None for c in cs}
            stale = [c for c in cs if current[c["frame"]] != c["old"]]
            if tags is None or stale:
                print(f"SKIP (changed since plan) {'/'.join(rel)}: "
                      + ", ".join(f"{c['frame']} is {current[c['frame']]!r}, plan expected {c['old']!r}" for c in stale))
                skipped += 1; continue
            undo.write(json.dumps({"file": list(rel), "frames": {c["frame"]: c["old"] for c in cs},
                                   "new": {c["frame"]: c["new"] for c in cs}}, ensure_ascii=False) + "\n")
            undo.flush(); os.fsync(undo.fileno())
            for c in cs:
                set_frame(tags, c["frame"], c["new"])
            try:
                save(tags, path)
            except Unsupported as e:
                print(f"SKIP {'/'.join(rel)}: {e}"); skipped += 1; continue
            check = load(path)
            bad = [c["frame"] for c in cs if text(check, c["frame"]) != c["new"]]
            if bad:
                sys.exit(f"VERIFY FAILED after writing {'/'.join(rel)}: {bad}. Stopping; undo log: {undo_path}")
            done += 1
            if done % 500 == 0:
                print(f"  {done} files written...")
    print(f"wrote {done} files, skipped {skipped}. Undo log: {undo_path}")


def cmd_undo(root, undo_path):
    entries = [json.loads(l) for l in Path(undo_path).read_text(encoding="utf-8").splitlines() if l.strip()]
    n = 0
    for e in reversed(entries):
        path = root.joinpath(*e["file"])
        tags = load(path)
        for fid, old in e["frames"].items():
            set_frame(tags, fid, old)
        save(tags, path); n += 1
    print(f"restored {n} files from {undo_path}")


def cmd_verify(root, plan_path):
    plan = json.loads(Path(plan_path).read_text())
    per_file = collections.defaultdict(list)
    for c in plan["changes"]:
        per_file[tuple(c["file"])].append(c)
    state = collections.Counter()
    for rel, cs in per_file.items():
        tags = load(root.joinpath(*rel))
        vals = [text(tags, c["frame"]) or None for c in cs]
        state["new" if all(v == c["new"] for v, c in zip(vals, cs)) else
              "old" if all(v == c["old"] for v, c in zip(vals, cs)) else "other"] += 1
    print(f"{len(per_file)} planned files: {state['new']} have the new values, "
          f"{state['old']} still the old ones, {state['other']} neither")


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    p = sub.add_parser("plan"); p.add_argument("root"); p.add_argument("-o", "--out", default=".")
    p = sub.add_parser("apply"); p.add_argument("root"); p.add_argument("plan")
    p.add_argument("--undo", default=None, help="undo log (default: undo-<time>.jsonl next to the plan)")
    p.add_argument("--group", action="append", help="only these groups (repeatable)")
    p.add_argument("--limit", type=int, default=0, help="only the first N files (for a trial run)")
    p = sub.add_parser("undo"); p.add_argument("root"); p.add_argument("undo")
    p = sub.add_parser("verify"); p.add_argument("root"); p.add_argument("plan")
    a = ap.parse_args()
    root = Path(a.root)
    if not root.is_dir():
        sys.exit(f"not a folder: {root}")
    if a.cmd == "plan":
        cmd_plan(root, Path(a.out))
    elif a.cmd == "apply":
        undo = a.undo or str(Path(a.plan).with_name(time.strftime("undo-%Y%m%d-%H%M%S.jsonl")))
        cmd_apply(root, a.plan, undo, set(a.group or []), a.limit)
    elif a.cmd == "undo":
        cmd_undo(root, a.undo)
    else:
        cmd_verify(root, a.plan)


if __name__ == "__main__":
    main()
