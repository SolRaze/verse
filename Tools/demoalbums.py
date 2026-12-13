#!/usr/bin/env python3
# Writes the demo albums bundled with the app (Settings > Library > Add Demo Albums).
# Standard library only. Run from the repo root:
#
#   python3 Tools/demoalbums.py DemoAlbums
#
# Everything is generated here: tones for audio, shapes for covers, lyrics written for this
# script. 6 kHz 8-bit mono WAV keeps six 12 s tracks near 430 kB.
import json
import math
import os
import struct
import sys
import zlib

RATE = 6000
SECONDS = 12
ARTIST = "Verse Demo"
# Every field the online passes could fill is frozen, so a lookup never renames a demo track.
FROZEN = ["title", "artist", "album", "trackNumber", "artwork", "lyrics"]

NOTE = {n: 440 * 2 ** ((i - 9) / 12) for i, n in enumerate(
    ["C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"])}


def freq(name):
    """`A4`, `C#5` and the like."""
    return NOTE[name[:-1]] * 2 ** (int(name[-1]) - 4)


def render(melody, bass, beat, wave):
    """One track: `melody` and `bass` are note names per beat (None rests), looped to fill."""
    out = []
    for i in range(RATE * SECONDS):
        t = i / RATE
        step = int(t / beat)
        into = (t % beat) / beat
        env = min(1, into * 20) * (1 - into) ** 1.5      # fast attack, falling tail
        v = 0.0
        m = melody[step % len(melody)]
        if m:
            p = (t * freq(m)) % 1
            v += 0.45 * env * (math.sin(2 * math.pi * p) if wave == "sine"
                               else (1 if p < 0.5 else -1) * 0.6)
        b = bass[(step // 2) % len(bass)]
        if b:
            v += 0.3 * math.sin(2 * math.pi * t * freq(b)) * (1 - (t % (beat * 2)) / (beat * 2))
        if step % 2 == 0 and into < 0.02:                # a click on every other beat
            v += 0.25 * (1 - into / 0.02)
        fade = min(1, t / 0.3, (SECONDS - t) / 0.6)
        out.append(max(0, min(255, int(128 + 120 * v * fade))))
    return bytes(out)


def wav(samples):
    head = struct.pack("<4sI4s4sIHHIIHH4sI", b"RIFF", 36 + len(samples), b"WAVE", b"fmt ",
                       16, 1, 1, RATE, RATE, 1, 8, b"data", len(samples))
    return head + samples


def png(size, pixel):
    """Greyscale PNG; `pixel(x, y)` gives 0...255."""
    rows = b"".join(b"\0" + bytes(pixel(x, y) for x in range(size)) for y in range(size))

    def chunk(kind, data):
        return (struct.pack(">I", len(data)) + kind + data
                + struct.pack(">I", zlib.crc32(kind + data) & 0xFFFFFFFF))
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", size, size, 8, 0, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(rows, 9)) + chunk(b"IEND", b""))


def stamp(t):
    return f"{int(t // 60):02d}:{t % 60:05.2f}"


def lrc(lines, beat, words):
    """`lines` are (beat, text). With `words`, each word gets its own beat tag."""
    out = [f"[ar:{ARTIST}]"]
    for start, text in lines:
        t = start * beat
        if words:
            body = " ".join(f"<{stamp(t + i * beat)}>{w}" for i, w in enumerate(text.split()))
            out.append(f"[{stamp(t)}]{body}")
        else:
            out.append(f"[{stamp(t)}]{text}")
    out.append(f"[{stamp(SECONDS - 0.5)}]")
    return "\n".join(out) + "\n"


# Covers: plain shapes, one per album, no gradients.
def rings(x, y):
    d = math.hypot(x - 150, y - 150)
    return 235 if int(d / 18) % 2 == 0 and d < 130 else 20


def bars(x, y):
    return 230 if (x // 30) % 2 == 0 and y > 60 + (x // 30) * 15 else 25


def grid(x, y):
    return 225 if (x // 50 + y // 50) % 2 == 0 else 35


ALBUMS = [
    ("Test Pattern", rings, False, [
        ("Warm Up", 0.5, "sine", ["C5", "E5", "G5", "E5", "A5", "G5", "E5", None],
         ["C3", "A2", "F2", "G2"],
         [(0, "This is a test of the lyric view"), (6, "Each line arrives on its beat"),
          (12, "Nothing here was ever a song"), (18, "Just tones to check the timing")]),
        ("Line Check", 0.4, "square", ["A4", None, "C5", "D5", "E5", None, "D5", "C5"],
         ["A2", "F2", "C3", "G2"],
         [(0, "Line one sits at zero"), (8, "Line two comes after eight beats"),
          (16, "Line three follows close behind"), (24, "And line four closes it out")]),
    ]),
    ("Night Shapes", bars, False, [
        ("Slow Tide", 0.6, "sine", ["D5", None, "F5", "A5", None, "G5", "F5", None],
         ["D3", "A2", "A#2", "C3"],
         [(0, "A slow line for a slow tone"), (5, "The screen keeps up with the sound"),
          (10, "Scroll back and tap to seek"), (15, "Then let it run to the end")]),
        ("Night Bus", 0.45, "square", ["G4", "A#4", "C5", None, "D5", "C5", "A#4", None],
         ["G2", "D#2", "F2", "D2"],
         [(0, "Stops along a made up route"), (7, "Every name here is invented"),
          (14, "The cover is only shapes"), (21, "The ride ends where it started")]),
    ]),
    ("Word by Word", grid, True, [
        ("Count In", 0.5, "sine", ["C5", "D5", "E5", "F5", "G5", "F5", "E5", "D5"],
         ["C3", "G2", "A2", "F2"],
         [(0, "one two three four"), (6, "each word on a beat"),
          (12, "the dot moves with me"), (18, "and now we are done")]),
        ("Step Through", 0.4, "square", ["E5", "G5", "A5", "G5", "E5", "D5", "C5", None],
         ["A2", "E2", "F2", "G2"],
         [(0, "step by step we go"), (8, "word timing on show"),
          (16, "lines that light up slow"), (24, "that is all we know")]),
    ]),
]


def main(root):
    for album, cover, words, tracks in ALBUMS:
        folder = os.path.join(root, album)
        os.makedirs(folder, exist_ok=True)
        with open(os.path.join(folder, "cover.png"), "wb") as f:
            f.write(png(300, cover))
        for n, (title, beat, wave, melody, bass, lines) in enumerate(tracks, 1):
            base = os.path.join(folder, f"{ARTIST} - {title}")
            with open(base + ".wav", "wb") as f:
                f.write(wav(render(melody, bass, beat, wave)))
            with open(base + ".lrc", "w", encoding="utf-8") as f:
                f.write(lrc(lines, beat, words))
            with open(base + ".verse.json", "w", encoding="utf-8") as f:
                json.dump({"title": title, "artist": ARTIST, "album": album,
                           "trackNumber": n, "frozenFields": FROZEN}, f, indent=2)
                f.write("\n")


if __name__ == "__main__":
    main(sys.argv[1] if len(sys.argv) > 1 else "DemoAlbums")
