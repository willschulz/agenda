#!/usr/bin/env python3
"""Score a meeting transcript against a reference WebVTT transcript.

The reference is a call platform's transcript (a .vtt with "Name: text"
cues or <v Name> tags). The transcript under test can be:

- a meeting JSON with timed words: the meeting folder's meeting.json, the
  helper's `process` output (MeetingCloudRecord.Payload, {"transcript":
  {...}}) or its artifacts file (words only). Speakers come from the turns
  (each word gets the turn its midpoint falls in);
- Agenda's transcript text, one turn per line as "[h:mm:ss] Name: text"
  (transcript.md, or a JSON object whose "transcript" is that text, such as
  GET /api/meetings/<id> or /api/meetings/<id>/original). Word times are
  spread evenly between a line's start and the next line's;
- plain text (no times, no speakers: word error rate only, no trimming).

What it does:
1. Normalizes both sides: case, punctuation, hyphens, apostrophes, digits
   to words ("58%" -> "fifty eight percent", "1st" -> "first"), filler
   words (um, uh, mm-hmm ...) dropped, a few spelling variants unified,
   and two words joined where the other side writes them as one ("data
   set" vs "dataset"; --keep-compounds turns this off).
2. Aligns the two word sequences (Levenshtein), estimates the clock offset
   (median of reference time minus test time over matched words, unless
   --offset is given), keeps only the time span both cover, and aligns
   again.
3. Prints word error rate (substitutions, deletions, insertions), WER per
   reference speaker, speaker agreement by word over aligned words (each
   test label mapped to the reference speaker it overlaps most), and the
   most frequent substitutions, deletions and insertions.

Usage:
  score_against_vtt.py REF.vtt HYP [--offset SEC] [--top N]
      [--bins MIN] [--alignment OUT.tsv] [--json OUT.json] [--keep-compounds]

--offset SEC means reference time = test time + SEC (for example, the
reference recording started SEC seconds before the test recording).
"""
from __future__ import annotations

import argparse
import collections
import json
import re
import statistics
import sys
from dataclasses import dataclass
from typing import Optional


@dataclass
class Word:
    text: str           # normalized token
    time: Optional[float]
    speaker: Optional[str]
    raw: str            # the original spelling, for listing misses


# ---------------------------------------------------------------------------
# Normalization
# ---------------------------------------------------------------------------

FILLERS = {
    "um", "umm", "uh", "uhh", "uhm", "erm", "er", "ah", "eh", "hm", "hmm",
    "hmmm", "mm", "mmm", "mhm", "mmhmm", "huh",
}
SPELLING = {
    "ok": "okay",
    "alright": "all right",
    "vs": "versus",
    "etc": "et cetera",
}

ONES = ["zero", "one", "two", "three", "four", "five", "six", "seven", "eight",
        "nine", "ten", "eleven", "twelve", "thirteen", "fourteen", "fifteen",
        "sixteen", "seventeen", "eighteen", "nineteen"]
TENS = ["", "", "twenty", "thirty", "forty", "fifty", "sixty", "seventy",
        "eighty", "ninety"]
ORDINAL_FIX = {"one": "first", "two": "second", "three": "third",
               "five": "fifth", "eight": "eighth", "nine": "ninth",
               "twelve": "twelfth"}


