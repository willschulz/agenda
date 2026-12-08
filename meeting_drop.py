"""Meeting files dropped on a project card: store them, read them, summarize.

Dropping files (or a folder, such as a Zoom recording folder) on a project's
header on the board copies them into the project's meetings folder (see
``meetings.resolve_root``) under ``<YYYY-MM-DD>_<title>/``. This module
works out the title and date, reads what it can (transcripts in WebVTT, SRT
or Zoom's caption format, Zoom chat, plain-text and Markdown notes), and
renders ``summary.md`` and the project lab note. The language-model summary
itself is optional and comes from the caller (Apple's on-device model on the
Mac); everything here is deterministic.
"""

from __future__ import annotations

import os
import re
from dataclasses import dataclass, field
from datetime import datetime, timezone
from pathlib import Path, PurePosixPath
from typing import Any, Optional

import meetings

TRANSCRIPT_EXTS = {".vtt", ".srt"}
NOTE_EXTS = {".txt", ".md", ".markdown", ".text"}
MAX_TEXT_BYTES = 8_000_000
MAX_DEPTH = 8
SUMMARY_FILE = "summary.md"

_ZOOM_FOLDER = re.compile(
    r"^(\d{4}-\d{2}-\d{2})[ _T](\d{2})[.:](\d{2})[.:](\d{2})\s*(.*)$"
)
_LEADING_DATE = re.compile(r"^(\d{4}-\d{2}-\d{2})[ _-]*(.*)$")
# Zoom cloud recordings: "GMT20261208-190012_Recording.transcript.vtt" (UTC).
_ZOOM_CLOUD = re.compile(r"GMT(\d{8})-(\d{6})")


# ---------------------------------------------------------------------------
# Where the files go
# ---------------------------------------------------------------------------

def safe_relative(path: str) -> PurePosixPath:
    """A dropped file's path inside the drop folder, or ValueError."""
    raw = (path or "").replace("\\", "/").strip()
    if not raw or "\x00" in raw:
        raise ValueError("empty or invalid path")
    if raw.startswith("/"):
        raise ValueError("absolute paths aren't allowed")
    parts = [p for p in raw.split("/") if p not in ("", ".")]
    if not parts or any(p == ".." for p in parts):
        raise ValueError("path leaves the drop folder")
    if len(parts) > MAX_DEPTH:
        raise ValueError("path is nested too deeply")
    if parts[-1] == SUMMARY_FILE and len(parts) == 1:
        parts[-1] = "dropped-" + SUMMARY_FILE
    return PurePosixPath(*parts)


def is_ignored(path: str) -> bool:
    name = PurePosixPath(path.replace("\\", "/")).name
    return name.startswith(".") or name in {"Thumbs.db", "desktop.ini"}


def guess_title_and_date(
    names: list[str],
    last_modified_ms: Optional[float] = None,
    now: Optional[datetime] = None,
) -> tuple[str, datetime]:
    """Title and date from the dropped top-level names.

    A Zoom folder ("2026-12-08 14.00.12 Weekly sync") gives both. Otherwise
    the title is the first name's stem and the date is the newest file's
    modification time (or now).
    """
    now = now or datetime.now()
    when = (
        datetime.fromtimestamp(last_modified_ms / 1000)
        if last_modified_ms
        else now
    )
    cleaned = [n.strip().strip("/") for n in names if n and n.strip()]
    for name in cleaned:
        match = _ZOOM_FOLDER.match(name)
        if match:
            day, hh, mm, ss, rest = match.groups()
            try:
                when = datetime.fromisoformat(f"{day}T{hh}:{mm}:{ss}")
            except ValueError:
                pass
            return _tidy_title(rest) or "Meeting", when
    if not cleaned:
        return "Meeting", when
    for name in cleaned:
        match = _ZOOM_CLOUD.search(name)
        if match:
            try:
                utc = datetime.strptime("".join(match.groups()), "%Y%m%d%H%M%S")
                when = utc.replace(tzinfo=timezone.utc).astimezone().replace(tzinfo=None)
            except ValueError:
                pass
            return "Zoom meeting", when
    first = cleaned[0].split("/")[0]
    stem = first if len(cleaned) > 1 and "." not in first else Path(first).stem
    match = _LEADING_DATE.match(stem)
    if match:
        try:
            when = datetime.fromisoformat(match.group(1))
            stem = match.group(2)
        except ValueError:
            pass
    title = _tidy_title(stem)
    if len(cleaned) > 1 and not title:
        title = "Meeting files"
    return title or "Meeting", when


