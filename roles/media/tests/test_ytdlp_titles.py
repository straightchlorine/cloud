#!/usr/bin/env python3
"""The title rules of yt-dlp.conf, run the way yt-dlp runs them (re.sub, in file order) - no network.

    python3 -I roles/media/tests/test_ytdlp_titles.py

engine-test.sh runs this too. Exits non-zero and names each failing case.
"""
import pathlib
import re
import shlex
import sys

CONF = pathlib.Path(__file__).resolve().parents[1] / "templates" / "yt-dlp.conf.j2"
RULES = []
for line in CONF.read_text(encoding="utf-8").splitlines():
    if line.startswith("--replace-in-metadata "):
        fields, pattern, repl = shlex.split(line)[1:]
        RULES.append((fields.split(","), re.compile(pattern), repl))


def title(text):
    for fields, pattern, repl in RULES:
        if "title" in fields:
            text = pattern.sub(repl, text)
    return text


CASES = [
    # noise goes
    ("Chemical (Official Audio)", "Chemical"),
    ("Ride [Official Video] [HD]", "Ride"),
    ("Song (Lyrics)", "Song"),
    ("Song 【MV】", "Song"),
    ("Song (Official Music Video)", "Song"),
    # a version survives, its noise words do not
    ("Chemical (Official Instrumental)", "Chemical (Instrumental)"),
    ("Heathens (Official Live Video)", "Heathens (Live)"),
    ("Song (Official Remix Video)", "Song (Remix)"),
    ("Song (Acoustic Version) (Official Audio)", "Song (Acoustic Version)"),
    ("Song (Slowed + Reverb) [Official Audio]", "Song (Slowed + Reverb)"),
    ("Song (Live Video)", "Song (Live)"),
    # nothing to strip
    ("Chemical (Instrumental)", "Chemical (Instrumental)"),
    ("Videotape", "Videotape"),
    ("Audio (feat. X)", "Audio (feat. X)"),
]

failed = 0
for given, want in CASES:
    got = title(given)
    if got != want:
        failed += 1
        print("FAIL %r: got %r, want %r" % (given, got, want))
print("yt-dlp titles: %d failed of %d" % (failed, len(CASES)))
sys.exit(1 if failed else 0)
