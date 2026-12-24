#!/usr/bin/env python3
"""Read-only worksheet for the files the nightly passes left in downloads/.

Three steps, each read-only on the media host:

    # 1. on the host: list downloads/ with tags and the library rows each file copies
    ssh media-read-only python3 - collect < scripts/media/downloads-worksheet.py > "$W/collect.json"
    # 2. on the workstation: MusicBrainz lookups (1 request/s, cached), worksheet + draft decisions
    python3 scripts/media/downloads-worksheet.py match "$W/collect.json" "$W"
    # 3. later, on the host: decision targets for library rows (for a pin after a MusicBrainz edit)
    ssh media-read-only python3 - targets 123 456 < scripts/media/downloads-worksheet.py

`match` writes worksheet.md and decisions.jsonl (one suggested decision per file, `note` starts
with the worksheet number). Nothing reaches the host until a person appends the decisions there.
"""
import concurrent.futures
import json
import os
import re
import sqlite3
import subprocess
import sys
import time
import types

LIB = os.environ.get("LIB", "/mnt/data")
HERE = os.path.dirname(os.path.abspath(sys.argv[0])) if sys.argv[0] not in ("-", "") else ""
# on the host the deployed copy, on the workstation the repo copy
for tools in (os.path.join(LIB, "beets/tools"), os.path.join(HERE, "../../roles/media/files/tools")):
    if os.path.isfile(os.path.join(tools, "media_common.py")):
        sys.path.insert(0, tools)
        break
import media_common as mc

VIDEO_IN_NAME = re.compile(r"\[([A-Za-z0-9_-]{11})\]\.[^.]+$")
MATCH_SECONDS = 5.0  # a YouTube rip carries a second or two of silence; more is another cut
PREFERRED_FORMATS = ("Digital Media", "CD")


def artist_key(name):
    return mc.key(re.sub(r"\s+-\s+Topic$", "", name or ""))


def same_artist(a, b):
    a, b = artist_key(a), artist_key(b)
    return bool(a and b) and (a == b or a in b or b in a)


# ------------------------------------------------------------------ host side

def probe(path):
    out = subprocess.run(["ffprobe", "-v", "quiet", "-print_format", "json", "-show_format", "-show_streams", path],
                         capture_output=True, text=True, check=False).stdout
    data = json.loads(out or "{}")
    fmt = data.get("format", {})
    tags = {}
    # Opus and Vorbis keep tags on the stream, the other containers on the format
    for source in [s.get("tags", {}) for s in data.get("streams", [])] + [fmt.get("tags", {})]:
        tags.update({k.lower(): v for k, v in source.items()})
    return {"length": round(float(fmt.get("duration") or 0), 1), "bitrate": int(fmt.get("bit_rate") or 0),
            # YouTube Topic tags can carry "&#324"-style escapes; the nightly --fix-text repairs them after the adopt
            **{k: mc.unescape_text(tags.get(k, "")) for k in ("title", "artist", "album")}}


def library_rows():
    con = sqlite3.connect("file:%s?mode=ro" % os.path.join(LIB, "beets/library.db"), uri=True, timeout=30)
    con.row_factory = sqlite3.Row
    rows = [dict(r) for r in con.execute(
        "select id, title, artist, albumartist, album, length, comments, mb_albumid from items")]
    con.close()
    return rows


