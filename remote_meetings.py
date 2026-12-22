"""Meetings recorded on a paired Android phone (remote mode).

Agenda for Android records a meeting on the phone and sends the audio to
this Mac over remote mode (``remote_devices.py``). The Mac files it like a
recording dropped on the board: one folder under the meetings folder
(``meetings.default_base()``) with ``audio.aac`` in it, and a row in the
meeting store with ``source = 'android'``, tagged with the project chosen
on the phone. Agenda for Mac then transcribes it with the same meeting
helper it uses for its own recordings (``MeetingCombineQueue`` asks
``GET /api/meeting-transcriptions/pending``), so an Android transcript is
made by the same pipeline as a Mac or iPhone one and no model ships on
the phone.

The upload is resumable, so a dropped connection never starts it over:

1. ``POST /api/remote/meetings/upload`` declares the recording (its id,
   size, SHA-256 and type) and answers how many bytes this Mac already
   holds, or that it's filed already.
2. ``PUT /api/remote/meetings/audio?meeting_id=…&offset=…`` appends one
   chunk at exactly that offset.
3. ``POST /api/remote/meetings/finish`` checks the size and the SHA-256,
   files the meeting, and returns it. Sending it again files nothing new.
4. ``GET /api/remote/meetings/status?ids=…`` says, for each id, whether
   it's uploading, filed, transcribed or removed here, so the phone knows
   when it may delete its copy.
5. ``POST /api/remote/meetings/details`` changes the title, project, who
   was there and Sensitive after filing.

Everything is keyed on the phone's meeting id (a UUID), stored as the
row's ``external_id``, so each step is safe to repeat. Partial uploads
wait in ``remote-uploads/`` beside the database, never in the meetings
folder, and go away once filed (or after ``STALE_UPLOAD_DAYS``).
"""
from __future__ import annotations

import hashlib
import json
import os
import re
import shutil
import sqlite3
import time
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Optional

import db
import meeting_drop
import meeting_shred
import meeting_store
import meetings

SOURCE = "android"
AUDIO_FILE_STEM = "audio"
DETAILS_FILE = "android.json"

# One recording: 1 GiB is about 48 hours at the phone's 48 kbit/s.
MAX_AUDIO_BYTES = 1 << 30
# One PUT. The phone sends 1 MiB chunks; this leaves room.
MAX_CHUNK_BYTES = 8 << 20
# Keep this much free on the disk beyond the recording itself.
FREE_SPACE_MARGIN = 64 << 20
STALE_UPLOAD_DAYS = 30
MAX_STATUS_IDS = 200
TITLE_MAX = 300
NAMES_MAX = 50

# Declared type -> the file extension it's filed under, and how to
# recognise its first bytes.
CONTENT_TYPES: dict[str, str] = {
    "audio/aac": ".aac",       # ADTS: what the Android recorder writes
    "audio/mp4": ".m4a",
    "audio/x-m4a": ".m4a",
    "audio/wav": ".wav",
    "audio/x-wav": ".wav",
}
CHUNK_CONTENT_TYPE = "application/octet-stream"

_UUID = re.compile(r"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$")
_SHA256 = re.compile(r"^[0-9a-f]{64}$")


class Problem(Exception):
    """A request this Mac won't take: an HTTP status and a plain sentence."""

    def __init__(self, status: int, detail: str, **extra: Any):
        super().__init__(detail)
        self.status, self.detail, self.extra = status, detail, extra


# ---------------------------------------------------------------------------
# Checks
# ---------------------------------------------------------------------------

def check_id(value: Any) -> str:
    text = str(value or "").strip().lower()
    if not _UUID.match(text):
        raise Problem(422, "The meeting id isn't a UUID.")
    return text


def check_type(value: Any) -> str:
    text = str(value or "").split(";")[0].strip().lower()
    if text not in CONTENT_TYPES:
        raise Problem(415, "Agenda takes AAC, M4A or WAV recordings.")
    return text


def looks_like(content_type: str, head: bytes) -> bool:
    """Whether the first bytes are the declared kind of audio file."""
    ext = CONTENT_TYPES[content_type]
    if ext == ".aac":
        return len(head) >= 7 and head[0] == 0xFF and (head[1] & 0xF6) == 0xF0
    if ext == ".m4a":
        return len(head) >= 12 and head[4:8] == b"ftyp"
    return len(head) >= 12 and head[:4] == b"RIFF" and head[8:12] == b"WAVE"