def _tidy_title(text: str) -> str:
    text = re.sub(r"[_]+", " ", text or "").strip(" -.")
    # Zoom names folders "<Host>'s Zoom Meeting"; keep it, it's what the user
    # will recognise, but drop the trailing meeting number some exports add.
    text = re.sub(r"\s+\d{9,11}$", "", text)
    return re.sub(r"\s+", " ", text)


def create_folder(root: Path, title: str, when: datetime) -> Path:
    root.mkdir(parents=True, exist_ok=True)
    base = f"{when:%Y-%m-%d}_{meetings.slug(title)}"
    folder = root / base
    suffix = 2
    while folder.exists():
        folder = root / f"{base}-{suffix}"
        suffix += 1
    folder.mkdir()
    return folder


# ---------------------------------------------------------------------------
# Reading what was dropped
# ---------------------------------------------------------------------------

@dataclass
class Cue:
    start: float
    end: float
    speaker: Optional[str]
    text: str


@dataclass
class DroppedFile:
    path: str
    size: int
    kind: str  # transcript, chat, notes, media, other


@dataclass
class Analysis:
    title: str
    date: datetime
    files: list[DroppedFile] = field(default_factory=list)
    cues: list[Cue] = field(default_factory=list)
    transcript_file: Optional[str] = None
    chat: list[tuple[str, str]] = field(default_factory=list)
    notes: list[tuple[str, str]] = field(default_factory=list)

    @property
    def duration_seconds(self) -> float:
        if not self.cues:
            return 0.0
        return max(c.end for c in self.cues) - min(c.start for c in self.cues)

    def speakers(self) -> list[dict[str, Any]]:
        totals: dict[str, dict[str, float]] = {}
        for cue in self.cues:
            if not cue.speaker:
                continue
            entry = totals.setdefault(cue.speaker, {"seconds": 0.0, "words": 0})
            entry["seconds"] += max(0.0, cue.end - cue.start)
            entry["words"] += len(cue.text.split())
        ranked = sorted(totals.items(), key=lambda kv: -kv[1]["words"])
        return [
            {"name": name, "seconds": v["seconds"], "words": int(v["words"])}
            for name, v in ranked
        ]

    def material(self) -> str:
        """Plain text for a summarizer: transcript, then notes, then chat."""
        parts: list[str] = []
        if self.cues:
            lines: list[str] = []
            last = None
            for cue in self.cues:
                who = cue.speaker or "Speaker"
                if who == last and lines:
                    lines[-1] += " " + cue.text
                else:
                    lines.append(f"{who}: {cue.text}")
                last = who
            parts.append("\n".join(lines))
        for name, text in self.notes:
            parts.append(f"Notes ({name}):\n{text.strip()}")
        if self.chat:
            parts.append(
                "Chat:\n" + "\n".join(f"{who}: {text}" for who, text in self.chat)
            )
        return "\n\n".join(p for p in parts if p.strip())


def parse_timestamp(value: str) -> float:
    value = value.strip().replace(",", ".")
    parts = value.split(":")
    try:
        numbers = [float(p) for p in parts]
    except ValueError:
        raise ValueError(f"bad timestamp {value!r}")
    seconds = 0.0
    for n in numbers:
        seconds = seconds * 60 + n
    return seconds


_VOICE_TAG = re.compile(r"^<v(?:\.[^ >]*)?\s+([^>]+)>(.*)$", re.S)
_SPEAKER_PREFIX = re.compile(r"^([^:\n]{1,60}?):\s+(.+)$", re.S)
_TAGS = re.compile(r"</?[^>]+>")


