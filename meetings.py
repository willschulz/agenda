"""File meeting transcripts from Agenda for iPhone.

The iPhone records and transcribes a meeting on device and sends it through
the user's private iCloud. The Mac app fetches it and posts it to
``POST /api/meetings/import``, which calls :func:`file_meeting`.

Meetings go to one folder each under ``~/Documents/Agenda Meetings/``
(override the base with ``AGENDA_MEETINGS_DIR``), whatever projects they
concern; the transcript also goes into the database (``meeting_store``),
where projects attach as tags.

Each meeting gets ``<YYYY-MM-DD>_<slug>/`` holding ``transcript.md``,
``meeting.json`` and, when sent, ``audio.<ext>``. Re-sending an edited
meeting rewrites the same folder (matched by meeting ID).
"""

from __future__ import annotations

import json
import os
import re
import shutil
import tempfile
import unicodedata
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

MEETING_FILE = "meeting.json"
TRANSCRIPT_FILE = "transcript.md"
_SAFE_EXT = re.compile(r"^[A-Za-z0-9]{1,8}$")


def default_base() -> Path:
    override = os.environ.get("AGENDA_MEETINGS_DIR")
    if override:
        return Path(override).expanduser()
    return Path.home() / "Documents" / "Agenda Meetings"


def slug(text: str, max_length: int = 48) -> str:
    folded = unicodedata.normalize("NFKD", text or "").encode("ascii", "ignore").decode()
    value = re.sub(r"[^A-Za-z0-9]+", "-", folded).strip("-").lower()
    value = value[:max_length].rstrip("-")
    return value or "meeting"


def _parse_started_at(value: Any) -> datetime:
    if isinstance(value, str):
        try:
            parsed = datetime.fromisoformat(value.replace("Z", "+00:00"))
            if parsed.tzinfo is None:
                parsed = parsed.replace(tzinfo=timezone.utc)
            return parsed
        except ValueError:
            pass
    return datetime.now(timezone.utc)