def cmd_collect():
    root = os.path.join(LIB, "downloads")
    rows = library_rows()
    by_title, by_video = {}, {}
    for r in rows:
        by_title.setdefault(mc.key(r["title"]), []).append(r)
        v = mc.video_id(types.SimpleNamespace(comments=r["comments"]))
        if v:
            by_video.setdefault(v, []).append(r)
    audio, other, empty_dirs = [], [], 0
    for dirpath, dirs, names in os.walk(root):
        if dirpath != root and not dirs and not names:
            empty_dirs += 1
        for name in names:
            rel = os.path.relpath(os.path.join(dirpath, name), root)
            if name.startswith("."):
                continue
            (audio if name.lower().endswith(mc.AUDIO_EXTENSIONS) else other).append(rel)
    audio.sort()
    # ffprobe takes about 1.5 s per file on a Pi 3, mostly start-up: one per core
    with concurrent.futures.ThreadPoolExecutor(os.cpu_count() or 1) as pool:
        tags = list(pool.map(lambda rel: probe(os.path.join(root, rel)), audio))
    files = []
    for rel, probed in zip(audio, tags):
        f = {"path": mc.DOWNLOADS + rel, "size": os.path.getsize(os.path.join(root, rel)),
             "format": rel.rsplit(".", 1)[1], **probed}
        m = VIDEO_IN_NAME.search(rel)
        f["video"] = m.group(1) if m else None
        hits = [dict(why="same video", **row_info(r, f)) for r in by_video.get(f["video"], [])]
        for r in by_title.get(mc.key(f["title"]), []):
            gap = abs(f["length"] - (r["length"] or 0))
            if gap <= mc.PROBABLE_SECONDS and all(h["id"] != r["id"] for h in hits):
                hits.append(dict(why="copy" if gap <= mc.COPY_SECONDS else "other cut", **row_info(r, f)))
        f["library"] = hits
        files.append(f)
    for n, f in enumerate(files, 1):
        f["n"] = n
    json.dump({"made": time.strftime("%Y-%m-%dT%H:%M:%S%z"), "files": files, "other_files": other,
               "empty_dirs": empty_dirs}, sys.stdout, ensure_ascii=False, indent=1)
    print()


def row_info(r, f):
    return {"id": r["id"], "artist": r["artist"], "title": r["title"], "album": r["album"],
            "length": round(r["length"] or 0, 1), "release": r["mb_albumid"] or "",
            "same_artist": same_artist(f["artist"], r["artist"]) or same_artist(f["artist"], r["albumartist"])}


def cmd_targets(ids):
    con = sqlite3.connect("file:%s?mode=ro" % os.path.join(LIB, "beets/library.db"), uri=True, timeout=30)
    for i in ids:
        r = con.execute("select path, artist, title from items where id = ?", (int(i),)).fetchone()
        if r is None:
            print("# row %s: no such row" % i)
            continue
        rel = bytes(r[0]).decode("utf-8", "surrogateescape")
        path = rel if rel.startswith("/") else "/music/" + rel
        host = os.path.join(LIB, "music", path[len("/music/"):])
        print("# %s - %s" % (r[1], r[2]))
        print(json.dumps({"id": int(i), "path": path, "size": os.path.getsize(host)}, ensure_ascii=False))


# ------------------------------------------------------------ workstation side

def twins_among(files):
    """{file n: kept file n} for downloads that are the same title and length as a better one."""
    out = {}
    groups = {}
    for f in files:
        groups.setdefault((mc.key(f["title"]), artist_key(f["artist"])), []).append(f)
    for group in groups.values():
        group.sort(key=lambda f: (-mc.FORMAT_RANK.get(f["format"].upper(), 0), -f["bitrate"], len(f["path"])))
        for f in group[1:]:
            if mc.key(f["title"]) and abs(f["length"] - group[0]["length"]) <= mc.COPY_SECONDS:
                out[f["n"]] = group[0]["n"]
    return out


def release_rank(rel, album):
    group = rel.get("release-group", {})
    formats = [m.get("format") or "" for m in rel.get("media", [])]
    fmt = min((PREFERRED_FORMATS.index(x) for x in formats if x in PREFERRED_FORMATS), default=len(PREFERRED_FORMATS))
    return (mc.key(rel.get("title")) != mc.key(album),
            bool(group.get("secondary-types")) and mc.key(rel.get("title")) != mc.key(album),
            fmt, rel.get("date") or "9999")