def _split_speaker(text: str) -> tuple[Optional[str], str]:
    voice = _VOICE_TAG.match(text)
    if voice:
        return voice.group(1).strip(), _TAGS.sub("", voice.group(2)).strip()
    text = _TAGS.sub("", text).strip()
    prefix = _SPEAKER_PREFIX.match(text)
    if prefix:
        name = prefix.group(1).strip()
        # A name, not a sentence that happens to contain a colon.
        if len(name.split()) <= 5 and not re.search(r"[.!?]", name) and not re.match(r"^\d", name):
            return name, prefix.group(2).strip()
    return None, text


def parse_cues(text: str) -> list[Cue]:
    """WebVTT or SRT cues; speaker from <v Name> or a "Name:" prefix (Zoom)."""
    cues: list[Cue] = []
    blocks = re.split(r"\n\s*\n", text.replace("\r\n", "\n").replace("\r", "\n"))
    for block in blocks:
        lines = [l for l in block.strip().split("\n") if l.strip()]
        for i, line in enumerate(lines):
            if "-->" not in line:
                continue
            left, right = line.split("-->", 1)
            try:
                start = parse_timestamp(left)
                end = parse_timestamp(right.strip().split()[0])
            except (ValueError, IndexError):
                break
            body = " ".join(l.strip() for l in lines[i + 1:]).strip()
            if body:
                speaker, said = _split_speaker(body)
                if said:
                    cues.append(Cue(start, end, speaker, said))
            break
    return cues


_BRACKET_HEADER = re.compile(r"^\[(.+?)\]\s+(\d{1,2}:\d{2}:\d{2})\s*$")


def parse_bracket_transcript(text: str) -> list[Cue]:
    """Zoom's local caption file: "[Name] 14:02:11" then the words."""
    cues: list[Cue] = []
    speaker, start, body = None, None, []

    def flush():
        if speaker is not None and start is not None and body:
            cues.append(Cue(start, start, speaker, " ".join(body).strip()))

    for raw in text.replace("\r\n", "\n").split("\n"):
        header = _BRACKET_HEADER.match(raw.strip())
        if header:
            flush()
            speaker = header.group(1).strip()
            start = parse_timestamp(header.group(2))
            body = []
        elif raw.strip() and speaker is not None:
            body.append(raw.strip())
    flush()
    # No end times in this format: each cue runs until the next one starts.
    for current, following in zip(cues, cues[1:]):
        current.end = max(current.start, following.start)
    if cues:
        last = cues[-1]
        last.end = last.start + max(2.0, len(last.text.split()) / 2.5)
    return cues


_CHAT_FROM = re.compile(
    r"^(\d{1,2}:\d{2}:\d{2})\s+From\s+(.+?)\s+to\s+.+?:\s*(.*)$"
)
_CHAT_OLD = re.compile(r"^(\d{1,2}:\d{2}:\d{2})\s+From\s+(.+?)\s*:\s*(.*)$")
_CHAT_TAB = re.compile(r"^(\d{1,2}:\d{2}:\d{2})\t([^\t:]+):\t?(.*)$")


def parse_chat(text: str) -> list[tuple[str, str]]:
    messages: list[tuple[str, str]] = []
    current: Optional[list[str]] = None
    for raw in text.replace("\r\n", "\n").split("\n"):
        line = raw.rstrip()
        match = _CHAT_FROM.match(line) or _CHAT_OLD.match(line) or _CHAT_TAB.match(line)
        if match:
            current = [match.group(2).strip(), match.group(3).strip()]
            messages.append(current)  # type: ignore[arg-type]
        elif current is not None and line.strip():
            current[1] = (current[1] + " " + line.strip()).strip()
    return [(who, said) for who, said in messages if said]


def _read_text(path: Path) -> Optional[str]:
    try:
        if path.stat().st_size > MAX_TEXT_BYTES:
            return None
        data = path.read_bytes()
    except OSError:
        return None
    for encoding in ("utf-8-sig", "utf-16", "latin-1"):
        try:
            return data.decode(encoding)
        except UnicodeDecodeError:
            continue
    return None


