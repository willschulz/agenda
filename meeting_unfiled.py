"""Recordings that never became a meeting, surfaced and then shredded.

The Mac recorder works in one folder per recording under the recordings
folder (``meeting_shred.default_recordings_dir``): the microphone WAV, the
compressed copy, the transcript it made, the recognizer's words, and
``recording.json`` with the recording's details and state. Once the
recording is filed as a meeting, the folder is that meeting's (its name is
the meeting's ``external_id``), so shredding, the trash purge, the backup
exclusions and the crypto-shredding trial reach it through the meeting.

A recording that is never filed has no meeting, so none of those reached
it and its audio stayed on disk indefinitely. That happens when:

- transcription or filing fails (``failed``), every time it is retried;
- Agenda quits or crashes mid-recording and the recovered recording then
  fails, or is never processed (``interrupted`` / ``stalled``);
- Agenda stops between creating the WAV and saving ``recording.json``, so
  the recorder can't even list it (``unknown``);
- its meeting is removed from Agenda (the API's DELETE) and the folder is
  left behind (``removed``);
- a voice sample for "Your voice" is interrupted, leaving the raw clip
  beside the folders (``voice_sample``).

Each of these is listed (``plan``) in the meetings list, with Retry, File
anyway and Shred. While meeting shredding is on, one still unfiled
``max(UNFILED_KEEP_DAYS, days_after_review)`` days after anything in it last
changed is shredded automatically (``run_due``), through
``meeting_shred.remove_path``, the same deletion meeting shredding uses.
A small ledger (``meeting_unfiled_shredded``) records what went and when,
and keeps a shredded recording from being filed later; it holds no
content. With shredding off nothing is deleted automatically: unfiled
recordings are kept, like filed ones, and stay listed.

Crypto-shredding: the trial seals meetings, so an unfiled recording never
has a shadow or a key, and deleting its files is the whole shred. Once
filed (File anyway, or a retry that works), the trial covers it like any
meeting. Backups: nothing here is in the database, the scrubbed snapshots
never include the recordings folder, and while shredding is on the whole
recordings folder is excluded from Time Machine
(``meeting_shred.backup_exclusions``). The recordings folder isn't synced.

Defaults: change ``UNFILED_KEEP_DAYS`` for the retention, and
``AUTO_SHRED_ONLY_WHILE_SHREDDING_ON`` to shred unfiled recordings even
with meeting shredding off.
"""

from __future__ import annotations

import json
import os
import sqlite3
import tempfile
from dataclasses import asdict, dataclass, field
from datetime import datetime, timedelta, timezone
from pathlib import Path
from typing import Any, Optional

import meeting_shred
import meetings

# Defaults (see the module docstring).
UNFILED_KEEP_DAYS = 30
AUTO_SHRED_ONLY_WHILE_SHREDDING_ON = True
# A recording still recording or being transcribed with anything written
# this recently is in progress: not listed, never touched.
ACTIVE_HOURS = 24
# A loose voice sample younger than this may still be being recorded.
LOOSE_GRACE_HOURS = 1

META_FILE = "recording.json"
AUDIO_EXTS = {".wav", ".m4a", ".caf", ".aif", ".aiff", ".mp3", ".mp4", ".mov", ".m4v"}
# The recorder's audio, in the order File anyway prefers it.
FILE_AUDIO = ("audio.m4a", "recording.wav")
# Removed from the working folder once File anyway has copied the audio
# into the meeting's folder (as the recorder does after filing).
WORKING_AUDIO = ("recording.wav", "audio.m4a")
IN_PROGRESS = ("recording", "recorded", "processing")

SCHEMA = """
CREATE TABLE IF NOT EXISTS meeting_unfiled_shredded (
  name        TEXT PRIMARY KEY,
  title       TEXT NOT NULL,
  started_at  TEXT,
  kind        TEXT NOT NULL,
  reason      TEXT NOT NULL,
  shredded_at TEXT NOT NULL,
  files_json  TEXT NOT NULL DEFAULT '[]',
  bytes       INTEGER NOT NULL DEFAULT 0
)
"""

KIND_LABELS = {
    "failed": "Transcription failed",
    "interrupted": "Agenda stopped while recording",
    "stalled": "Never transcribed",
    "unknown": "Agenda stopped before saving its details",
    "removed": "Its meeting was removed; these files were left behind",
    "voice_sample": "An unfinished voice sample",
}