def number_words(n: int) -> str:
    if n < 20:
        return ONES[n]
    if n < 100:
        return TENS[n // 10] + ("" if n % 10 == 0 else " " + ONES[n % 10])
    if n < 1000:
        rest = n % 100
        return ONES[n // 100] + " hundred" + ("" if rest == 0 else " " + number_words(rest))
    for size, name in ((10**9, "billion"), (10**6, "million"), (1000, "thousand")):
        if n >= size:
            rest = n % size
            return number_words(n // size) + " " + name + ("" if rest == 0 else " " + number_words(rest))
    return str(n)


def year_words(n: int) -> str:
    hi, lo = divmod(n, 100)
    if lo == 0:
        return number_words(hi) + " hundred"
    if lo < 10:
        return number_words(hi) + " oh " + ONES[lo]
    return number_words(hi) + " " + number_words(lo)


def ordinal_words(n: int) -> str:
    words = number_words(n).split()
    last = words[-1]
    if last in ORDINAL_FIX:
        last = ORDINAL_FIX[last]
    elif last.endswith("y"):
        last = last[:-1] + "ieth"
    else:
        last = last + "th"
    return " ".join(words[:-1] + [last])


def spell_number(token: str) -> str:
    """Digits in one token -> words. Handles 12, 1,200, 3.5, 58%, 1st, 2026."""
    m = re.fullmatch(r"(\d+)(st|nd|rd|th)", token)
    if m:
        return ordinal_words(int(m.group(1)))
    m = re.fullmatch(r"(\d+)s", token)  # 1990s, 20s
    if m:
        words = spell_number(m.group(1)).split()
        last = words[-1]
        words[-1] = last[:-1] + "ies" if last.endswith("y") else last + "s"
        return " ".join(words)
    m = re.fullmatch(r"(\d+)\.(\d+)", token)
    if m:
        return spell_number(m.group(1)) + " point " + " ".join(ONES[int(d)] for d in m.group(2))
    if token.isdigit():
        n = int(token)
        if len(token) == 4 and 1100 <= n <= 2099 and not (n % 1000 < 10 and n % 100 == n % 1000):
            return year_words(n)
        return number_words(n)
    return token


def normalize(text: str) -> list[tuple[str, str]]:
    """Text -> [(normalized token, original spelling)]."""
    out: list[tuple[str, str]] = []
    for raw in text.split():
        t = raw.lower()
        t = t.replace("’", "'").replace("‘", "'").replace("…", " ")
        t = t.replace("&", " and ")
        t = re.sub(r"(?<=\d),(?=\d{3})", "", t)       # 1,200 -> 1200
        t = re.sub(r"(\d)%", r"\1 percent", t)
        t = t.replace("%", " percent")
        t = re.sub(r"[-_/]+", " ", t)
        t = t.replace("'", "")
        t = re.sub(r"[^\w.\s]", " ", t)
        t = re.sub(r"(?<!\d)\.|\.(?!\d)", " ", t)   # keep decimal points only
        for piece in t.split():
            if any(c.isdigit() for c in piece):
                piece = spell_number(piece)
            for w in piece.split():
                w = SPELLING.get(w, w)
                for part in w.split():
                    if part in FILLERS or not part:
                        continue
                    out.append((part, raw))
    return out


# ---------------------------------------------------------------------------
# Readers
# ---------------------------------------------------------------------------

def parse_clock(s: str) -> float:
    parts = s.strip().replace(",", ".").split(":")
    secs = 0.0
    for p in parts:
        secs = secs * 60 + float(p)
    return secs


def spread(text: str, start: float, end: float, speaker: Optional[str]) -> list[Word]:
    toks = normalize(text)
    if not toks:
        return []
    span = max(0.0, end - start)
    return [Word(w, start + span * (i + 0.5) / len(toks), speaker, raw)
            for i, (w, raw) in enumerate(toks)]


def read_vtt(path: str) -> list[Word]:
    words: list[Word] = []
    with open(path, encoding="utf-8-sig") as f:
        blocks = re.split(r"\n\s*\n", f.read().replace("\r\n", "\n"))
    for block in blocks:
        lines = [ln for ln in block.strip().split("\n") if ln.strip()]
        timing = next((i for i, ln in enumerate(lines) if "-->" in ln), None)
        if timing is None:
            continue
        a, b = lines[timing].split("-->")
        start, end = parse_clock(a), parse_clock(b.strip().split()[0])
        text = " ".join(lines[timing + 1:])
        speaker = None
        m = re.match(r"<v\s+([^>]+)>(.*)", text)
        if m:
            speaker, text = m.group(1).strip(), re.sub(r"</v>", "", m.group(2))
        else:
            m = re.match(r"([^:]{1,60}):\s(.*)", text)
            if m:
                speaker, text = m.group(1).strip(), m.group(2)
        text = re.sub(r"<[^>]+>", "", text)
        words.extend(spread(text, start, end, speaker))
    return words


LINE = re.compile(r"^\s*\[(\d+:\d{2}(?::\d{2})?(?:\.\d+)?)\]\s*([^:]{1,80}):\s?(.*)$")


def read_turn_text(text: str) -> list[Word]:
    rows = []
    for ln in text.splitlines():
        m = LINE.match(ln)
        if m:
            rows.append([parse_clock(m.group(1)), m.group(2).strip(), m.group(3)])
        elif rows and ln.strip() and not ln.lstrip().startswith("#"):
            rows[-1][2] += " " + ln.strip()
    if not rows:
        return [Word(w, None, None, raw) for w, raw in normalize(text)]
    words: list[Word] = []
    for i, (start, speaker, body) in enumerate(rows):
        end = rows[i + 1][0] if i + 1 < len(rows) else start + 0.4 * max(1, len(body.split()))
        words.extend(spread(body, start, end, speaker))
    return words


def read_timed_json(obj: dict) -> list[Word]:
    labels = {s.get("key"): s.get("label") or s.get("key") for s in obj.get("speakers") or []}
    turns = sorted(obj.get("turns") or [], key=lambda t: t["start"])
    starts = [t["start"] for t in turns]

    def speaker_at(t: float) -> Optional[str]:
        import bisect
        i = bisect.bisect_right(starts, t) - 1
        for j in (i, i + 1, i - 1):
            if 0 <= j < len(turns) and turns[j]["start"] - 0.05 <= t <= turns[j]["end"] + 0.05:
                key = turns[j].get("speakerKey")
                return labels.get(key, key)
        if 0 <= i < len(turns):
            key = turns[i].get("speakerKey")
            return labels.get(key, key)
        return None

    words: list[Word] = []
    for w in obj["words"]:
        mid = (w["start"] + w["end"]) / 2
        spk = speaker_at(mid) if turns else None
        for tok, raw in normalize(w["text"]):
            words.append(Word(tok, mid, spk, raw))
    return words


def read_hyp(path: str) -> list[Word]:
    with open(path, encoding="utf-8") as f:
        data = f.read()
    try:
        obj = json.loads(data)
    except ValueError:
        return read_turn_text(data)
    if isinstance(obj, dict) and isinstance(obj.get("transcript"), dict):
        obj = obj["transcript"]
    if isinstance(obj, dict) and isinstance(obj.get("words"), list) and obj["words"]:
        return read_timed_json(obj)
    if isinstance(obj, dict) and isinstance(obj.get("transcript"), str):
        return read_turn_text(obj["transcript"])
    raise SystemExit(f"{path}: no words or transcript text found")


# ---------------------------------------------------------------------------
# Alignment
# ---------------------------------------------------------------------------

MATCH, SUB, DEL, INS = 0, 1, 2, 3


def align(ref: list[str], hyp: list[str]) -> list[tuple[int, Optional[int], Optional[int]]]:
    """Levenshtein alignment -> [(op, ref index, hyp index)]."""
    n, m = len(ref), len(hyp)
    back = [bytearray(m + 1) for _ in range(n + 1)]
    for j in range(1, m + 1):
        back[0][j] = INS
    prev = list(range(m + 1))
    for i in range(1, n + 1):
        cur = [i] + [0] * m
        row = back[i]
        row[0] = DEL
        r = ref[i - 1]
        for j in range(1, m + 1):
            diag = prev[j - 1] + (0 if r == hyp[j - 1] else 1)
            up = prev[j] + 1
            left = cur[j - 1] + 1
            if diag <= up and diag <= left:
                cur[j] = diag
                row[j] = MATCH if r == hyp[j - 1] else SUB
            elif up <= left:
                cur[j] = up
                row[j] = DEL
            else:
                cur[j] = left
                row[j] = INS
        prev = cur
    ops = []
    i, j = n, m
    while i > 0 or j > 0:
        op = back[i][j]
        if op in (MATCH, SUB):
            ops.append((op, i - 1, j - 1))
            i, j = i - 1, j - 1
        elif op == DEL:
            ops.append((DEL, i - 1, None))
            i -= 1
        else:
            ops.append((INS, None, j - 1))
            j -= 1
    ops.reverse()
    return ops


def join_compounds(ref: list[Word], hyp: list[Word]) -> tuple[list[Word], list[Word]]:
    """Join adjacent words that the other side writes as one ("data set" vs
    "dataset"), so spacing choices don't count as two errors."""
    vocab = {w.text for w in ref} | {w.text for w in hyp}

    def join(words: list[Word]) -> list[Word]:
        out: list[Word] = []
        i = 0
        while i < len(words):
            if i + 1 < len(words) and words[i].text + words[i + 1].text in vocab:
                a, b = words[i], words[i + 1]
                out.append(Word(a.text + b.text, a.time, a.speaker, f"{a.raw} {b.raw}"))
                i += 2
            else:
                out.append(words[i])
                i += 1
        return out

    return join(ref), join(hyp)


def estimate_offset(ref: list[Word], hyp: list[Word], ops) -> Optional[float]:
    diffs = [ref[i].time - hyp[j].time for op, i, j in ops
             if op == MATCH and ref[i].time is not None and hyp[j].time is not None]
    return statistics.median(diffs) if diffs else None


def trim(ref: list[Word], hyp: list[Word], offset: float) -> tuple[list[Word], list[Word]]:
    """Keep the time span both transcripts cover (in reference time)."""
    rt = [w.time for w in ref if w.time is not None]
    ht = [w.time + offset for w in hyp if w.time is not None]
    if not rt or not ht:
        return ref, hyp
    lo, hi = max(min(rt), min(ht)) - 1.0, min(max(rt), max(ht)) + 1.0
    ref2 = [w for w in ref if w.time is None or lo <= w.time <= hi]
    hyp2 = [w for w in hyp if w.time is None or lo <= w.time + offset <= hi]
    return ref2, hyp2


# ---------------------------------------------------------------------------
# Report
# ---------------------------------------------------------------------------

def score(ref: list[Word], hyp: list[Word], ops, top: int, bins: float, offset: float) -> dict:
    counts = collections.Counter(op for op, _, _ in ops)
    n = len(ref)
    s, d, ins = counts[SUB], counts[DEL], counts[INS]
    result = {
        "ref_words": n, "hyp_words": len(hyp),
        "substitutions": s, "deletions": d, "insertions": ins,
        "wer": (s + d + ins) / n if n else None,
    }

    # Errors per reference speaker (insertions go to the last reference word).
    per = collections.defaultdict(lambda: collections.Counter())
    last_spk = None
    for op, i, j in ops:
        if i is not None:
            last_spk = ref[i].speaker
        spk = last_spk or "?"
        if i is not None:
            per[spk]["n"] += 1
        per[spk]["err"] += op != MATCH
    result["wer_by_ref_speaker"] = {
        k: {"ref_words": v["n"], "wer": v["err"] / v["n"] if v["n"] else None}
        for k, v in sorted(per.items())
    }

    # Speaker agreement over aligned word pairs.
    table = collections.defaultdict(collections.Counter)
    for op, i, j in ops:
        if op in (MATCH, SUB) and ref[i].speaker and hyp[j].speaker:
            table[hyp[j].speaker][ref[i].speaker] += 1
    if table:
        mapping = {h: c.most_common(1)[0][0] for h, c in table.items()}
        total = sum(sum(c.values()) for c in table.values())
        agree = sum(table[h][mapping[h]] for h in table)
        result["speaker_agreement"] = agree / total
        result["speaker_words"] = total
        result["speaker_mapping"] = mapping
        result["speaker_table"] = {h: dict(c) for h, c in table.items()}

    subs = collections.Counter((ref[i].text, hyp[j].text) for op, i, j in ops if op == SUB)
    dels = collections.Counter(ref[i].text for op, i, j in ops if op == DEL)
    insc = collections.Counter(hyp[j].text for op, i, j in ops if op == INS)
    result["top_substitutions"] = [[a, b, c] for (a, b), c in subs.most_common(top)]
    result["top_deletions"] = [[a, c] for a, c in dels.most_common(top)]
    result["top_insertions"] = [[a, c] for a, c in insc.most_common(top)]

    if bins and any(w.time is not None for w in ref):
        width = bins * 60
        bucket = collections.defaultdict(lambda: [0, 0])
        last_t = 0.0
        for op, i, j in ops:
            if i is not None and ref[i].time is not None:
                last_t = ref[i].time
            k = int(last_t // width)
            if i is not None:
                bucket[k][0] += 1
            bucket[k][1] += op != MATCH
        result["wer_by_time"] = [
            {"from_min": k * bins, "ref_words": v[0], "wer": v[1] / v[0] if v[0] else None}
            for k, v in sorted(bucket.items())
        ]
    result["offset_seconds"] = offset
    return result


def print_report(r: dict) -> None:
    print(f"offset (ref = hyp + s): {r['offset_seconds']:+.2f}" if r["offset_seconds"] is not None else "offset: n/a")
    print(f"reference words {r['ref_words']}, test words {r['hyp_words']}")
    print(f"WER {100 * r['wer']:.1f}%  (S {r['substitutions']}, D {r['deletions']}, I {r['insertions']})")
    for k, v in r["wer_by_ref_speaker"].items():
        if v["wer"] is not None:
            print(f"  {k}: {v['ref_words']} words, WER {100 * v['wer']:.1f}%")
    if "speaker_agreement" in r:
        print(f"speaker agreement by word: {100 * r['speaker_agreement']:.1f}% of {r['speaker_words']} aligned words")
        for h, c in r["speaker_table"].items():
            print(f"  {h} -> {r['speaker_mapping'][h]}: {c}")
    if r.get("wer_by_time"):
        print("WER by time:", ", ".join(
            f"{b['from_min']:g}m {100 * b['wer']:.0f}%" for b in r["wer_by_time"] if b["wer"] is not None))
    print("top substitutions (ref -> test):")
    for a, b, c in r["top_substitutions"]:
        print(f"  {c:3d}  {a} -> {b}")
    print("top deletions:", ", ".join(f"{a} {c}" for a, c in r["top_deletions"]))
    print("top insertions:", ", ".join(f"{a} {c}" for a, c in r["top_insertions"]))


def main(argv: Optional[list[str]] = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("ref", help="reference .vtt")
    ap.add_argument("hyp", help="transcript under test (meeting JSON, transcript text, or plain text)")
    ap.add_argument("--offset", type=float, help="reference time = test time + OFFSET (default: estimate)")
    ap.add_argument("--top", type=int, default=25)
    ap.add_argument("--bins", type=float, default=0, help="also report WER per this many minutes")
    ap.add_argument("--alignment", help="write the word alignment as TSV here")
    ap.add_argument("--json", help="write the results as JSON here")
    ap.add_argument("--keep-compounds", action="store_true",
                    help="don't join 'data set' to 'dataset' when the other side has the joined form")
    args = ap.parse_args(argv)

    ref = read_vtt(args.ref)
    hyp = read_hyp(args.hyp)
    if not ref or not hyp:
        raise SystemExit("empty reference or test transcript")
    if not args.keep_compounds:
        ref, hyp = join_compounds(ref, hyp)
    ops = align([w.text for w in ref], [w.text for w in hyp])
    offset = args.offset if args.offset is not None else estimate_offset(ref, hyp, ops)
    if offset is not None:
        ref2, hyp2 = trim(ref, hyp, offset)
        if (len(ref2), len(hyp2)) != (len(ref), len(hyp)):
            ref, hyp = ref2, hyp2
            ops = align([w.text for w in ref], [w.text for w in hyp])
    result = score(ref, hyp, ops, args.top, args.bins, offset)
    print_report(result)

    if args.alignment:
        names = {MATCH: "ok", SUB: "sub", DEL: "del", INS: "ins"}
        with open(args.alignment, "w", encoding="utf-8") as f:
            f.write("op\tref_time\tref_speaker\tref\ttest\ttest_speaker\ttest_raw\n")
            for op, i, j in ops:
                r = ref[i] if i is not None else None
                h = hyp[j] if j is not None else None
                f.write("\t".join([
                    names[op],
                    f"{r.time:.2f}" if r and r.time is not None else "",
                    (r.speaker or "") if r else "", r.text if r else "",
                    h.text if h else "", (h.speaker or "") if h else "", h.raw if h else "",
                ]) + "\n")
    if args.json:
        with open(args.json, "w", encoding="utf-8") as f:
            json.dump(result, f, indent=2, ensure_ascii=False)
    return 0


if __name__ == "__main__":
    sys.exit(main())