def classify(rel: str, text: Optional[str]) -> str:
    name = PurePosixPath(rel).name.lower()
    ext = PurePosixPath(name).suffix
    if ext in TRANSCRIPT_EXTS:
        return "transcript"
    if ext in NOTE_EXTS and text is not None:
        if "chat" in name and parse_chat(text):
            return "chat"
        if "caption" in name or "transcript" in name:
            if parse_bracket_transcript(text) or parse_cues(text):
                return "transcript"
        if text.lstrip().startswith("WEBVTT"):
            return "transcript"
        return "notes"
    if ext in {".m4a", ".mp3", ".wav", ".aac", ".mp4", ".mov", ".m4v", ".webm"}:
        return "media"
    return "other"


def analyze(folder: Path, title: str, when: datetime) -> Analysis:
    analysis = Analysis(title=title, date=when)
    transcripts: list[tuple[str, list[Cue]]] = []
    for path in sorted(folder.rglob("*")):
        if not path.is_file() or path.name == SUMMARY_FILE and path.parent == folder:
            continue
        rel = path.relative_to(folder).as_posix()
        if is_ignored(rel):
            continue
        ext = path.suffix.lower()
        text = _read_text(path) if ext in TRANSCRIPT_EXTS | NOTE_EXTS else None
        kind = classify(rel, text)
        try:
            size = path.stat().st_size
        except OSError:
            size = 0
        analysis.files.append(DroppedFile(rel, size, kind))
        if text is None:
            continue
        if kind == "transcript":
            cues = parse_cues(text) or parse_bracket_transcript(text)
            if cues:
                transcripts.append((rel, cues))
        elif kind == "chat":
            analysis.chat.extend(parse_chat(text))
        elif kind == "notes" and text.strip():
            analysis.notes.append((rel, text))
    if transcripts:
        # Prefer the transcript with speaker names, then the longest.
        def score(item):
            cues = item[1]
            named = sum(1 for c in cues if c.speaker)
            return (named > 0, sum(len(c.text) for c in cues))
        rel, cues = max(transcripts, key=score)
        analysis.transcript_file = rel
        analysis.cues = cues
    return analysis


# ---------------------------------------------------------------------------
# Summary and lab note
# ---------------------------------------------------------------------------

def _size(n: int) -> str:
    value = float(n)
    for unit in ("B", "KB", "MB", "GB"):
        if value < 1024 or unit == "GB":
            return f"{value:.0f} {unit}" if unit == "B" else f"{value:.1f} {unit}"
        value /= 1024
    return f"{n} B"


def _participants(analysis: Analysis) -> list[str]:
    names = [s["name"] for s in analysis.speakers()]
    for who, _ in analysis.chat:
        if who not in names:
            names.append(who)
    return names


def speaker_shares(analysis: Analysis) -> str:
    speakers = analysis.speakers()
    total = sum(s["words"] for s in speakers) or 1
    return ", ".join(
        f"{s['name']} {round(100 * s['words'] / total)}%" for s in speakers
    )


def render_summary(
    analysis: Analysis,
    folder: Path,
    ai_summary: Optional[str],
    ai_note: Optional[str] = None,
) -> str:
    lines = [f"# {analysis.title}", ""]
    meta = [f"**Date:** {analysis.date:%Y-%m-%d %H:%M}"]
    if analysis.duration_seconds:
        meta.append(f"**Length:** {meetings_duration(analysis.duration_seconds)}")
    people = _participants(analysis)
    if people:
        meta.append(f"**People:** {', '.join(people)}")
    lines.append(" · ".join(meta))
    lines.append("")
    if ai_summary:
        lines += ["## Summary", "", ai_summary.strip(), ""]
        lines.append(
            "_Summarized on this Mac by Apple's on-device model; check "
            "anything you act on against the transcript._"
        )
        lines.append("")
    elif ai_note:
        lines += [f"_No automatic summary: {ai_note}._", ""]
    speakers = analysis.speakers()
    if speakers:
        lines += ["## Who spoke", "", "| Speaker | Words | Talk time |", "|---|---:|---:|"]
        for s in speakers:
            lines.append(
                f"| {s['name']} | {s['words']} | {meetings_duration(s['seconds'])} |"
            )
        lines.append("")
    lines += ["## Files", ""]
    for f in analysis.files:
        marker = " (transcript used)" if f.path == analysis.transcript_file else ""
        lines.append(f"- `{f.path}`: {f.kind}, {_size(f.size)}{marker}")
    lines.append("")
    return "\n".join(lines)