def _existing_folder(root: Path, meeting_id: str) -> Path | None:
    if not root.is_dir():
        return None
    for child in root.iterdir():
        meta = child / MEETING_FILE
        if not meta.is_file():
            continue
        try:
            data = json.loads(meta.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            continue
        if isinstance(data, dict) and data.get("meetingID") == meeting_id:
            return child
    return None


def _write_atomic(path: Path, data: bytes) -> None:
    fd, tmp = tempfile.mkstemp(dir=str(path.parent), prefix=".tmp-", suffix=path.suffix)
    try:
        with os.fdopen(fd, "wb") as handle:
            handle.write(data)
        os.replace(tmp, path)
    except BaseException:
        _unlink_quietly(tmp)
        raise


def _unlink_quietly(path: str) -> None:
    try:
        os.unlink(path)
    except OSError:
        pass


def file_meeting(
    root: Path,
    *,
    meeting_id: str,
    revision: int,
    markdown: str,
    transcript: dict[str, Any],
    audio_path: str | None = None,
    audio_ext: str | None = None,
) -> dict[str, Any]:
    """Write one meeting into ``root``. Returns folder, files and whether it was new."""
    if not meeting_id or "/" in meeting_id or meeting_id.startswith("."):
        raise ValueError("invalid meeting id")
    existing = _existing_folder(root, meeting_id)
    created = existing is None
    previous_sensitive = None
    if existing is not None:
        folder = existing
        try:
            previous = json.loads((folder / MEETING_FILE).read_text(encoding="utf-8"))
            # What this Mac last applied (filing.sensitive), not the
            # device's field: a copy filed by a Mac too old to apply the
            # mark has none, so the mark applies when it's next sent.
            previous_sensitive = device_sensitive(previous.get("filing"))
            if int(previous.get("filing", {}).get("revision", 0)) > revision:
                # An older copy arrived late; keep the newer one.
                return {"folder": str(folder), "files": [], "created": False, "skipped": True}
        except (OSError, ValueError, TypeError):
            pass
    else:
        started = _parse_started_at(transcript.get("startedAt")).astimezone()
        name = f"{started:%Y-%m-%d}_{slug(str(transcript.get('title') or 'meeting'))}"
        folder = root / name
        suffix = 2
        while folder.exists():
            folder = root / f"{name}-{suffix}"
            suffix += 1
        folder.mkdir(parents=True)

    files: list[str] = []
    _write_atomic(folder / TRANSCRIPT_FILE, markdown.encode("utf-8"))
    files.append(TRANSCRIPT_FILE)

    meta = dict(transcript)
    meta["meetingID"] = meeting_id
    meta["filing"] = {
        "revision": revision,
        "filedAt": datetime.now(timezone.utc).replace(microsecond=0).isoformat(),
    }
    if device_sensitive(transcript) is not None:
        meta["filing"]["sensitive"] = device_sensitive(transcript)
    _write_atomic(folder / MEETING_FILE, json.dumps(meta, indent=2, ensure_ascii=False).encode("utf-8"))
    files.append(MEETING_FILE)

    if audio_path:
        src = Path(audio_path)
        ext = (audio_ext or src.suffix.lstrip(".") or "m4a").lower()
        if not _SAFE_EXT.match(ext):
            ext = "m4a"
        if src.is_file():
            dest = folder / f"audio.{ext}"
            tmp = folder / f".tmp-audio.{ext}"
            shutil.copyfile(src, tmp)
            os.replace(tmp, dest)
            files.append(dest.name)
    return {"folder": str(folder), "files": files, "created": created, "skipped": False,
            "previous_sensitive": previous_sensitive}


def _clock(seconds: float) -> str:
    seconds = max(0, int(seconds))
    return f"{seconds // 3600}:{seconds % 3600 // 60:02d}:{seconds % 60:02d}"


def bookmarks(folder: str | None) -> list[dict[str, Any]]:
    """Moments the user bookmarked while recording, read from the folder's
    meeting.json: ``{"seconds", "at" ("[h:mm:ss]"), "label"}`` in time order."""
    if not folder:
        return []
    try:
        meta = json.loads((Path(folder) / MEETING_FILE).read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return []
    out = []
    for b in (meta.get("bookmarks") if isinstance(meta, dict) else None) or []:
        if not isinstance(b, dict):
            continue
        try:
            seconds = float(b.get("time"))
        except (TypeError, ValueError):
            continue
        out.append({
            "seconds": round(seconds, 1),
            "at": f"[{_clock(seconds)}]",
            "label": str(b.get("label") or "").strip(),
        })
    return sorted(out, key=lambda b: b["seconds"])


def shared_sensitive(transcript: Any) -> bool:
    """A recording from a shared meeting marked Sensitive (by its host, or
    by someone who joined asking for it; docs/features/shared_meetings.md).
    Filing it marks the meeting sensitive; nothing here ever unmarks one."""
    return isinstance(transcript, dict) and transcript.get("sharedSensitivity") == "sensitive"


def device_sensitive(transcript: Any) -> bool | None:
    """The mark the recording device put on a meeting (iPhone Labs switch
    Sensitive meetings, docs/features/sensitive_meetings.md): True marked,
    False unmarked there after marking, None never marked (and every
    payload from before the field)."""
    if not isinstance(transcript, dict):
        return None
    value = transcript.get("sensitive")
    return value if isinstance(value, bool) else None


def sensitive_change(previous: bool | None, current: bool | None) -> bool | None:
    """What a filing does to the Mac's mark: True marks, False unmarks, None
    leaves it. Only a change on the device counts, so sending a meeting
    again (an edited title, say) doesn't undo a mark the user changed on the
    Mac since: marking applies unless the last filed copy was marked
    already, and unmarking only undoes a mark the device itself made."""
    if current is True and previous is not True:
        return True
    if current is False and previous is True:
        return False
    return None


def store_fields(transcript: dict[str, Any], folder: str, files: list[str]) -> dict[str, Any]:
    """The meeting_store fields for a meeting recorded on the iPhone or Mac."""
    labels: dict[str, str] = {}
    participants = []
    for s in transcript.get("speakers") or []:
        if not isinstance(s, dict):
            continue
        key = str(s.get("key") or "")
        label = str(s.get("label") or key or "Speaker")
        labels[key] = label
        participants.append({
            "name": label,
            "seconds": round(float(s.get("speakingSeconds") or 0), 1),
            "words": 0,
        })
    words: dict[str, int] = {}
    lines = []
    for turn in transcript.get("turns") or []:
        if not isinstance(turn, dict):
            continue
        who = labels.get(str(turn.get("speakerKey") or ""), "Speaker")
        text = str(turn.get("text") or "").strip()
        if not text:
            continue
        words[who] = words.get(who, 0) + len(text.split())
        lines.append(f"[{_clock(float(turn.get('start') or 0))}] {who}: {text}")
    for p in participants:
        p["words"] = words.get(p["name"], 0)
    named = {p["name"] for p in participants}
    for name in transcript.get("attendees") or []:
        if isinstance(name, str) and name.strip() and name.strip() not in named:
            participants.append({"name": name.strip(), "seconds": 0, "words": 0})
    started = _parse_started_at(transcript.get("startedAt")).astimezone()
    return {
        "title": str(transcript.get("title") or "Meeting"),
        "started_at": started.isoformat(timespec="seconds"),
        "duration_seconds": float(transcript.get("durationSeconds") or 0),
        "folder": folder,
        "transcript": "\n".join(lines),
        "notes_text": str(transcript.get("notes") or ""),
        "chat_text": "",
        "participants": participants,
        "files": [{"path": f, "kind": "file", "size": None} for f in files],
        "session_id": str(transcript.get("sessionID") or "") or None,
    }


def filed_folders(base: Path, max_depth: int = 3) -> list[Path]:
    """Folders under ``base`` (up to ``max_depth`` deep) holding a meeting.json."""
    found: list[Path] = []
    if not base.is_dir():
        return found

    def walk(folder: Path, depth: int) -> None:
        try:
            children = sorted(folder.iterdir())
        except OSError:
            return
        if (folder / MEETING_FILE).is_file():
            found.append(folder)
            return
        if depth >= max_depth:
            return
        for child in children:
            if child.is_dir() and not child.name.startswith("."):
                walk(child, depth + 1)

    walk(base, 0)
    return found
