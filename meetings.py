"""File meeting transcripts from Agenda for iPhone into a project's folder.

The iPhone records and transcribes a meeting on device and sends it through
the user's private iCloud. The Mac app fetches it and posts it to
``POST /api/meetings/import``, which calls :func:`file_meeting`.

Where a meeting goes:

1. A project path whose last component is ``meetings`` (an existing folder):
   used as is. Add one to a project to choose the folder yourself.
2. Otherwise the first project path that is an existing folder outside any
   git repository, plus ``meetings/``. Recordings and transcripts are notes,
   not code, so they never land inside a repository.
3. Otherwise ``~/Documents/Agenda Meetings/<project>/`` (override the base
   with ``AGENDA_MEETINGS_DIR``).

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


def _inside_git_repo(path: Path) -> bool:
    for candidate in [path, *path.parents]:
        if (candidate / ".git").exists():
            return True
    return False


def resolve_root(paths: list[str], project_name: str | None, base: Path | None = None) -> tuple[Path, str]:
    """Return (meetings folder, how it was chosen)."""
    expanded: list[Path] = []
    for raw in paths or []:
        if not isinstance(raw, str) or not raw.strip():
            continue
        p = Path(raw.strip()).expanduser()
        if p.is_absolute():
            expanded.append(p)
    for p in expanded:
        if p.name.lower() == "meetings" and p.is_dir():
            return p, "project meetings path"
    for p in expanded:
        if p.is_dir() and not _inside_git_repo(p):
            return p / "meetings", "first project folder"
    base = base or default_base()
    name = slug(project_name or "", 64) if project_name else "unfiled"
    return base / name, "default folder"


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
    if existing is not None:
        folder = existing
        try:
            previous = json.loads((folder / MEETING_FILE).read_text(encoding="utf-8"))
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
    return {"folder": str(folder), "files": files, "created": created, "skipped": False}


def note_text(transcript: dict[str, Any], folder: str) -> str:
    title = str(transcript.get("title") or "Meeting")
    started = _parse_started_at(transcript.get("startedAt")).astimezone()
    seconds = float(transcript.get("durationSeconds") or 0)
    minutes = max(1, int(seconds / 60 + 0.5)) if seconds else 0
    speakers = [
        str(s.get("label"))
        for s in transcript.get("speakers") or []
        if isinstance(s, dict) and s.get("label") and float(s.get("speakingSeconds") or 0) > 0
    ]
    parts = [f"{started:%Y-%m-%d %H:%M}"]
    if minutes:
        parts.append(f"{minutes} min")
    if speakers:
        parts.append("speakers: " + ", ".join(speakers))
    return f"Meeting transcript filed: {title} ({'; '.join(parts)}). {folder}/{TRANSCRIPT_FILE}"