def meetings_duration(seconds: float) -> str:
    minutes = int(round(seconds / 60))
    if minutes < 1:
        return f"{int(round(seconds))} s"
    if minutes < 60:
        return f"{minutes} min"
    return f"{minutes // 60} h {minutes % 60:02d} min"


def first_sentences(text: str, limit: int = 3, max_chars: int = 600) -> str:
    """The opening sentences of a summary, for the lab note."""
    paragraph = ""
    for block in re.split(r"\n\s*\n", (text or "").strip()):
        candidate = block.strip()
        if candidate and not candidate.startswith(("#", "-", "*", "Decisions", "Action")):
            paragraph = " ".join(candidate.split())
            break
    if not paragraph:
        return ""
    sentences = re.split(r"(?<=[.!?])\s+", paragraph)
    out = " ".join(sentences[:limit]).strip()
    if len(out) > max_chars:
        out = out[: max_chars - 1].rstrip() + "…"
    return out


def chunks(text: str, max_chars: int = 6000, max_chunks: int = 24) -> list[str]:
    """Split on line boundaries into pieces the model can take in one go.

    Very long material is thinned evenly to ``max_chunks`` pieces rather
    than truncated, so the whole meeting is still represented.
    """
    pieces: list[str] = []
    current: list[str] = []
    size = 0
    for line in text.split("\n"):
        while len(line) > max_chars:
            if current:
                pieces.append("\n".join(current))
                current, size = [], 0
            pieces.append(line[:max_chars])
            line = line[max_chars:]
        if size + len(line) + 1 > max_chars and current:
            pieces.append("\n".join(current))
            current, size = [], 0
        current.append(line)
        size += len(line) + 1
    if current and "\n".join(current).strip():
        pieces.append("\n".join(current))
    if len(pieces) > max_chunks:
        step = len(pieces) / max_chunks
        pieces = [pieces[int(i * step)] for i in range(max_chunks)]
    return pieces


def clock(seconds: float) -> str:
    seconds = max(0, int(seconds))
    return f"{seconds // 3600}:{seconds % 3600 // 60:02d}:{seconds % 60:02d}"


def transcript_text(cues: list[Cue]) -> str:
    """Turns as "[h:mm:ss] Name: text", one per change of speaker."""
    lines: list[str] = []
    last = object()
    for cue in cues:
        who = cue.speaker or "Speaker"
        if who == last and lines:
            lines[-1] += " " + cue.text
        else:
            lines.append(f"[{clock(cue.start)}] {who}: {cue.text}")
        last = who
    return "\n".join(lines)


def store_fields(analysis: Analysis, folder: Path) -> dict[str, Any]:
    """The meeting_store.create() fields for an analyzed drop."""
    notes = "\n\n".join(f"## {name}\n{text.strip()}" for name, text in analysis.notes)
    chat = "\n".join(f"{who}: {text}" for who, text in analysis.chat)
    participants = [
        {"name": s["name"], "seconds": round(s["seconds"], 1), "words": s["words"]}
        for s in analysis.speakers()
    ]
    known = {p["name"] for p in participants}
    for who, _ in analysis.chat:
        if who not in known:
            known.add(who)
            participants.append({"name": who, "seconds": 0, "words": 0})
    return {
        "title": analysis.title,
        "started_at": analysis.date.astimezone().isoformat(timespec="seconds"),
        "duration_seconds": analysis.duration_seconds,
        "folder": str(folder),
        "transcript": transcript_text(analysis.cues),
        "notes_text": notes,
        "chat_text": chat,
        "participants": participants,
        "files": [
            {"path": f.path, "kind": f.kind, "size": f.size} for f in analysis.files
        ],
    }