def migrate(conn: sqlite3.Connection) -> None:
    conn.execute(SCHEMA)


def _now() -> datetime:
    return datetime.now(timezone.utc).replace(microsecond=0)


def _iso(when: datetime) -> str:
    return when.astimezone(timezone.utc).replace(microsecond=0).isoformat()


def _mtime(path: Path) -> datetime:
    return datetime.fromtimestamp(path.stat().st_mtime, timezone.utc).replace(microsecond=0)


@dataclass
class Unfiled:
    name: str
    path: Path
    kind: str
    title: str
    started_at: str
    last_activity: datetime
    state: Optional[str] = None
    problem: Optional[str] = None
    duration_seconds: float = 0.0
    files: list[str] = field(default_factory=list)
    bytes: int = 0
    has_audio: bool = False
    active: bool = False
    can_retry: bool = False
    can_file: bool = False

    def as_dict(self) -> dict[str, Any]:
        out = asdict(self)
        out.pop("path")
        out["last_activity"] = _iso(self.last_activity)
        out["reason_label"] = KIND_LABELS.get(self.kind, self.kind)
        return out


def _known_names(conn: sqlite3.Connection) -> set[str]:
    """Folder names that belong to a meeting (any meeting, trashed and
    shredded ones included): those are shredded with their meeting."""
    names: set[str] = set()
    for r in conn.execute("SELECT external_id, stable_uuid FROM meetings").fetchall():
        names.update(n for n in (r[0], r[1]) if n)
    return names