# ---------------------------------------------------------------------------
# Where partial uploads wait
# ---------------------------------------------------------------------------

def uploads_dir() -> Path:
    override = os.environ.get("AGENDA_REMOTE_UPLOADS_DIR")
    folder = Path(override).expanduser() if override else db.DB_PATH.parent / "remote-uploads"
    folder.mkdir(parents=True, exist_ok=True)
    return folder


def _part(meeting_id: str) -> Path:
    return uploads_dir() / f"{meeting_id}.part"


def _manifest(meeting_id: str) -> Path:
    return uploads_dir() / f"{meeting_id}.json"


def _read_manifest(meeting_id: str) -> Optional[dict[str, Any]]:
    try:
        data = json.loads(_manifest(meeting_id).read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return None
    return data if isinstance(data, dict) else None


def _write_json(path: Path, data: dict[str, Any]) -> None:
    meetings._write_atomic(path, json.dumps(data, indent=2, ensure_ascii=False).encode("utf-8"))


def received(meeting_id: str) -> int:
    try:
        return _part(meeting_id).stat().st_size
    except OSError:
        return 0


def discard_upload(meeting_id: str) -> None:
    for path in (_part(meeting_id), _manifest(meeting_id)):
        try:
            path.unlink()
        except OSError:
            pass


def sweep_stale(now: Optional[float] = None) -> int:
    """Partial uploads nobody finished in STALE_UPLOAD_DAYS. The phone still
    has the recording and starts again if it comes back."""
    now = now or time.time()
    removed = 0
    override = os.environ.get("AGENDA_REMOTE_UPLOADS_DIR")
    folder = Path(override).expanduser() if override else db.DB_PATH.parent / "remote-uploads"
    try:
        children = list(folder.iterdir())
    except OSError:
        return 0
    for path in children:
        try:
            if now - path.stat().st_mtime > STALE_UPLOAD_DAYS * 86400:
                path.unlink()
                removed += 1
        except OSError:
            pass
    return removed


# ---------------------------------------------------------------------------
# State, as the phone sees it
# ---------------------------------------------------------------------------

def _row(conn: sqlite3.Connection, meeting_id: str) -> Optional[sqlite3.Row]:
    return conn.execute(
        "SELECT * FROM meetings WHERE external_id = ? AND source = ?", (meeting_id, SOURCE)
    ).fetchone()


def state(conn: sqlite3.Connection, meeting_id: str) -> dict[str, Any]:
    """{"state": unknown | uploading | filed | transcribed | removed, ...}.

    "filed": the Mac has the audio in its meetings folder and a row in its
    store; its meeting helper transcribes it next (on a Mac that can).
    "removed": deleted, trashed or shredded on the Mac: the phone stops
    sending it.
    """
    row = _row(conn, meeting_id)
    if row is not None:
        if row["shredded_at"] or row["trashed_at"]:
            return {"state": "removed"}
        out = {
            "state": "transcribed" if (row["transcript"] or "").strip() else "filed",
            "mac_meeting_id": int(row["id"]),
            "folder": Path(row["folder"] or "").name,
        }
        return out
    if meeting_store.was_removed(conn, meeting_id) or meeting_shred.is_shredded_external(conn, meeting_id) is not None:
        return {"state": "removed"}
    if _read_manifest(meeting_id) is not None:
        return {"state": "uploading", "received": received(meeting_id)}
    return {"state": "unknown"}


# ---------------------------------------------------------------------------
# 1. Declare
# ---------------------------------------------------------------------------

def start(conn: sqlite3.Connection, body: dict[str, Any], *, device: Optional[str]) -> dict[str, Any]:
    meeting_id = check_id(body.get("meeting_id"))
    content_type = check_type(body.get("content_type"))
    try:
        size = int(body.get("size"))
    except (TypeError, ValueError):
        raise Problem(422, "The recording's size is missing.")
    if size <= 0:
        raise Problem(422, "The recording is empty.")
    if size > MAX_AUDIO_BYTES:
        raise Problem(413, f"Recordings over {MAX_AUDIO_BYTES >> 20} MB can't be sent to this Mac.")
    sha = str(body.get("sha256") or "").strip().lower()
    if not _SHA256.match(sha):
        raise Problem(422, "The recording's SHA-256 is missing.")

    if body.get("resend") is True:
        # The person chose "Send again" for a meeting removed on this Mac.
        meeting_store.forget_removal(conn, meeting_id)
    current = state(conn, meeting_id)
    if current["state"] in ("filed", "transcribed", "removed"):
        return current

    manifest = _read_manifest(meeting_id)
    if manifest and (manifest.get("size") != size or manifest.get("sha256") != sha
                     or manifest.get("content_type") != content_type):
        # The phone's file changed (repaired after a crash): start over.
        discard_upload(meeting_id)
        manifest = None
    if manifest is None:
        need = size - received(meeting_id) + FREE_SPACE_MARGIN
        if shutil.disk_usage(uploads_dir()).free < need:
            raise Problem(507, "This Mac's disk is too full to take the recording.")
        _write_json(_manifest(meeting_id), {
            "meeting_id": meeting_id, "size": size, "sha256": sha, "content_type": content_type,
            "device": device, "started_upload_at": datetime.now(timezone.utc).isoformat(timespec="seconds"),
        })
        _part(meeting_id).touch()
    return {"state": "uploading", "received": received(meeting_id)}


# ---------------------------------------------------------------------------
# 2. Chunks
# ---------------------------------------------------------------------------

def chunk_target(meeting_id: str, offset: int, length: Optional[int]) -> tuple[Path, dict[str, Any]]:
    """Checks a chunk before its bytes are read: (the .part file, manifest)."""
    manifest = _read_manifest(meeting_id)
    if manifest is None:
        raise Problem(404, "Start this upload first.")
    have = received(meeting_id)
    if offset != have:
        raise Problem(409, "That isn't where the upload stopped.", received=have)
    if length is not None:
        if length > MAX_CHUNK_BYTES:
            raise Problem(413, f"Send the audio in pieces of at most {MAX_CHUNK_BYTES >> 20} MB.")
        if have + length > int(manifest["size"]):
            raise Problem(413, "That's more audio than the recording's declared size.")
    return _part(meeting_id), manifest


# ---------------------------------------------------------------------------
# 3. File it
# ---------------------------------------------------------------------------

def _clean_names(values: Any) -> list[str]:
    out: list[str] = []
    for value in values if isinstance(values, list) else []:
        name = " ".join(str(value or "").split())[:80]
        if name and name.lower() not in {n.lower() for n in out}:
            out.append(name)
    return out[:NAMES_MAX]


def _expected_speakers(value: Any) -> Optional[int]:
    return value if isinstance(value, int) and value in (1, 2) else None


def _started(value: Any) -> datetime:
    try:
        when = datetime.fromisoformat(str(value).replace("Z", "+00:00"))
    except (TypeError, ValueError):
        return datetime.now(timezone.utc)
    return when if when.tzinfo else when.replace(tzinfo=timezone.utc)


def _title(value: Any, attendees: list[str], when: datetime, expected: Optional[int]) -> str:
    """The typed title, else one made from the people, else the time (as the iPhone does)."""
    typed = " ".join(str(value or "").split())[:TITLE_MAX]
    if typed:
        return typed
    if attendees:
        return "Meeting with " + ", ".join(attendees)
    local = when.astimezone()
    return ("Note " if expected == 1 else "Meeting ") + f"{local:%b} {local.day}, {local:%H:%M}"


def _clock(seconds: float) -> str:
    seconds = max(0, int(seconds))
    return f"{seconds // 3600}:{seconds % 3600 // 60:02d}:{seconds % 60:02d}"


def pause_notes(pauses: Any) -> str:
    """Plain lines for the meeting's notes, one per pause on the phone."""
    reasons = {
        "call": "a phone call",
        "silenced": "another app used the microphone",
        "focus": "another app took the audio",
        "user": "paused on the phone",
    }
    stops = {
        "interrupted": "Recording stopped unexpectedly; the phone kept what it had.",
        "storage": "Recording stopped: the phone ran low on storage.",
    }
    lines = []
    for p in pauses if isinstance(pauses, list) else []:
        if not isinstance(p, dict):
            continue
        try:
            at = float(p.get("at_seconds") or 0)
            gap = float(p.get("gap_seconds") or 0)
        except (TypeError, ValueError):
            continue
        reason = str(p.get("reason") or "")
        if reason in stops:
            # These end the recording rather than pause it.
            lines.append(f"[{_clock(at)}] {stops[reason]}")
            continue
        why = reasons.get(reason, "paused")
        gap_text = f", for {_clock(gap)}" if gap >= 1 else ""
        lines.append(f"[{_clock(at)}] Recording paused: {why}{gap_text}.")
    return "\n".join(lines[:200])


def _project(conn: sqlite3.Connection, stable: Any) -> Optional[sqlite3.Row]:
    if not isinstance(stable, str) or not stable.strip():
        return None
    return conn.execute(
        "SELECT * FROM projects WHERE stable_uuid = ? AND sync_deleted_at IS NULL", (stable.strip(),)
    ).fetchone()


def _project_ids(conn: sqlite3.Connection, body: dict[str, Any]) -> list[int]:
    stables = [body.get("project_stable_id")]
    more = body.get("more_project_stable_ids")
    if isinstance(more, list):
        stables += more[:20]
    out = []
    for stable in stables:
        row = _project(conn, stable)
        if row is not None and int(row["id"]) not in out:
            out.append(int(row["id"]))
    return out


def _sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for block in iter(lambda: handle.read(1 << 20), b""):
            digest.update(block)
    return digest.hexdigest()


def finish(conn: sqlite3.Connection, body: dict[str, Any], *, device: Optional[str]) -> dict[str, Any]:
    """Files the uploaded recording (idempotent: a repeat answers with the
    meeting already filed). Returns {"state", "mac_meeting_id", "folder",
    "created"}."""
    meeting_id = check_id(body.get("meeting_id"))
    current = state(conn, meeting_id)
    if current["state"] in ("filed", "transcribed", "removed"):
        return {**current, "created": False}
    manifest = _read_manifest(meeting_id)
    if manifest is None:
        raise Problem(404, "Start this upload first.")
    part = _part(meeting_id)
    have = received(meeting_id)
    if have != int(manifest["size"]):
        raise Problem(409, "The upload isn't complete yet.", received=have)
    with part.open("rb") as handle:
        head = handle.read(16)
    if _sha256(part) != manifest["sha256"] or not looks_like(manifest["content_type"], head):
        # Corrupted on the way: start over (the phone still has it).
        discard_upload(meeting_id)
        raise Problem(409, "The audio didn't arrive intact. The phone sends it again.", received=0)

    expected = _expected_speakers(body.get("expected_speakers"))
    attendees = [] if expected == 1 else _clean_names(body.get("attendees"))
    when = _started(body.get("started_at"))
    title = _title(body.get("title"), attendees, when, expected)
    try:
        duration = max(0.0, float(body.get("duration_seconds") or 0))
    except (TypeError, ValueError):
        duration = 0.0

    root = meetings.default_base()
    try:
        folder = meeting_drop.create_folder(root, title, when.astimezone().replace(tzinfo=None))
    except OSError as exc:
        raise Problem(507, f"Couldn't make a folder for the meeting in {root}: {exc}")
    ext = CONTENT_TYPES[manifest["content_type"]]
    audio = folder / f"{AUDIO_FILE_STEM}{ext}"
    try:
        shutil.move(str(part), str(audio))
        details = {
            "meetingID": meeting_id,
            "recordedOn": SOURCE,
            "device": device,
            "title": title,
            "startedAt": when.astimezone(timezone.utc).isoformat(timespec="seconds").replace("+00:00", "Z"),
            "durationSeconds": duration,
            "attendees": attendees,
            "expectedSpeakers": expected,
            "projectStableID": body.get("project_stable_id") if isinstance(body.get("project_stable_id"), str) else None,
            "sensitive": body.get("sensitive") is True,
            "pauses": body.get("pauses") if isinstance(body.get("pauses"), list) else [],
            "audioFile": audio.name,
            "audioSha256": manifest["sha256"],
            "audioBytes": int(manifest["size"]),
        }
        _write_json(folder / DETAILS_FILE, details)
    except OSError as exc:
        raise Problem(507, f"Couldn't write the meeting's files to {folder}: {exc}")

    row_id = meeting_store.create(
        conn,
        title=title,
        started_at=when.astimezone().isoformat(timespec="seconds"),
        duration_seconds=duration,
        source=SOURCE,
        folder=str(folder),
        notes_text=pause_notes(body.get("pauses")),
        participants=[{"name": n, "seconds": 0, "words": 0} for n in attendees],
        files=[
            {"path": audio.name, "kind": "audio", "size": int(manifest["size"])},
            {"path": DETAILS_FILE, "kind": "file", "size": None},
        ],
        external_id=meeting_id,
    )
    discard_upload(meeting_id)
    projects = _project_ids(conn, body)
    for project_id in projects:
        meeting_store.set_tag(conn, row_id, project_id, "tagged", source="phone")
    if body.get("sensitive") is True:
        meeting_store.set_sensitive(conn, row_id, True)
    meeting_store.refresh_suggestions(conn, row_id, auto_tag=not projects)
    return {"state": "filed", "mac_meeting_id": row_id, "folder": folder.name, "created": True}


# ---------------------------------------------------------------------------
# 5. Details changed on the phone after filing
# ---------------------------------------------------------------------------

def update_details(conn: sqlite3.Connection, body: dict[str, Any]) -> dict[str, Any]:
    meeting_id = check_id(body.get("meeting_id"))
    row = _row(conn, meeting_id)
    if row is None:
        raise Problem(404, "That meeting isn't filed on this Mac yet.")
    if row["shredded_at"] or row["trashed_at"]:
        return {"state": "removed"}
    expected = _expected_speakers(body.get("expected_speakers"))
    attendees = [] if expected == 1 else _clean_names(body.get("attendees"))
    when = _started(row["started_at"])
    fields: dict[str, Any] = {"title": _title(body.get("title"), attendees, when, expected)}
    if not (row["transcript"] or "").strip():
        # Before transcription the people are the phone's list; after it,
        # the speakers come from the transcript and the list is added to.
        fields["participants"] = [{"name": n, "seconds": 0, "words": 0} for n in attendees]
    else:
        people = meeting_store._loads(row["participants_json"], [])
        named = {p.get("name") for p in people if isinstance(p, dict)}
        fields["participants"] = people + [
            {"name": n, "seconds": 0, "words": 0} for n in attendees if n not in named
        ]
    meeting_store.update_content(conn, int(row["id"]), **fields)
    # A project chosen on the phone is added; a tag set or removed on the
    # Mac stays as it is (as an iPhone re-send does).
    settled = {
        int(r["project_id"]) for r in conn.execute(
            "SELECT project_id FROM meeting_projects WHERE meeting_id = ? AND status != 'suggested'", (row["id"],)
        )
    }
    for project_id in _project_ids(conn, body):
        if project_id not in settled:
            meeting_store.set_tag(conn, int(row["id"]), project_id, "tagged", source="phone")
    if isinstance(body.get("sensitive"), bool):
        details_path = Path(row["folder"] or "") / DETAILS_FILE
        try:
            details = json.loads(details_path.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            details = {}
        change = meetings.sensitive_change(details.get("sensitive") if isinstance(details, dict) else None,
                                           body["sensitive"])
        if change is not None:
            meeting_store.set_sensitive(conn, int(row["id"]), change)
        if isinstance(details, dict) and details_path.parent.is_dir():
            details.update({"sensitive": body["sensitive"], "title": fields["title"], "attendees": attendees,
                            "expectedSpeakers": expected})
            try:
                _write_json(details_path, details)
            except OSError:
                pass
    return state(conn, meeting_id)


# ---------------------------------------------------------------------------
# For the Mac's meeting helper (meeting_store.pending_transcriptions)
# ---------------------------------------------------------------------------

def folder_details(folder: Path) -> dict[str, Any]:
    try:
        data = json.loads((folder / DETAILS_FILE).read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return {}
    return data if isinstance(data, dict) else {}
