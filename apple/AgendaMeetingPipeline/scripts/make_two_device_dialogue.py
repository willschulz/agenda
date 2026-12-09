#!/usr/bin/env python3
"""Synthesize one meeting as heard by two devices, for testing how Agenda
combines recordings (`agenda-meeting-helper combine`; score the result
with score_two_device.py).

The dialogue is make_test_dialogue.py's. Each speaker gets their own track,
then two "devices" mix them as a room would:

  phone.wav  near speaker A: A at full level, B at --far (default 0.3),
             with a loud noise burst over one of B's lines
  mac.wav    near speaker B: B at full level, A at --far; it starts
             --offset seconds (default 2.37) after the phone and stops
             --cut seconds (default 6) before the end

Also writes truth.json (speaker segments on the phone's timeline),
devices.json (the true offset) and enroll_A.wav (voice A only).

Usage: make_two_device_dialogue.py OUTDIR [--offset 2.37] [--far 0.3]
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


def main():
    p = argparse.ArgumentParser()
    p.add_argument("outdir")
    p.add_argument("--voice-a", default="Reed (English (US))")
    p.add_argument("--voice-b", default="Samantha")
    p.add_argument("--noise", type=float, default=0.004)
    p.add_argument("--far", type=float, default=0.3)
    p.add_argument("--offset", type=float, default=2.37)
    p.add_argument("--cut", type=float, default=6.0)
    p.add_argument("--burst-line", type=int, default=7, help="index of the B line drowned out on the phone")
    a = p.parse_args()
    out = Path(a.outdir)
    out.mkdir(parents=True, exist_ok=True)
    rng = random.Random(11)
    voices = {"A": a.voice_a, "B": a.voice_b}
    with tempfile.TemporaryDirectory() as tmp:
        tracks = {"A": [], "B": []}
        truth = []
        length = 0
        burst = None
        for i, (who, text) in enumerate(base.LINES):
            clip = base.synth(text, voices[who], tmp)
            start = length + int(RATE * rng.uniform(0.4, 1.1))
            end = start + len(clip)
            for track in tracks.values():
                track.extend([0] * (end - len(track)))
            for j, s in enumerate(clip):
                tracks[who][start + j] += s
            truth.append({"speaker": who, "start": start / RATE, "end": end / RATE, "text": text})
            if i == a.burst_line:
                burst = (start, end)
            length = end
        length += RATE
        for track in tracks.values():
            track.extend([0] * (length - len(track)))

        phone = [tracks["A"][i] + a.far * tracks["B"][i] for i in range(length)]
        if burst:
            # A door, a cough, a cup on the table: loud enough that the
            # phone can't make out what B said.
            for i in range(*burst):
                phone[i] += rng.gauss(0, 0.35 * 32767)
        mac_full = [a.far * tracks["A"][i] + tracks["B"][i] for i in range(length)]
        first = int(a.offset * RATE)
        last = length - int(a.cut * RATE)
        mac = mac_full[first:last]

        base.write(out / "phone.wav", phone, a.noise, rng)
        base.write(out / "mac.wav", mac, a.noise, rng)
        base.write(out / "enroll_A.wav", base.synth(base.ENROLL, voices["A"], tmp) + [0] * RATE, a.noise, rng)
    (out / "truth.json").write_text(json.dumps(truth, indent=1))
    (out / "devices.json").write_text(json.dumps({
        "offset_seconds": a.offset,
        "note": "mac.wav starts offset_seconds after phone.wav; truth times are on the phone's timeline",
        "burst_line": a.burst_line,
    }, indent=1))
    print(f"wrote {out}: phone.wav ({length / RATE:.0f} s), mac.wav ({len(mac) / RATE:.0f} s), truth.json")


if __name__ == "__main__":
    main()
