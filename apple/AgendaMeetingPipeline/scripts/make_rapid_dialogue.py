#!/usr/bin/env python3
"""Synthesize a fast back-and-forth between two people, for testing who-
said-what on short turns (score with score_rapid_dialogue.py).

Real in-person meetings have many turns under three seconds: a one-word
answer, "right" while the other person pauses, a quick question and its
answer. The diarizer tends to fold those into the neighbouring speaker's
segment. This dialogue is mostly such turns, with a few longer ones around
them, and short gaps (0.1-0.4 s) between speakers, as heard by one device
on the table: A (the owner) at full level, B at --far.

Writes, into OUTDIR:
  dialogue.wav   16 kHz mono conversation
  truth.json     [{"speaker": "A"|"B", "start": s, "end": s, "text": ...}]
  enroll_A.wav   a separate clip of voice A only (the owner's profile)

Usage: make_rapid_dialogue.py OUTDIR [--voice-a NAME] [--voice-b NAME]
                              [--far 0.6] [--noise 0.004] [--seed 5]
With the default voices the diarizer separates the two speakers well
overall, so the errors left are the short turns. Closer voices (say
--voice-b Daniel or "Rocko (English (US))") also exercise the re-split with
the owner's voice profile. Synthetic speech is far cleaner than a real
room: treat scores as a regression check.
"""
import argparse
import json
import random
import sys
import tempfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
import make_test_dialogue as base  # noqa: E402

RATE = base.RATE

LINES = [
    ("A", "So the first thing I wanted to check is whether the response rate went up after we changed the invitation."),
    ("B", "It did."),
    ("A", "By how much?"),
    ("B", "By almost tenfold."),
    ("A", "Wow. That is much more than I expected, honestly, given how small the change was."),
    ("B", "Right."),
    ("A", "And the people who answered, do they look like the ones from the first wave, or is it a different crowd?"),
    ("B", "Mostly the same. A bit younger."),
    ("A", "Okay, good."),
    ("B", "Did you ever hear back from the team in Chicago?"),
    ("A", "Not yet."),
    ("B", "Where are they now?"),
    ("A", "Still cleaning the panel, I think. They said next week."),
    ("B", "Makes sense."),
    ("A", "The other piece is the codebook. I started writing a short guide for the coders, with examples for each category."),
    ("B", "Is it long?"),
    ("A", "About four pages."),
    ("B", "That's fine."),
    ("A", "I also wrote a little script that just makes the tables for us, so nobody has to copy numbers by hand anymore."),
    ("B", "Oh, nice."),
    ("A", "It reads the results folder and writes everything into the appendix."),
    ("B", "Can I use it too?"),
    ("A", "Sure."),
    ("B", "Great, thanks."),
    ("A", "Now, the budget. We have enough for one more wave, but not two."),
    ("B", "Really?"),
    ("A", "Yes."),
    ("B", "Then let's pick the bigger sample."),
    ("A", "Agreed. One wave, bigger sample."),
    ("B", "When does it go out?"),
    ("A", "In March."),
    ("B", "Okay."),
    ("A", "And I'd like to have the draft done before then, so the reviewers see the new results with the old ones."),
    ("B", "That's ambitious."),
    ("A", "A little, yes."),
    ("B", "I can take the methods section."),
    ("A", "Perfect. I'll do the introduction and the discussion."),
    ("B", "Deal."),
    ("A", "Anything else on your list?"),
    ("B", "No, that's it."),
    ("A", "Thanks, this was quick."),
]


def main():
    p = argparse.ArgumentParser()
    p.add_argument("outdir")
    p.add_argument("--voice-a", default="Reed (English (US))")
    p.add_argument("--voice-b", default="Samantha")
    p.add_argument("--far", type=float, default=0.6)
    p.add_argument("--noise", type=float, default=0.004)
    p.add_argument("--seed", type=int, default=5)
    a = p.parse_args()
    out = Path(a.outdir)
    out.mkdir(parents=True, exist_ok=True)
    rng = random.Random(a.seed)
    voices = {"A": a.voice_a, "B": a.voice_b}
    level = {"A": 1.0, "B": a.far}
    with tempfile.TemporaryDirectory() as tmp:
        track = []
        truth = []
        for who, text in LINES:
            clip = base.synth(text, voices[who], tmp)
            # Trim the synthesizer's leading and trailing silence so the
            # gaps below are the real gaps between voices.
            loud = [i for i, s in enumerate(clip) if abs(s) > 300]
            if loud:
                clip = clip[max(0, loud[0] - 400): loud[-1] + 400]
            gap = int(RATE * rng.uniform(0.1, 0.4))
            start = len(track) + gap if track else int(RATE * 0.5)
            end = start + len(clip)
            track.extend([0] * (end - len(track)))
            for j, s in enumerate(clip):
                track[start + j] += s * level[who]
            truth.append({"speaker": who, "start": start / RATE, "end": end / RATE, "text": text})
        track.extend([0] * RATE)
        base.write(out / "dialogue.wav", track, a.noise, rng)
        base.write(out / "enroll_A.wav", base.synth(base.ENROLL, voices["A"], tmp) + [0] * RATE, a.noise, rng)
    (out / "truth.json").write_text(json.dumps(truth, indent=1))
    short = sum(1 for t in truth if t["end"] - t["start"] < 3)
    print(f"wrote {out}/dialogue.wav ({len(track) / RATE:.0f} s, {len(truth)} turns, {short} under 3 s)")


if __name__ == "__main__":
    main()