def candidates(mb, f):
    """Official releases holding a recording with the file's title and artist, best first."""
    artists = [f["artist"]] + ([f["artist"].split(", ")[0]] if ", " in f["artist"] else [])
    found = []
    for artist in artists:
        query = 'recording:"%s" AND artist:"%s"' % (mc.lucene(f["title"]), mc.lucene(re.sub(r"\s+-\s+Topic$", "",
                                                                                            artist)))
        recs = (mb.get("recording", query=query, limit=10) or {}).get("recordings", [])
        for rec in recs:
            if not any(same_artist(c.get("name"), artist) for c in rec.get("artist-credit", [])):
                continue
            for rel in rec.get("releases", []):
                if rel.get("status") != "Official":
                    continue
                for medium in rel.get("media", []):
                    for t in medium.get("track", []):
                        gap = abs(f["length"] - (t.get("length") or rec.get("length") or 0) / 1000)
                        if mc.same_title(f["title"], t.get("title")) and gap <= MATCH_SECONDS:
                            found.append({"release": rel["id"], "title": rel.get("title", ""),
                                          "date": rel.get("date", ""), "country": rel.get("country", ""),
                                          "type": "+".join([rel.get("release-group", {}).get("primary-type") or "?"]
                                                           + rel.get("release-group", {}).get("secondary-types", [])),
                                          "offset": round(gap, 1), "_rank": release_rank(rel, f["album"])})
        if found:
            break
    seen, out = set(), []
    for c in sorted(found, key=lambda c: (c["_rank"], c["offset"])):
        if c["release"] not in seen:
            seen.add(c["release"])
            out.append({k: v for k, v in c.items() if k != "_rank"})
    return out[:3]


