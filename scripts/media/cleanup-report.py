#!/usr/bin/env python3
"""Read-only report of what is left to clean up on the media host after an apply.

    ssh media-read-only python3 - < scripts/media/cleanup-report.py

Sections: the last apply, waiting decisions, disk, removed/, Navidrome's missing files (each
traced to a quarantine, a deletion or nothing), audio files Navidrome cannot see (no extension),
byte-identical copies in music/, extra cover files, empty folders. It writes nothing.
"""
import glob
import hashlib
import json
import os
import shutil
import sqlite3

LIB = os.environ.get("LIB", "/mnt/data")
MUSIC = os.path.join(LIB, "music")
REVIEW = os.path.join(LIB, "state/review")
AUDIO = (".opus", ".m4a", ".mp3", ".flac", ".ogg", ".wav")
OGG = b"OggS"


def ro(path):
    return sqlite3.connect("file:%s?mode=ro" % path, uri=True, timeout=30)


def section(title):
    print("\n== %s" % title)


def md5(path):
    h = hashlib.md5()
    with open(path, "rb") as f:
        for block in iter(lambda: f.read(1 << 20), b""):
            h.update(block)
    return h.hexdigest()


def last_apply():
    section("last apply")
    logs = sorted(glob.glob(REVIEW + "/applied/*.jsonl"))
    if not logs:
        print("none")
        return
    results = [json.loads(line)["result"] for line in open(logs[-1], encoding="utf-8") if line.strip()]
    bad = [r for r in results if not r.startswith("applied")]
    print("%s: %d decision(s), %d not applied" % (os.path.basename(logs[-1]), len(results), len(bad)))
    for r in bad:
        print("  " + r)
    pending = os.path.join(REVIEW, "decisions.jsonl")
    n = sum(1 for line in open(pending, encoding="utf-8") if line.strip()) if os.path.exists(pending) else 0
    print("waiting for the next apply: %d decision(s)" % n)


def quarantined():
    """{library-relative path: apply stamp} for every file an apply moved aside."""
    out = {}
    for log in glob.glob(REVIEW + "/apply-log/*.jsonl"):
        stamp = os.path.basename(log)[:-6]
        for line in open(log, encoding="utf-8"):
            try:
                e = json.loads(line)
            except ValueError:
                continue
            if e.get("kind") in ("quarantine", "replace") and e.get("phase") == "before" and e.get("path"):
                out[e["path"][len("/music/"):]] = stamp
    return out


def missing_files():
    section("Navidrome missing files (clear them in Navidrome: Settings, Missing files)")
    nd = ro(os.path.join(LIB, "navidrome-data/navidrome.db"))
    rows = nd.execute("select path from media_file where missing = 1 order by path").fetchall()
    moved = quarantined()
    known = set()
    cps = sorted(glob.glob(LIB + "/beets/library.db-checkpoint-*.bak"))
    for cp in cps:
        for (p,) in ro(cp).execute("select path from items"):
            p = bytes(p).decode("utf-8", "surrogateescape")
            known.add(p[len("/music/"):] if p.startswith("/music/") else p)
    deleted = set()
    log = os.path.join(REVIEW, "deleted.log")
    if os.path.exists(log):
        with open(log, encoding="utf-8") as f:
            deleted = {line.rstrip("\n").split("\t", 1)[-1][len("/music/"):] for line in f}
    counts = {}
    for (path,) in rows:
        if path in deleted:
            why = "deleted with media-sync --delete"
        elif path in moved:
            why = "quarantined " + moved[path][:8]
        elif path in known:
            why = "deleted or refiled after a checkpoint"
        else:
            why = "UNTRACED: check it is not a file that should still be there"
        counts[why.split(" ")[0]] = counts.get(why.split(" ")[0], 0) + 1
        print("  %-38s %s" % (why[:38], path))
    print("%d missing: %s" % (len(rows), ", ".join("%s %d" % kv for kv in sorted(counts.items())) or "none"))


def music_files():
    no_ext, covers, by_size, empty = [], [], {}, []
    for dirpath, dirs, names in os.walk(MUSIC):
        dirs[:] = [d for d in dirs if d != ".stfolder"]
        if dirpath != MUSIC and not dirs and not names:
            empty.append(os.path.relpath(dirpath, MUSIC))
        for name in names:
            full = os.path.join(dirpath, name)
            rel = os.path.relpath(full, MUSIC)
            low = name.lower()
            if low.endswith(AUDIO):
                by_size.setdefault(os.path.getsize(full), []).append(rel)
            elif low.startswith("cover.") and low not in ("cover.jpg", "cover.png"):
                covers.append(rel)
            elif not low.endswith((".jpg", ".png", ".pdf", ".txt")):
                with open(full, "rb") as f:
                    if f.read(4) == OGG:
                        no_ext.append(rel)
    section("audio Navidrome cannot see (no extension)")
    for rel in no_ext:
        twin = os.path.join(MUSIC, rel + ".ogg")
        if os.path.exists(twin) and md5(twin) == md5(os.path.join(MUSIC, rel)):
            print("  copy of %s.ogg, safe to delete: %s" % (os.path.basename(rel), rel))
        else:
            print("  only copy, rename to .opus and adopt: %s" % rel)
    print("%d file(s)" % len(no_ext))
    section("byte-identical audio copies")
    n = 0
    for paths in by_size.values():
        if len(paths) < 2:
            continue
        sums = {}
        for p in paths:
            sums.setdefault(md5(os.path.join(MUSIC, p)), []).append(p)
        for same in sums.values():
            if len(same) > 1:
                n += 1
                print("  " + " == ".join(sorted(same)))
    print("%d group(s)" % n)
    section("extra cover files (cover.N.*: fetchart kept the old one)")
    for rel in covers:
        print("  " + rel)
    print("%d file(s)" % len(covers))
    section("empty folders in music/")
    print("%d (the housekeeping cron removes them once deployed)" % len(empty))


def disk():
    section("disk")
    total, _used, free = shutil.disk_usage(LIB)
    # free is what the stack user may write (the ext4 root reserve excluded), as df counts it
    print("%.1f G free of %.1f G (%d%% used)%s" % (free / 1e9, total / 1e9, (total - free) * 100 // total,
                                                 "  BLOCKER: under 3 G" if free < 3e9 else ""))
    for d in sorted(glob.glob(LIB + "/removed/*")):
        size = sum(os.path.getsize(os.path.join(p, f)) for p, _, fs in os.walk(d) for f in fs)
        print("  removed/%s  %d MB" % (os.path.basename(d), size // 1000000))
    backups = glob.glob(LIB + "/beets/library.db-*")
    backups = [b for b in backups if not b.endswith(("-wal", "-shm", "-journal"))]
    print("  beets/library.db-* copies: %d, %d MB" % (len(backups), sum(map(os.path.getsize, backups)) // 1000000))


last_apply()
disk()
missing_files()
music_files()