def _read_meta(folder: Path) -> Optional[dict[str, Any]]:
    try:
        data = json.loads((folder / META_FILE).read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return None
    return data if isinstance(data, dict) else None


def _folder_item(folder: Path, now: datetime) -> Optional[Unfiled]:
    files = sorted(p for p in folder.rglob("*") if p.is_file() and not p.is_symlink())
    if not files:
        return None  # nothing in it to protect
    last = max(_mtime(p) for p in files)
    meta = _read_meta(folder)
    state = str(meta.get("state")) if meta and meta.get("state") else None
    if meta is None:
        kind = "unknown"
    elif state == "filed":
        kind = "removed"
    elif state == "failed":
        kind = "failed"
    elif state == "recording":
        kind = "interrupted"
    elif state in ("recorded", "processing"):
        kind = "stalled"
    else:
        kind = "unknown"
    has_audio = any(p.suffix.lower() in AUDIO_EXTS for p in files)
    active = state in IN_PROGRESS and now - last < timedelta(hours=ACTIVE_HOURS)
    started = str((meta or {}).get("startedAt") or "") or _iso(min(_mtime(p) for p in files))
    title = str((meta or {}).get("title") or "").strip() or "Recording"
    try:
        duration = float((meta or {}).get("durationSeconds") or 0)
    except (TypeError, ValueError):
        duration = 0.0
    recorder_audio = (folder / "recording.wav").is_file()
    return Unfiled(
        name=folder.name,
        path=folder,
        kind=kind,
        title=title,
        started_at=started,
        last_activity=last,
        state=state,
        problem=str(meta["problem"]) if meta and meta.get("problem") else None,
        duration_seconds=duration,
        files=[p.relative_to(folder).as_posix() for p in files],
        bytes=sum(p.stat().st_size for p in files),
        has_audio=has_audio,
        active=active,
        # The recorder transcribes recording.wav, using recording.json.
        can_retry=not active and meta is not None and kind != "removed" and recorder_audio,
        # A removed meeting was removed on purpose: not filed again.
        can_file=not active and kind != "removed" and any((folder / n).is_file() for n in FILE_AUDIO),
    )


def _loose_item(path: Path, now: datetime) -> Unfiled:
    last = _mtime(path)
    return Unfiled(
        name=path.name,
        path=path,
        kind="voice_sample",
        title="Voice sample",
        started_at=_iso(last),
        last_activity=last,
        files=[path.name],
        bytes=path.stat().st_size,
        has_audio=True,
        active=now - last < timedelta(hours=LOOSE_GRACE_HOURS),
    )


def scan(conn: sqlite3.Connection, recordings_dir: Path, now: Optional[datetime] = None) -> list[Unfiled]:
    """Everything in the recordings folder that holds raw content and
    belongs to no meeting, in progress or not."""
    now = now or _now()
    if not recordings_dir.is_dir():
        return []
    known = _known_names(conn)
    out = []
    for child in sorted(recordings_dir.iterdir()):
        try:
            if child.is_symlink():
                continue
            if child.is_dir():
                if child.name in known or not meeting_shred._SAFE_ID.match(child.name):
                    continue
                if (child / meetings.MEETING_FILE).is_file():
                    continue  # a filed meeting's own folder (the backfill's)
                item = _folder_item(child, now)
            elif child.is_file() and child.suffix.lower() in AUDIO_EXTS:
                item = _loose_item(child, now)
            else:
                continue
        except OSError:
            continue  # changed while being read: next pass
        if item is not None:
            out.append(item)
    return out


def keep_days(policy: dict[str, Any]) -> int:
    return max(UNFILED_KEEP_DAYS, int(policy.get("days_after_review") or 0))


def plan(
    conn: sqlite3.Connection,
    recordings_dir: Path,
    now: Optional[datetime] = None,
    policy: Optional[dict[str, Any]] = None,
) -> list[dict[str, Any]]:
    """Every unfiled recording not in progress, with when it is shredded.

    ``status`` is ``due`` (goes on the next run), ``scheduled`` (goes on
    ``shred_on``) or ``off`` (nothing is shredded automatically;
    ``shred_on`` says when it would be). ``policy`` previews other
    meeting-shredding settings."""
    now = now or _now()
    policy = policy or meeting_shred.settings(conn)
    days = keep_days(policy)
    armed = meeting_shred._parse(policy.get("armed_at"))
    floor = armed + timedelta(hours=meeting_shred.ARMING_GRACE_HOURS) if armed else None
    auto = policy["enabled"] or not AUTO_SHRED_ONLY_WHILE_SHREDDING_ON
    out = []
    for item in scan(conn, recordings_dir, now):
        if item.active:
            continue
        when = item.last_activity + timedelta(days=days)
        if floor is not None and when < floor:
            when = floor
        status = "off" if not auto else ("due" if when <= now else "scheduled")
        out.append({**item.as_dict(), "status": status, "shred_on": _iso(when), "keep_days": days})
    out.sort(key=lambda i: i["started_at"], reverse=True)
    return out


def _item(conn: sqlite3.Connection, recordings_dir: Path, name: str, now: datetime) -> Unfiled:
    """The unfiled recording called ``name``. KeyError if there is none
    (or it belongs to a meeting); ValueError if it is in progress."""
    for item in scan(conn, recordings_dir, now):
        if item.name == name:
            if item.active:
                raise ValueError("this recording is still being recorded or transcribed")
            return item
    raise KeyError(name)


def shred(
    conn: sqlite3.Connection,
    recordings_dir: Path,
    name: str,
    *,
    reason: str = "manual",
    now: Optional[datetime] = None,
) -> dict[str, Any]:
    """Delete an unfiled recording's files for good and note it in the
    ledger. Raises KeyError, ValueError (in progress) or
    meeting_shred.ShredError (nothing in the ledger changes then)."""
    now = now or _now()
    item = _item(conn, recordings_dir, name, now)
    meeting_shred.remove_path(item.path)
    record = {
        "name": item.name,
        "title": item.title,
        "started_at": item.started_at,
        "kind": item.kind,
        "reason": reason,
        "shredded_at": _iso(now),
        "files": item.files,
        "bytes": item.bytes,
    }
    conn.execute(
        "INSERT OR REPLACE INTO meeting_unfiled_shredded "
        "(name, title, started_at, kind, reason, shredded_at, files_json, bytes) VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
        (item.name, item.title, item.started_at, item.kind, reason, record["shredded_at"],
         json.dumps(item.files, ensure_ascii=False), item.bytes),
    )
    return record


def run_due(conn: sqlite3.Connection, recordings_dir: Path, now: Optional[datetime] = None, log=None) -> list[str]:
    """Shred every unfiled recording ``plan`` lists as due."""
    now = now or _now()
    done = []
    for item in plan(conn, recordings_dir, now):
        if item["status"] != "due":
            continue
        try:
            shred(conn, recordings_dir, item["name"], reason="unfiled", now=now)
        except (KeyError, ValueError, meeting_shred.ShredError) as exc:
            if log is not None:
                log.warning("unfiled recording %s: shred postponed: %s", item["name"], exc)
            continue
        done.append(item["name"])
    return done


def was_shredded(conn: sqlite3.Connection, name: str) -> bool:
    return conn.execute(
        "SELECT 1 FROM meeting_unfiled_shredded WHERE name = ?", (name,)
    ).fetchone() is not None


def shredded(conn: sqlite3.Connection, limit: int = 50) -> list[dict[str, Any]]:
    return [
        {**{k: r[k] for k in ("name", "title", "started_at", "kind", "reason", "shredded_at", "bytes")},
         "files": json.loads(r["files_json"] or "[]")}
        for r in conn.execute(
            "SELECT * FROM meeting_unfiled_shredded ORDER BY shredded_at DESC LIMIT ?", (limit,)
        ).fetchall()
    ]


# ---------------------------------------------------------------------------
# Retry and File anyway (the recorder reads recording.json back)
# ---------------------------------------------------------------------------

def _write_meta(folder: Path, meta: dict[str, Any]) -> None:
    # Same layout the recorder writes; dates are left as it wrote them.
    data = json.dumps(meta, indent=2, sort_keys=True, ensure_ascii=False).encode("utf-8")
    fd, tmp = tempfile.mkstemp(dir=str(folder), prefix=".tmp-", suffix=".json")
    try:
        with os.fdopen(fd, "wb") as handle:
            handle.write(data)
        os.replace(tmp, folder / META_FILE)
    except BaseException:
        Path(tmp).unlink(missing_ok=True)
        raise


def retry(conn: sqlite3.Connection, recordings_dir: Path, name: str, now: Optional[datetime] = None) -> None:
    """Queue the recording for transcription again: the Mac recorder picks
    it up (state ``recorded``) the next time it looks. Restarts its clock."""
    item = _item(conn, recordings_dir, name, now or _now())
    if not item.can_retry:
        raise ValueError("this recording can't be transcribed again")
    meta = _read_meta(item.path) or {}
    meta["state"] = "recorded"
    meta.pop("problem", None)
    _write_meta(item.path, meta)


def filing_request(conn: sqlite3.Connection, recordings_dir: Path, name: str, now: Optional[datetime] = None) -> dict[str, Any]:
    """What to send to the meeting import to file the recording without a
    transcript: its details and its audio."""
    item = _item(conn, recordings_dir, name, now or _now())
    if not item.can_file:
        raise ValueError("this recording has no audio to file")
    meta = _read_meta(item.path) or {}
    audio = next(item.path / n for n in FILE_AUDIO if (item.path / n).is_file())
    why = item.problem or KIND_LABELS.get(item.kind, "")
    transcript: dict[str, Any] = {
        "title": item.title,
        "startedAt": item.started_at,
        "durationSeconds": item.duration_seconds,
        "attendees": [a for a in meta.get("attendees") or [] if isinstance(a, str)],
        "notes": str(meta.get("notes") or ""),
        "bookmarks": [b for b in meta.get("bookmarks") or [] if isinstance(b, dict)],
        "speakers": [],
        "turns": [],
        "untranscribed": True,
    }
    if meta.get("sessionID"):
        transcript["sessionID"] = str(meta["sessionID"])
    try:
        revision = int(meta.get("revision") or 0) + 1
    except (TypeError, ValueError):
        revision = 1
    project = meta.get("projectID")
    return {
        "meeting_id": item.name,
        "revision": revision,
        "markdown": f"# {item.title}\n\nNot transcribed ({why}). Filed as audio only.\n",
        "transcript": transcript,
        "audio_path": str(audio),
        "audio_ext": audio.suffix.lstrip("."),
        "project_id": project if isinstance(project, int) else None,
    }


def mark_filed(recordings_dir: Path, name: str, *, folder: str, meeting_id: Optional[int], revision: int) -> None:
    """After File anyway: tell the recorder the recording is filed, and
    drop the working audio (the meeting's folder holds it now). Anything
    else stays in the folder, which now belongs to the meeting."""
    path = recordings_dir / name
    meta = _read_meta(path)
    if meta is not None:
        meta.update({"state": "filed", "filedFolder": folder, "revision": revision})
        if meeting_id is not None:
            meta["meetingRowID"] = meeting_id
        meta.pop("problem", None)
        _write_meta(path, meta)
    for n in WORKING_AUDIO:
        (path / n).unlink(missing_ok=True)
