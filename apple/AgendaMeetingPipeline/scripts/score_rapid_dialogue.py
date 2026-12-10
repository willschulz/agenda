#!/usr/bin/env python3
"""Score a rapid-exchange test (make_rapid_dialogue.py) against the truth.

Expects OUTDIR/truth.json and a transcript from `agenda-meeting-helper
process` with the owner as speaker A (default OUTDIR/out.json). Each
recognized word is matched to the truth line it was said in (by text,
then time) and
counted right when its turn's speaker is the owner exactly when the line is
A's. Prints:

  words   share of words with the right speaker
  lines   share of truth lines whose words are all on the right speaker
  short   the same for lines under 3 s
  merged  short lines folded into the other speaker's turn (every word wrong)

Usage: score_rapid_dialogue.py OUTDIR [transcript.json] [--json]
"""
import difflib
import json
import re
import sys


def tokens(text):
    return re.findall(r"[a-z0-9']+", text.lower())


def score(truth, transcript):
    owners = {s["key"] for s in transcript["speakers"] if s.get("isOwner")}
    turns = sorted(transcript["turns"], key=lambda t: t["start"])
    words = sorted(transcript.get("words") or [], key=lambda w: w["start"])

    def speaker_at(word):
        for turn in turns:
            if turn["start"] - 0.001 <= word["start"] <= turn["end"] + 0.001:
                return turn["speakerKey"]
        return None

    def line_by_time(word):
        mid = (word["start"] + word["end"]) / 2
        return min(range(len(truth)), key=lambda i: 0 if truth[i]["start"] <= mid <= truth[i]["end"]
                   else min(abs(truth[i]["start"] - mid), abs(truth[i]["end"] - mid)))

    # Recognizer timings drift a few tenths of a second against the audio,
    # so words are matched to the truth by text first (a sequence
    # alignment), and by time only where the text doesn't match.
    words = [w for w in words if tokens(w["text"])]
    ref, ref_line = [], []
    for i, line in enumerate(truth):
        for token in tokens(line["text"]):
            ref.append(token)
            ref_line.append(i)
    hyp, hyp_word = [], []
    for j, word in enumerate(words):
        for token in tokens(word["text"]):
            hyp.append(token)
            hyp_word.append(j)
    line_of = {}
    matcher = difflib.SequenceMatcher(a=ref, b=hyp, autojunk=False)
    for block in matcher.get_matching_blocks():
        for k in range(block.size):
            line_of.setdefault(hyp_word[block.b + k], ref_line[block.a + k])

    per_line = [[0, 0] for _ in truth]  # right, total
    for j, word in enumerate(words):
        i = line_of.get(j, None)
        if i is None:
            i = line_by_time(word)
        key = speaker_at(word)
        right = key is not None and (key in owners) == (truth[i]["speaker"] == "A")
        per_line[i][0] += right
        per_line[i][1] += 1
    heard = [i for i in range(len(truth)) if per_line[i][1]]
    short = [i for i in heard if truth[i]["end"] - truth[i]["start"] < 3]
    total = sum(n for _, n in per_line)
    return {
        "words": sum(r for r, _ in per_line) / max(1, total),
        "lines": sum(per_line[i][0] == per_line[i][1] for i in heard) / max(1, len(heard)),
        "short": sum(per_line[i][0] == per_line[i][1] for i in short) / max(1, len(short)),
        "merged": sum(per_line[i][0] == 0 for i in short),
        "short_count": len(short),
        "wrong_lines": [truth[i]["text"] for i in heard if per_line[i][0] != per_line[i][1]],
    }


def main():
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    outdir = args[0]
    path = args[1] if len(args) > 1 else f"{outdir}/out.json"
    truth = json.load(open(f"{outdir}/truth.json"))
    data = json.load(open(path))
    result = score(truth, data.get("transcript", data))
    if "--json" in sys.argv:
        print(json.dumps(result))
        return
    print(f"words {result['words']:.3f}  lines {result['lines']:.3f}  "
          f"short {result['short']:.3f}  merged {result['merged']}/{result['short_count']}")
    for text in result["wrong_lines"]:
        print("  wrong:", text)


if __name__ == "__main__":
    main()