def cmd_match(collect_path, out_dir):
    with open(collect_path, encoding="utf-8") as fh:
        data = json.load(fh)
    files = data["files"]
    cache = os.path.expanduser(os.environ.get("MB_CACHE", "~/.cache/media-worksheet/mb"))
    # MusicBrainz sheds load with 503s; more retries than the role uses, the cache makes reruns cheap
    mb = mc.MusicBrainz(os.environ.get("MB_URL", "https://musicbrainz.org"), cache, tries=5)
    twins = twins_among(files)
    sections = {"quarantine": [], "release": [], "as-is": [], "check": [], "failed": []}
    decisions = []
    missing = {}
    failures = 0
    for f in files:
        target = [{"id": None, "path": f["path"], "size": f["size"]}]
        head = "#%d  %s - %s  %d:%02d %s %dk  [%s]" % (
            f["n"], f["artist"] or "?", f["title"] or "?", f["length"] // 60, f["length"] % 60, f["format"],
            f["bitrate"] // 1000, os.path.basename(f["path"]))
        copies = [h for h in f["library"] if h["why"] in ("same video", "copy") and h["same_artist"]]
        cuts = [h for h in f["library"] if h not in copies]
        if copies:
            h = copies[0]
            why = "%s of row %d (%s - %s, %s, %s)" % (h["why"], h["id"], h["artist"], h["title"], h["album"],
                                                      "release" if h["release"] else "bare")
            sections["quarantine"].append("%s\n    -> quarantine: %s" % (head, why))
            decisions.append({"action": "quarantine", "targets": target, "note": "#%d %s" % (f["n"], why)})
            continue
        if f["n"] in twins:
            why = "same title and length as download #%d, which is kept" % twins[f["n"]]
            sections["quarantine"].append("%s\n    -> quarantine: %s" % (head, why))
            decisions.append({"action": "quarantine", "targets": target, "note": "#%d %s" % (f["n"], why)})
            continue
        found = []
        if f["title"] and not mc.EDIT.search(f["title"]):
            # a failed lookup is no evidence of "no release": the file gets no decision until a rerun
            if failures >= 5:
                sections["failed"].append("%s\n    -> not looked up (MusicBrainz kept failing)" % head)
                continue
            try:
                found = candidates(mb, f)
                failures = 0
            except OSError as err:
                failures += 1
                sections["failed"].append("%s\n    -> lookup failed: %s" % (head, err))
                continue
        lines = ["    release %s  %s (%s %s %s) offset %ss" % (c["release"], c["title"], c["type"], c["date"],
                                                                c["country"], c["offset"]) for c in found]
        lines += ["    library row %d (%s): %s - %s %ss, %s" % (h["id"], h["why"], h["artist"], h["title"],
                                                                h["length"], h["album"]) for h in cuts]
        if cuts:
            sections["check"].append("\n".join([head, "    -> check: a library row shares the title"] + lines))
            decisions.append({"action": "adopt", "targets": target, "note": "#%d CHECK as it is" % f["n"]})
        elif found:
            sections["release"].append("\n".join([head, "    -> adopt with release 1"] + lines))
            decisions.append({"action": "adopt", "targets": target, "release": found[0]["release"],
                              "note": "#%d -> %s %s" % (f["n"], found[0]["title"], found[0]["date"])})
        else:
            edit = " (an edit: never pinned to the original)" if mc.EDIT.search(f["title"]) else ""
            sections["as-is"].append("%s\n    -> adopt as it is%s" % (head, edit))
            decisions.append({"action": "adopt", "targets": target, "note": "#%d as it is" % f["n"]})
            if f["album"] and not edit and mc.key(f["album"]) != mc.key(f["title"]):
                missing.setdefault((artist_key(f["artist"]), f["album"]), []).append(f["n"])
    os.makedirs(out_dir, exist_ok=True)
    stamp = time.strftime("%Y-%m-%dT%H:%M:%S%z")
    with open(os.path.join(out_dir, "decisions.jsonl"), "w", encoding="utf-8") as fh:
        for d in decisions:
            d = {"v": 1, "ts": stamp, **d}
            assert mc.malformed(d) is None, (mc.malformed(d), d)
            fh.write(json.dumps(d, ensure_ascii=False) + "\n")
    with open(os.path.join(out_dir, "worksheet.md"), "w", encoding="utf-8") as fh:
        fh.write("# downloads worksheet (%s, collected %s)\n\n" % (stamp, data["made"]))
        fh.write("%d audio file(s), %d other file(s), %d empty folder(s)\n" % (
            len(files), len(data["other_files"]), data["empty_dirs"]))
        for name, title in (("failed", "Lookup failed: no decision, run match again later"),
                            ("quarantine", "Quarantine: copies"), ("release", "Adopt with a MusicBrainz release"),
                            ("check", "Check: a library row shares the title"), ("as-is", "Adopt as it is")):
            fh.write("\n## %s (%d)\n\n```text\n%s\n```\n" % (title, len(sections[name]),
                                                            "\n".join(sections[name]) or "(none)"))
        fh.write("\n## Albums MusicBrainz may lack (%d)\n\n" % len(missing))
        for (artist, album), ns in sorted(missing.items(), key=lambda kv: -len(kv[1])):
            fh.write("- %s / %s: %s\n" % (artist, album, " ".join("#%d" % n for n in ns)))
        if data["other_files"]:
            fh.write("\n## Not audio\n\n" + "".join("- %s\n" % p for p in data["other_files"]))
    print("%d file(s): %s; %d MusicBrainz request(s), %d cached; wrote %s/worksheet.md and decisions.jsonl" % (
        len(files), ", ".join("%s %d" % (k, len(v)) for k, v in sections.items()), mb.requests, mb.cached, out_dir))


def main(argv):
    if argv[:1] == ["collect"]:
        return cmd_collect()
    if argv[:1] == ["targets"] and len(argv) > 1:
        return cmd_targets(argv[1:])
    if argv[:1] == ["match"] and len(argv) == 3:
        return cmd_match(argv[1], argv[2])
    sys.exit(__doc__)


if __name__ == "__main__":
    main(sys.argv[1:])
