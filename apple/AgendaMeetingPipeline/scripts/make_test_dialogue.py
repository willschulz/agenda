#!/usr/bin/env python3
"""Synthesize a two-person test meeting with macOS `say` for meeting-harness.

Writes, into OUTDIR:
  dialogue.wav   16 kHz mono conversation (alternating voices, light noise)
  truth.json     [{"speaker": "A"|"B", "start": s, "end": s}, ...]
  enroll_A.wav   a separate ~25 s clip of voice A only (the "owner")

Usage: make_test_dialogue.py OUTDIR [--voice-a NAME] [--voice-b NAME]
                             [--noise 0.004] [--overlap]
Voices must be installed macOS voices (`say -v '?'`). Synthetic voices are
far cleaner than a real room, so treat results as a smoke test, not a
benchmark: test with real recordings before trusting accuracy numbers.
"""
import argparse
import json
import random
import struct
import subprocess
import tempfile
import wave
from pathlib import Path

RATE = 16000

LINES = [
    ("A", "Thanks for making time today. I wanted to go through the survey results and decide what goes into the draft."),
    ("B", "Sure. I looked at the numbers last night, and the main effect holds up, but the subgroup estimates are noisy."),
    ("A", "That matches what I saw. How noisy are we talking?"),
    ("B", "The confidence intervals for the smaller groups cross zero, so I would not lead with them."),
    ("A", "Okay. Then let's keep the subgroups in the appendix and make the main figure about the overall effect."),
    ("B", "Agreed. I can redo the figure this week with the new colors."),
    ("A", "Great. The other thing is the timeline. The deadline moved up to the fifteenth."),
    ("B", "Hmm, that is tight. Can we cut the robustness section down to two checks?"),
    ("A", "I think so. Keep the placebo test and the alternative coding, and drop the rest for now."),
    ("B", "Fine by me. Should I also email the coauthors about the change?"),
    ("A", "Yes, please. And copy me so I can follow up on the budget question."),
    ("B", "Will do. Anything else before we wrap up?"),
    ("A", "No, that's it. Thanks, this was really helpful."),
]

ENROLL = (
    "When the sunlight strikes raindrops in the air, they act as a prism and form a rainbow. "
    "The rainbow is a division of white light into many beautiful colors. "
    "These take the shape of a long round arch, with its path high above, and its two ends apparently beyond the horizon. "
    "There is, according to legend, a boiling pot of gold at one end."
)


def synth(text, voice, tmp):
    aiff = Path(tmp) / "x.aiff"
    out = Path(tmp) / "x.wav"
    subprocess.run(["say", "-v", voice, "-o", str(aiff), text], check=True)
    subprocess.run(
        ["afconvert", "-f", "WAVE", "-d", f"LEI16@{RATE}", "-c", "1", str(aiff), str(out)],
        check=True,
    )
    with wave.open(str(out)) as w:
        frames = w.readframes(w.getnframes())
    return list(struct.unpack(f"<{len(frames) // 2}h", frames))


def write(path, samples, noise, rng):
    with wave.open(str(path), "w") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(RATE)
        out = bytearray()
        for s in samples:
            v = s + rng.gauss(0, noise * 32767)
            out += struct.pack("<h", max(-32768, min(32767, int(v))))
        w.writeframes(bytes(out))


def main():
    p = argparse.ArgumentParser()
    p.add_argument("outdir")
    p.add_argument("--voice-a", default="Reed (English (US))")
    p.add_argument("--voice-b", default="Samantha")
    p.add_argument("--noise", type=float, default=0.004)
    p.add_argument("--overlap", action="store_true", help="start some replies 0.3 s early")
    a = p.parse_args()
    out = Path(a.outdir)
    out.mkdir(parents=True, exist_ok=True)
    rng = random.Random(7)
    voices = {"A": a.voice_a, "B": a.voice_b}
    with tempfile.TemporaryDirectory() as tmp:
        track = []
        truth = []
        for i, (who, text) in enumerate(LINES):
            clip = synth(text, voices[who], tmp)
            gap = int(RATE * rng.uniform(0.4, 1.1))
            if a.overlap and i % 4 == 3 and track:
                gap = -int(RATE * 0.3)
            start = max(0, len(track) + gap)
            end = start + len(clip)
            if end > len(track):
                track.extend([0] * (end - len(track)))
            for j, s in enumerate(clip):
                track[start + j] += s
            truth.append({"speaker": who, "start": start / RATE, "end": end / RATE})
        track.extend([0] * RATE)
        write(out / "dialogue.wav", track, a.noise, rng)
        (out / "truth.json").write_text(json.dumps(truth, indent=1))
        write(out / "enroll_A.wav", synth(ENROLL, voices["A"], tmp) + [0] * RATE, a.noise, rng)
    print(f"wrote {out}/dialogue.wav ({len(track) / RATE:.0f} s), truth.json, enroll_A.wav")


if __name__ == "__main__":
    main()
