#!/usr/bin/env python3
"""Checks for downloads-worksheet.py's matching rules - no network, no host.

    python3 -I scripts/media/test_downloads_worksheet.py
"""
import importlib.util
import json
import os
import pathlib
import sys
import tempfile

HERE = pathlib.Path(__file__).resolve().parent
sys.argv[0] = str(HERE / "downloads-worksheet.py")  # the script finds the repo's media_common from argv[0]
spec = importlib.util.spec_from_file_location("worksheet", sys.argv[0])
ws = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ws)

failed = ran = 0


def check(name, got, want):
    global failed, ran
    ran += 1
    if got != want:
        failed += 1
        print("FAIL %s: got %r, want %r" % (name, got, want))


def release(rid, title, track, length_ms, primary="Album", secondary=(), fmt="Digital Media", date="2020"):
    return {"id": rid, "title": title, "status": "Official", "date": date, "country": "XW",
            "release-group": {"primary-type": primary, "secondary-types": list(secondary)},
            "media": [{"format": fmt, "track": [{"id": "t", "title": track, "length": length_ms}]}]}


class FakeMB:
    def __init__(self, recordings):
        self.recordings = recordings
        self.queries = []

    def get(self, path, **params):
        self.queries.append(params["query"])
        return {"recordings": self.recordings}


def rec(artist, releases):
    return {"artist-credit": [{"name": artist}], "length": None, "releases": releases}


f = {"title": "Takeaway", "artist": "The Chainsmokers, ILLENIUM", "album": "World War Joy", "length": 210.0}

# the album named in the file's album tag beats an earlier compilation and the single
mb = FakeMB([rec("The Chainsmokers", [
    release("comp", "Now 99", "Takeaway", 210000, secondary=["Compilation"], date="2019"),
    release("single", "Takeaway", "Takeaway", 209000, primary="Single", date="2019"),
    release("album", "World War Joy", "Takeaway", 211000, date="2019-12")])])
check("album tag first", [c["release"] for c in ws.candidates(mb, f)], ["album", "single", "comp"])
# the first-artist retry is sent only when the full credit finds nothing
check("one query when the full artist hits", len(mb.queries), 1)

# another artist, a different title, a length more than 5 s off and a bootleg are no candidates
far = release("far", "World War Joy", "Takeaway", 216000)
other = release("other", "World War Joy", "Takeaway (Remix)", 210000)
boot = dict(release("boot", "World War Joy", "Takeaway", 210000), status="Bootleg")
check("rejects", ws.candidates(FakeMB([rec("The Chainsmokers", [far, other, boot]),
                                       rec("Someone Else", [release("se", "W", "Takeaway", 210000)])]), f), [])

# same title, artist and length: the FLAC is kept, the Opus twin goes; a 3 s longer cut stays
files = [{"n": 1, "title": "Agnus", "artist": "Les Padres", "length": 100.0, "format": "opus", "bitrate": 128000,
          "path": "/downloads/a.opus", "album": "Agnus"},
         {"n": 2, "title": "Agnus", "artist": "Les Padres", "length": 100.5, "format": "flac", "bitrate": 900000,
          "path": "/downloads/a.flac"},
         {"n": 3, "title": "Agnus", "artist": "Les Padres", "length": 103.0, "format": "opus", "bitrate": 128000,
          "path": "/downloads/b.opus"},
         {"n": 4, "title": "Agnus", "artist": "Someone", "length": 100.0, "format": "opus", "bitrate": 128000,
          "path": "/downloads/c.opus", "album": "Agnus"}]
check("twins", ws.twins_among(files), {1: 2})

# end to end on a two-file collect: every decision line passes the apply's shape check
with tempfile.TemporaryDirectory() as tmp:
    os.environ["MB_CACHE"] = tmp  # the edit and the copy need no lookup, so this stays empty
    collect = {"made": "now", "other_files": [], "empty_dirs": 0, "files": [
        dict(files[0], size=10, video="aaaaaaaaaaa", library=[
            {"why": "same video", "id": 7, "artist": "Les Padres", "title": "Agnus", "album": "A", "length": 100.0,
             "release": "", "same_artist": True}]),
        dict(files[3], n=2, size=11, video=None, library=[], title="Agnus (slowed)")]}
    path = pathlib.Path(tmp, "collect.json")
    path.write_text(json.dumps(collect))
    ws.cmd_match(str(path), tmp)
    lines = [json.loads(x) for x in pathlib.Path(tmp, "decisions.jsonl").read_text().splitlines()]
    check("decisions", [(d["action"], d.get("release")) for d in lines], [("quarantine", None), ("adopt", None)])
    check("shape", [ws.mc.malformed(d) for d in lines], [None, None])

print("downloads-worksheet: %d failed of %d" % (failed, ran))
sys.exit(1 if failed else 0)
