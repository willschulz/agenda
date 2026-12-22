"""Meetings in the Agenda database, tagged with the projects they concern.

A meeting row holds what was said (transcript, notes, chat as text), who
was there, the on-device summary, and the review an agent records after
going through the meeting with the user (summary, what was discussed,
decisions, ideas, action items). The original files stay on disk in one
folder per meeting under the meetings folder (see ``meetings.default_base``);
``folder`` points at it.

Projects attach to a meeting like tags, many per meeting
(``meeting_projects``). A row's status is ``tagged`` (it belongs to that
project), ``suggested`` (Agenda's guess, not yet accepted) or ``dismissed``
(the user said no; it isn't suggested again).

Meetings stay on this Mac: they aren't part of iCloud sync.
"""

from __future__ import annotations

import hashlib
import json
import math
import re
import sqlite3
import uuid
from collections import Counter
from datetime import datetime, timedelta, timezone
from pathlib import Path
from typing import Any, Iterable, Optional

STATUSES = ("tagged", "suggested", "dismissed")
REVIEW_STATUSES = ("new", "reviewed")
LIST_FIELDS = ("discussed", "decisions", "ideas", "action_items", "open_questions")
MAX_SUGGESTIONS = 5
# A guess is applied without asking only when it clearly stands out.
AUTO_TAG_SHARE = 0.55
AUTO_TAG_MIN_SCORE = 0.08

SCHEMA_SQL = """
CREATE TABLE IF NOT EXISTS meetings (
  id                 INTEGER PRIMARY KEY AUTOINCREMENT,
  stable_uuid        TEXT    NOT NULL UNIQUE,
  external_id        TEXT    UNIQUE,
  title              TEXT    NOT NULL,
  started_at         TEXT    NOT NULL,
  duration_seconds   REAL    NOT NULL DEFAULT 0,
  source             TEXT    NOT NULL DEFAULT 'files',
  folder             TEXT    NOT NULL DEFAULT '',
  transcript         TEXT    NOT NULL DEFAULT '',
  notes_text         TEXT    NOT NULL DEFAULT '',
  chat_text          TEXT    NOT NULL DEFAULT '',
  participants_json  TEXT    NOT NULL DEFAULT '[]',
  files_json         TEXT    NOT NULL DEFAULT '[]',
  auto_summary       TEXT    NOT NULL DEFAULT '',
  auto_summary_status TEXT   NOT NULL DEFAULT '',
  summary            TEXT    NOT NULL DEFAULT '',
  review_json        TEXT    NOT NULL DEFAULT '{}',
  review_status      TEXT    NOT NULL DEFAULT 'new',
  reviewed_at        TEXT,
  created_at         TEXT    NOT NULL,
  updated_at         TEXT    NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_meetings_started ON meetings(started_at);

CREATE TABLE IF NOT EXISTS meeting_projects (
  meeting_id  INTEGER NOT NULL REFERENCES meetings(id) ON DELETE CASCADE,
  project_id  INTEGER NOT NULL REFERENCES projects(id) ON DELETE CASCADE,
  status      TEXT    NOT NULL DEFAULT 'tagged',
  score       REAL,
  source      TEXT    NOT NULL DEFAULT 'user',
  created_at  TEXT    NOT NULL,
  updated_at  TEXT    NOT NULL,
  PRIMARY KEY (meeting_id, project_id)
);
CREATE INDEX IF NOT EXISTS idx_meeting_projects_project
  ON meeting_projects(project_id, status);
"""


# Columns added after the first version of the table (additive only).
LATER_COLUMNS = {
    "frames_json": "TEXT NOT NULL DEFAULT '[]'",
    "video_json": "TEXT NOT NULL DEFAULT '{}'",
    "transcript_original": "TEXT",
    "notes_original": "TEXT",
    "chat_original": "TEXT",
    # Recordings of one meeting made on several devices share a session id
    # (one device started recording, the others joined it).
    "session_id": "TEXT",
    # Set while a meeting is in Agenda's trash: it is hidden everywhere,
    # can be restored, and is removed for good after TRASH_KEEP_DAYS.
    "trashed_at": "TEXT",
    # Set while the user has marked the meeting sensitive (Labs switch
    # sensitive_meetings): its review stays on their own board. Cleared,
    # never deleted with anything, when they unmark it.
    "sensitive_at": "TEXT",
}
TRASH_KEEP_DAYS = 30
VIDEO_EXTS = {".mp4", ".mov", ".m4v"}
VIDEO_KEEP_DAYS = 30
SCREEN_TEXT_CHARS = 400


def migrate(conn: sqlite3.Connection) -> None:
    conn.executescript(SCHEMA_SQL)
    # Phone meetings the user removed from Agenda: their folders stay on
    # disk, so the startup backfill must not bring them back.
    conn.execute(
        "CREATE TABLE IF NOT EXISTS meetings_removed ("
        "external_id TEXT PRIMARY KEY, removed_at TEXT NOT NULL)"
    )
    # One combined transcript per group of recordings of the same meeting
    # (see combine_groups); written by the Mac app's meeting helper.
    conn.execute(
        "CREATE TABLE IF NOT EXISTS meeting_combined ("
        "group_key TEXT PRIMARY KEY, meeting_ids_json TEXT NOT NULL, "
        "stamp TEXT NOT NULL, combined_json TEXT NOT NULL, markdown TEXT NOT NULL, "
        "updated_at TEXT NOT NULL)"
    )
    have = {r[1] for r in conn.execute("PRAGMA table_info(meetings)").fetchall()}
    for name, decl in LATER_COLUMNS.items():
        if name not in have:
            conn.execute(f"ALTER TABLE meetings ADD COLUMN {name} {decl}")
    _migrate_glossary(conn)


# The corrections reviews made ("wrong" heard, "right" meant), one row per
# pair and meeting with how many times it was fixed there. They outlive
# the transcripts they came from, so a meeting whose raw transcript is gone
# still teaches later reviews (see known_corrections).
GLOSSARY_SQL = """
CREATE TABLE IF NOT EXISTS meeting_glossary (
  wrong       TEXT    NOT NULL,
  right       TEXT    NOT NULL,
  meeting_id  INTEGER NOT NULL,
  count       INTEGER NOT NULL DEFAULT 0,
  created_at  TEXT    NOT NULL,
  updated_at  TEXT    NOT NULL,
  PRIMARY KEY (wrong, right, meeting_id)
)
"""


def _migrate_glossary(conn: sqlite3.Connection) -> None:
    existed = conn.execute(
        "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'meeting_glossary'"
    ).fetchone()
    conn.execute(GLOSSARY_SQL)
    if existed:
        return
    # First run: copy the corrections earlier reviews listed on their meetings.
    for row in conn.execute(
        "SELECT id, review_json FROM meetings WHERE review_json LIKE '%corrections%'"
    ).fetchall():
        for item in _loads(row["review_json"], {}).get("corrections", []):
            m = _CORRECTION_RE.match(str(item))
            if m:
                _add_to_glossary(conn, int(row["id"]), m["src"].strip(), m["dst"].strip(), int(m["n"]))


def _add_to_glossary(conn: sqlite3.Connection, meeting_id: int, wrong: str, right: str, count: int) -> None:
    if not wrong:
        return
    now = _now()
    conn.execute(
        "INSERT INTO meeting_glossary (wrong, right, meeting_id, count, created_at, updated_at) "
        "VALUES (?, ?, ?, ?, ?, ?) ON CONFLICT (wrong, right, meeting_id) DO UPDATE SET "
        "count = meeting_glossary.count + excluded.count, updated_at = excluded.updated_at",
        (wrong, right, meeting_id, max(0, count), now, now),
    )


def glossary(conn: sqlite3.Connection) -> list[dict[str, Any]]:
    """Every correction reviews have made: wrong, right, count, source meeting."""
    return [
        {"from": r["wrong"], "to": r["right"], "count": int(r["count"]), "meeting_id": int(r["meeting_id"])}
        for r in conn.execute(
            "SELECT * FROM meeting_glossary ORDER BY lower(right), lower(wrong), meeting_id"
        ).fetchall()
    ]


# ---------------------------------------------------------------------------
# Sensitive meetings (Labs switch, docs/features/sensitive_meetings.md)
# ---------------------------------------------------------------------------

SENSITIVE_FEATURE = "sensitive_meetings"


def sensitive_enabled(conn: sqlite3.Connection) -> bool:
    """Whether the Sensitive meetings switch is on: it offers marking.
    A mark is the user's decision about that meeting, so it holds whatever
    the switch says: with the switch off, marked meetings stay sensitive
    (and can be unmarked one by one) and unmarked ones look as before."""
    import features  # local: features is a leaf module, keep imports one-way
    try:
        return features.effective_value(conn, SENSITIVE_FEATURE) is True
    except sqlite3.OperationalError:  # a bare test database without feature_flags
        return False


def sensitive_ids(conn: sqlite3.Connection, links: dict[int, list[int]]) -> set[int]:
    """Meetings that count as sensitive: marked themselves, or another
    recording of the same meeting is (a recording that arrives after the
    mark is covered too)."""
    marked = {
        int(r[0]) for r in conn.execute("SELECT id FROM meetings WHERE sensitive_at IS NOT NULL")
    }
    out = set(marked)
    for m in marked:
        out.update(links.get(m, []))
    return out


def set_sensitive(conn: sqlite3.Connection, meeting_id: int, sensitive: bool) -> list[int]:
    """Mark or unmark a meeting and every other recording of it. Only the
    mark changes: nothing is deleted. Returns the ids changed."""
    links = overlaps(conn)
    ids = sorted({meeting_id, *links.get(meeting_id, [])})
    now = _now()
    marks = ",".join("?" * len(ids))
    with conn:
        if sensitive:
            conn.execute(
                f"UPDATE meetings SET sensitive_at = COALESCE(sensitive_at, ?) WHERE id IN ({marks})",
                (now, *ids),
            )
        else:
            conn.execute(f"UPDATE meetings SET sensitive_at = NULL WHERE id IN ({marks})", ids)
    return ids


def _now() -> str:
    return datetime.now(timezone.utc).replace(microsecond=0).isoformat()


def _loads(value: Any, default: Any) -> Any:
    try:
        parsed = json.loads(value or "")
    except (TypeError, ValueError):
        return default
    return parsed if isinstance(parsed, type(default)) else default


# ---------------------------------------------------------------------------
# Rows
# ---------------------------------------------------------------------------

def create(
    conn: sqlite3.Connection,
    *,
    title: str,
    started_at: str,
    duration_seconds: float = 0.0,
    source: str = "files",
    folder: str = "",
    transcript: str = "",
    notes_text: str = "",
    chat_text: str = "",
    participants: Optional[list[dict[str, Any]]] = None,
    files: Optional[list[dict[str, Any]]] = None,
    external_id: Optional[str] = None,
    session_id: Optional[str] = None,
) -> int:
    now = _now()
    cur = conn.execute(
        """
        INSERT INTO meetings (
            stable_uuid, external_id, title, started_at, duration_seconds,
            source, folder, transcript, notes_text, chat_text,
            participants_json, files_json, created_at, updated_at
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        """,
        (
            str(uuid.uuid4()),
            external_id,
            title.strip() or "Meeting",
            started_at,
            float(duration_seconds or 0),
            source,
            folder,
            transcript,
            notes_text,
            chat_text,
            json.dumps(participants or []),
            json.dumps(files or []),
            now,
            now,
        ),
    )
    meeting_id = int(cur.lastrowid)
    if session_id:
        conn.execute("UPDATE meetings SET session_id = ? WHERE id = ?", (session_id, meeting_id))
    return meeting_id


def update_content(conn: sqlite3.Connection, meeting_id: int, **fields: Any) -> None:
    """Replace stored content fields (used when a phone re-sends a meeting)."""
    allowed = {
        "title", "started_at", "duration_seconds", "folder", "transcript",
        "notes_text", "chat_text", "session_id",
    }
    sets, values = [], []
    for key, value in fields.items():
        if key in allowed:
            sets.append(f"{key} = ?")
            values.append(value)
        elif key in ("participants", "files"):
            sets.append(f"{key}_json = ?")
            values.append(json.dumps(value or []))
    if not sets:
        return
    sets.append("updated_at = ?")
    values.append(_now())
    conn.execute(
        f"UPDATE meetings SET {', '.join(sets)} WHERE id = ?", (*values, meeting_id)
    )


def find_external(conn: sqlite3.Connection, external_id: str) -> Optional[int]:
    row = conn.execute(
        "SELECT id FROM meetings WHERE external_id = ?", (external_id,)
    ).fetchone()
    return int(row["id"]) if row else None


def set_auto_summary(
    conn: sqlite3.Connection, meeting_id: int, summary: str, status: str
) -> None:
    conn.execute(
        "UPDATE meetings SET auto_summary = ?, auto_summary_status = ?, updated_at = ? "
        "WHERE id = ?",
        (summary or "", status, _now(), meeting_id),
    )


def record_review(
    conn: sqlite3.Connection, meeting_id: int, payload: dict[str, Any]
) -> None:
    """Store an agent's review. Lists replace the stored ones when given."""
    row = conn.execute(
        "SELECT review_json, summary, title FROM meetings WHERE id = ?", (meeting_id,)
    ).fetchone()
    if row is None:
        raise KeyError(meeting_id)
    review = _loads(row["review_json"], {})
    for key in LIST_FIELDS:
        if key in payload and payload[key] is not None:
            review[key] = list(payload[key])
    summary = payload.get("summary")
    title = payload.get("title")
    status = payload.get("review_status")
    now = _now()
    sets = ["review_json = ?", "updated_at = ?"]
    values: list[Any] = [json.dumps(review, ensure_ascii=False), now]
    if summary is not None:
        sets.append("summary = ?")
        values.append(summary.strip())
    if title:
        sets.append("title = ?")
        values.append(title.strip())
    if status in REVIEW_STATUSES:
        sets.append("review_status = ?")
        values.append(status)
        sets.append("reviewed_at = ?")
        values.append(now if status == "reviewed" else None)
    conn.execute(f"UPDATE meetings SET {', '.join(sets)} WHERE id = ?", (*values, meeting_id))
    if status in REVIEW_STATUSES:
        # Recordings of one meeting on several devices are reviewed together.
        conn.execute(
            "UPDATE meetings SET review_status = ?, reviewed_at = ?, updated_at = ? "
            "WHERE session_id IS NOT NULL AND session_id = "
            "(SELECT session_id FROM meetings WHERE id = ?) AND id != ?",
            (status, now if status == "reviewed" else None, now, meeting_id, meeting_id),
        )


# ---------------------------------------------------------------------------
# Meetings waiting for their post-meeting review
# ---------------------------------------------------------------------------

# Dropped meeting folders (e.g. Zoom's) have the most reliable speaker
# labels, so one of them is the meeting's main recording when present.
SOURCE_LABELS = {"iphone": "iPhone", "mac": "Mac", "files": "a meeting folder", "android": "Android phone"}


def review_prompt(meeting: dict[str, Any], sources: list[str], *, sensitive: bool = False) -> str:
    """What to hand an agent so it runs the post-meeting review. The steps
    themselves come from the MCP server's start_meeting_review, so the
    prompt stays short and always follows the current workflow."""
    when = ""
    started = meeting.get("started_at") or ""
    try:
        when = datetime.fromisoformat(started).strftime("%b %-d, %-I:%M %p")
    except ValueError:
        when = started[:16]
    recorded = " and ".join(sources)
    return (
        f"Run Agenda's post-meeting review of meeting M{meeting['id']} "
        f"(\"{meeting.get('title') or 'Untitled'}\", {when}"
        + (f", recorded on {recorded}" if recorded else "")
        + ").\n\n"
        f"Call the Agenda MCP tool start_meeting_review with meeting_id {meeting['id']} "
        "and follow the workflow it returns, step by step: read everything first, "
        "correct the transcript, ask me about anything ambiguous before writing, "
        "then show me the draft (projects, decisions, ideas, action items, lab notes) "
        "and apply only what I approve. Nothing from the meeting should be dropped.\n\n"
        + ("This meeting is marked sensitive: keep the review on my own Agenda board. "
           "No summary page, no publishing or share links, and nothing sent to anyone else.\n\n"
           if sensitive else "")
        + "If you don't have Agenda's MCP tools, say so and stop."
    )


def _recording_groups(rows: dict[int, Any], links: dict[int, list[int]]) -> list[list[int]]:
    """``rows``' ids split into meetings, newest first: recordings linked by
    session or overlapping time (directly or through each other) are one."""
    seen: set[int] = set()
    groups = []
    for r in sorted(rows.values(), key=lambda r: (r["started_at"] or "", r["id"]), reverse=True):
        start = int(r["id"])
        if start in seen:
            continue
        members, todo = [], [start]
        while todo:
            m = todo.pop()
            if m in seen or m not in rows:
                continue
            seen.add(m)
            members.append(m)
            todo.extend(links.get(m, []))
        groups.append(members)
    return groups


def reviewed_with(
    conn: sqlite3.Connection, links: Optional[dict[int, list[int]]] = None
) -> dict[int, dict[str, Any]]:
    """Meetings not marked reviewed themselves whose meeting was reviewed
    through another recording of it (another device, or a Zoom drop that
    arrived after the review): id -> that recording's id and reviewed_at.

    Derived when read, so a recording added after the review, or linked to
    the others only once it was transcribed, counts as reviewed with no
    write, and un-reviewing the reviewed one un-reviews it too."""
    rows = {
        int(r["id"]): r for r in conn.execute(
            "SELECT id, started_at, review_status, reviewed_at FROM meetings WHERE trashed_at IS NULL"
        ).fetchall()
    }
    out: dict[int, dict[str, Any]] = {}
    for members in _recording_groups(rows, overlaps(conn) if links is None else links):
        done = sorted(
            (rows[m] for m in members if rows[m]["review_status"] == "reviewed"),
            key=lambda r: (r["reviewed_at"] or "", r["id"]),
        )
        if not done:
            continue
        for m in members:
            if rows[m]["review_status"] != "reviewed":
                out[m] = {"meeting_id": int(done[-1]["id"]), "reviewed_at": done[-1]["reviewed_at"]}
    return out


def _apply_group_review(d: dict[str, Any], via: dict[int, dict[str, Any]]) -> dict[str, Any]:
    """Shows a meeting reviewed through another of its recordings as reviewed."""
    other = via.get(d["id"])
    if other:
        d["review_status"] = "reviewed"
        d["reviewed_at"] = d.get("reviewed_at") or other["reviewed_at"]
        d["reviewed_with"] = other["meeting_id"]
    return d


def pending_reviews(conn: sqlite3.Connection, limit: int = 20) -> list[dict[str, Any]]:
    """Unreviewed meetings, newest first, each once: recordings of the same
    meeting (another device, or Zoom) are one entry, and the whole meeting
    counts as reviewed once any of its recordings is. A dropped recording
    still waiting for its transcript isn't ready to review: until it has
    one, its time isn't known well enough to tell which meeting it is."""
    waiting = {p["meeting_id"] for p in pending_transcriptions(conn)}
    rows = {
        int(r["id"]): r for r in conn.execute(
            "SELECT id, title, started_at, duration_seconds, source, review_status FROM meetings "
            "WHERE trashed_at IS NULL AND shredded_at IS NULL"
        ).fetchall()
    }
    links = overlaps(conn)
    sensitive = sensitive_ids(conn, links)
    every = sensitive_enabled(conn)
    out = []
    for members in _recording_groups(rows, links):
        start = members[0]
        if any(rows[m]["review_status"] == "reviewed" for m in members):
            continue
        members = sorted(m for m in members if m not in waiting)
        if not members:
            continue
        if start not in members:
            start = max(members, key=lambda m: (rows[m]["started_at"] or "", m))
        primary = next((m for m in members if rows[m]["source"] == "files"), None)
        if primary is None and len(members) > 1:
            combined = combined_for(conn, start)
            primary = combined and combined.get("primary_meeting_id")
        primary = primary or start
        sources = []
        for m in members:
            label = SOURCE_LABELS.get(rows[m]["source"] or "", rows[m]["source"] or "")
            if label and label not in sources:
                sources.append(label)
        main = dict(rows[primary])
        entry = {
            "meeting_id": primary,
            "meeting_ids": members,
            "title": main["title"],
            "started_at": main["started_at"],
            "duration_seconds": max((rows[m]["duration_seconds"] or 0) for m in members),
            "sources": sources,
        }
        marked = any(m in sensitive for m in members)
        if every or marked:
            entry["sensitive"] = marked
        entry["prompt"] = review_prompt(main, sources, sensitive=marked)
        out.append(entry)
        if len(out) >= limit:
            break
    return out


def delete(conn: sqlite3.Connection, meeting_id: int) -> bool:
    row = conn.execute("SELECT external_id FROM meetings WHERE id = ?", (meeting_id,)).fetchone()
    if row is None:
        return False
    if row["external_id"]:
        conn.execute(
            "INSERT OR REPLACE INTO meetings_removed (external_id, removed_at) VALUES (?, ?)",
            (row["external_id"], _now()),
        )
    conn.execute("DELETE FROM meetings WHERE id = ?", (meeting_id,))
    return True


def trash(conn: sqlite3.Connection, meeting_id: int) -> bool:
    """Move a meeting to Agenda's trash (restorable for TRASH_KEEP_DAYS)."""
    now = _now()
    cur = conn.execute(
        "UPDATE meetings SET trashed_at = ?, updated_at = ? WHERE id = ? AND trashed_at IS NULL",
        (now, now, meeting_id),
    )
    return cur.rowcount > 0 or conn.execute(
        "SELECT 1 FROM meetings WHERE id = ?", (meeting_id,)
    ).fetchone() is not None


def restore(conn: sqlite3.Connection, meeting_id: int) -> bool:
    cur = conn.execute(
        "UPDATE meetings SET trashed_at = NULL, updated_at = ? WHERE id = ?",
        (_now(), meeting_id),
    )
    return cur.rowcount > 0


def trashed(conn: sqlite3.Connection, now: Optional[datetime] = None) -> list[dict[str, Any]]:
    """Meetings in the trash, most recently trashed first, with the date
    each is removed for good."""
    now = now or datetime.now(timezone.utc)
    out = []
    for r in conn.execute(
        "SELECT id, title, started_at, duration_seconds, source, trashed_at FROM meetings "
        "WHERE trashed_at IS NOT NULL AND shredded_at IS NULL ORDER BY trashed_at DESC, id DESC"
    ).fetchall():
        until = datetime.fromisoformat(r["trashed_at"]) + timedelta(days=TRASH_KEEP_DAYS)
        out.append({
            "id": int(r["id"]),
            "title": r["title"],
            "started_at": r["started_at"],
            "duration_seconds": r["duration_seconds"],
            "source": r["source"],
            "trashed_at": r["trashed_at"],
            "removed_after": until.replace(microsecond=0).isoformat(),
            "days_left": max(0, math.ceil((until - now).total_seconds() / 86400)),
        })
    return out


def trash_due(conn: sqlite3.Connection, now: Optional[datetime] = None) -> list[dict[str, Any]]:
    """Trashed meetings past TRASH_KEEP_DAYS: id and folder."""
    now = now or datetime.now(timezone.utc)
    cutoff = (now - timedelta(days=TRASH_KEEP_DAYS)).replace(microsecond=0).isoformat()
    return [
        {"id": int(r["id"]), "folder": r["folder"]}
        for r in conn.execute(
            "SELECT id, folder FROM meetings WHERE trashed_at IS NOT NULL AND shredded_at IS NULL "
            "AND trashed_at <= ?",
            (cutoff,),
        ).fetchall()
    ]


def was_removed(conn: sqlite3.Connection, external_id: str) -> bool:
    return conn.execute(
        "SELECT 1 FROM meetings_removed WHERE external_id = ?", (external_id,)
    ).fetchone() is not None


def forget_removal(conn: sqlite3.Connection, external_id: str) -> None:
    conn.execute("DELETE FROM meetings_removed WHERE external_id = ?", (external_id,))


# ---------------------------------------------------------------------------
# Tags
# ---------------------------------------------------------------------------

def set_tag(
    conn: sqlite3.Connection,
    meeting_id: int,
    project_id: int,
    status: str,
    *,
    score: Optional[float] = None,
    source: str = "user",
) -> None:
    if status not in STATUSES:
        raise ValueError(f"status must be one of {', '.join(STATUSES)}")
    now = _now()
    conn.execute(
        """
        INSERT INTO meeting_projects
            (meeting_id, project_id, status, score, source, created_at, updated_at)
        VALUES (?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT (meeting_id, project_id) DO UPDATE SET
            status = excluded.status,
            score = COALESCE(excluded.score, meeting_projects.score),
            source = excluded.source,
            updated_at = excluded.updated_at
        """,
        (meeting_id, project_id, status, score, source, now, now),
    )


def tags(conn: sqlite3.Connection, meeting_ids: Iterable[int]) -> dict[int, list[dict[str, Any]]]:
    ids = list(meeting_ids)
    out: dict[int, list[dict[str, Any]]] = {i: [] for i in ids}
    if not ids:
        return out
    marks = ",".join("?" * len(ids))
    rows = conn.execute(
        f"""
        SELECT mp.meeting_id, mp.project_id, mp.status, mp.score, mp.source,
               p.name, p.archived
        FROM meeting_projects mp JOIN projects p ON p.id = mp.project_id
        WHERE mp.meeting_id IN ({marks}) AND p.sync_deleted_at IS NULL
        ORDER BY CASE mp.status WHEN 'tagged' THEN 0 WHEN 'suggested' THEN 1 ELSE 2 END,
                 COALESCE(mp.score, 0) DESC, p.name
        """,
        ids,
    ).fetchall()
    for r in rows:
        out[int(r["meeting_id"])].append(
            {
                "project_id": int(r["project_id"]),
                "name": r["name"],
                "status": r["status"],
                "score": r["score"],
                "source": r["source"],
            }
        )
    return out


# ---------------------------------------------------------------------------
# Reading
# ---------------------------------------------------------------------------

def _row_to_dict(row: sqlite3.Row, tag_rows: list[dict[str, Any]], full: bool) -> dict[str, Any]:
    review = _loads(row["review_json"], {})
    d: dict[str, Any] = {
        "id": int(row["id"]),
        "stable_id": row["stable_uuid"],
        "title": row["title"],
        "started_at": row["started_at"],
        "duration_seconds": row["duration_seconds"],
        "source": row["source"],
        "session_id": row["session_id"] if "session_id" in row.keys() else None,
        "trashed_at": row["trashed_at"] if "trashed_at" in row.keys() else None,
        "folder": row["folder"],
        "participants": _loads(row["participants_json"], []),
        "review_status": row["review_status"],
        "reviewed_at": row["reviewed_at"],
        "summary": row["summary"] or "",
        "auto_summary": row["auto_summary"] or "",
        "auto_summary_status": row["auto_summary_status"] or "",
        "projects": [t for t in tag_rows if t["status"] == "tagged"],
        "suggestions": [t for t in tag_rows if t["status"] == "suggested"],
        "has_transcript": bool(row["transcript"]),
        "shredded_at": row["shredded_at"] if "shredded_at" in row.keys() else None,
        "shred": _loads(row["shred_json"], {}) if "shred_json" in row.keys() else {},
        "created_at": row["created_at"],
        "updated_at": row["updated_at"],
    }
    for key in LIST_FIELDS:
        d[key] = review.get(key, [])
    d["corrections_applied"] = review.get("corrections", [])
    d["frames"] = _loads(row["frames_json"], [])
    d["video"] = _loads(row["video_json"], {})
    if full:
        d["dismissed"] = [t for t in tag_rows if t["status"] == "dismissed"]
        d["transcript"] = row["transcript"]
        d["notes_text"] = row["notes_text"]
        d["chat_text"] = row["chat_text"]
        d["files"] = _loads(row["files_json"], [])
        d["screens"] = screens(d["frames"])
        d["has_original"] = row["transcript_original"] is not None or row["notes_original"] is not None \
            or row["chat_original"] is not None
    return d


def get(conn: sqlite3.Connection, meeting_id: int, *, full: bool = True) -> Optional[dict[str, Any]]:
    row = conn.execute("SELECT * FROM meetings WHERE id = ?", (meeting_id,)).fetchone()
    if row is None:
        return None
    d = _row_to_dict(row, tags(conn, [meeting_id])[meeting_id], full)
    links = overlaps(conn)
    d["overlaps"] = links.get(d["id"], [])
    _apply_group_review(d, reviewed_with(conn, links))
    marked = d["id"] in sensitive_ids(conn, links)
    if marked or sensitive_enabled(conn):
        d["sensitive"] = marked
    if full:
        said = "\n".join(row[k] or "" for k in ("transcript", "notes_text", "chat_text"))
        d["known_corrections"] = known_corrections(conn, meeting_id, said)
        d["possible_corrections"] = possible_corrections(conn, meeting_id, said)
    return d


_CORRECTION_RE = re.compile(r"^(?P<src>.+) → (?P<dst>.*) \((?P<n>\d+)×\)$")


def known_corrections(
    conn: sqlite3.Connection, meeting_id: int, text: str, *, limit: int = 40
) -> list[dict[str, Any]]:
    """Fixes made in earlier meeting reviews that would apply here again.

    The recognizer mishears the same names and terms meeting after meeting
    (and Apple's on-device speech models ignore vocabulary hints), so each
    review's corrections are the best glossary there is. Read from
    ``meeting_glossary``, so they don't depend on the earlier meetings'
    transcripts still existing. Returns those whose wrong form occurs in
    ``text`` (whole word, any case, not already the right form) and whose
    right form is a name or term (has a capital or a digit), newest meeting
    first: suggestions for the reviewer, never applied automatically.
    """
    if not text:
        return []
    rows = conn.execute(
        "SELECT g.wrong, g.right, g.meeting_id FROM meeting_glossary g "
        "LEFT JOIN meetings m ON m.id = g.meeting_id "
        "WHERE g.meeting_id != ? AND m.trashed_at IS NULL "
        "ORDER BY COALESCE(m.started_at, g.created_at) DESC, g.meeting_id DESC, g.created_at",
        (meeting_id,),
    ).fetchall()
    out: list[dict[str, Any]] = []
    seen: set[tuple[str, str]] = set()
    for row in rows:
        src, dst = row["wrong"].strip(), row["right"].strip()
        key = (src.lower(), dst)
        if not src or key in seen or not any(c.isupper() or c.isdigit() for c in dst):
            continue
        seen.add(key)
        regex = re.compile(r"(?<!\w)" + re.escape(src) + r"(?!\w)", re.IGNORECASE)
        count = sum(1 for hit in regex.finditer(text) if hit.group(0) != dst)
        if count:
            out.append({"from": src, "to": dst, "count": count, "meeting_id": int(row["meeting_id"])})
            if len(out) >= limit:
                return out
    return out


def list_meetings(
    conn: sqlite3.Connection,
    *,
    project_id: Optional[int] = None,
    query: Optional[str] = None,
    review_status: Optional[str] = None,
    include_suggested: bool = False,
    limit: int = 50,
) -> list[dict[str, Any]]:
    where, params = [], []
    if project_id is not None:
        statuses = ("tagged", "suggested") if include_suggested else ("tagged",)
        where.append(
            "id IN (SELECT meeting_id FROM meeting_projects WHERE project_id = ? "
            f"AND status IN ({','.join('?' * len(statuses))}))"
        )
        params.extend([project_id, *statuses])
    # A recording counts as reviewed when its meeting was reviewed through
    # another recording of it (see reviewed_with).
    overlap_map = overlaps(conn)
    via = reviewed_with(conn, overlap_map)
    if review_status in REVIEW_STATUSES:
        marks = ",".join("?" * len(via))
        if review_status == "reviewed":
            where.append(f"(review_status = 'reviewed' OR id IN ({marks}))" if via else "review_status = 'reviewed'")
        else:
            where.append(f"(review_status = ? AND id NOT IN ({marks}))" if via else "review_status = ?")
            params.append(review_status)
        params.extend(via)
    if query:
        words = [w for w in re.findall(r"\w+", query.lower()) if len(w) > 1][:6]
        for w in words:
            where.append(
                "(lower(title) LIKE ? OR lower(summary) LIKE ? OR lower(auto_summary) LIKE ? "
                "OR lower(review_json) LIKE ? OR lower(transcript) LIKE ? "
                "OR lower(notes_text) LIKE ? OR lower(participants_json) LIKE ?)"
            )
            params.extend([f"%{w}%"] * 7)
    where.append("trashed_at IS NULL")
    sql = "SELECT * FROM meetings"
    if where:
        sql += " WHERE " + " AND ".join(where)
    sql += " ORDER BY started_at DESC, id DESC LIMIT ?"
    params.append(max(1, min(int(limit), 500)))
    rows = conn.execute(sql, params).fetchall()
    tag_map = tags(conn, [int(r["id"]) for r in rows])
    sensitive = sensitive_ids(conn, overlap_map)
    every = sensitive_enabled(conn)
    out = []
    for r in rows:
        d = _row_to_dict(r, tag_map[int(r["id"])], False)
        d["overlaps"] = overlap_map.get(d["id"], [])
        if every or d["id"] in sensitive:
            d["sensitive"] = d["id"] in sensitive
        out.append(_apply_group_review(d, via))
    return out


def material(meeting: dict[str, Any]) -> str:
    """The meeting as plain text, for summarizers and project guessing."""
    parts = []
    if meeting.get("transcript"):
        parts.append(meeting["transcript"])
    if meeting.get("notes_text"):
        parts.append(meeting["notes_text"])
    if meeting.get("chat_text"):
        parts.append("Chat:\n" + meeting["chat_text"])
    shown = meeting.get("screens") or screens(meeting.get("frames") or [])
    if shown:
        parts.append("Shared screens:\n" + "\n".join(shown))
    return "\n\n".join(parts)


def _clock(seconds: float) -> str:
    seconds = max(0, int(seconds or 0))
    return f"{seconds // 3600}:{seconds % 3600 // 60:02d}:{seconds % 60:02d}"


def screens(frames: list[dict[str, Any]]) -> list[str]:
    """Screen text as "[h:mm:ss] screen: …" lines, for reading next to the transcript."""
    out = []
    for f in frames or []:
        text = " ".join(str(f.get("text") or "").split())
        if len(text) > SCREEN_TEXT_CHARS:
            text = text[:SCREEN_TEXT_CHARS].rsplit(" ", 1)[0] + " …"
        out.append(f"[{_clock(f.get('time_seconds', 0))}] screen: {text}")
    return out


# ---------------------------------------------------------------------------
# Several recordings of one meeting
# ---------------------------------------------------------------------------

def _interval(started_at: str, duration: float) -> Optional[tuple[float, float]]:
    try:
        start = datetime.fromisoformat(str(started_at).replace("Z", "+00:00"))
    except ValueError:
        return None
    if start.tzinfo is None:
        start = start.astimezone()
    begin = start.timestamp()
    return begin, begin + max(60.0, float(duration or 0))


def overlaps(conn: sqlite3.Connection) -> dict[int, list[int]]:
    """meeting id -> other recordings of the same meeting: ones sharing its
    recording session (joined on another device), or covering >50% of the
    shorter one's time."""
    spans = []
    sessions: dict[str, list[int]] = {}
    for r in conn.execute(
        "SELECT id, started_at, duration_seconds, session_id FROM meetings WHERE trashed_at IS NULL"
    ).fetchall():
        if r["session_id"]:
            sessions.setdefault(r["session_id"], []).append(int(r["id"]))
        span = _interval(r["started_at"], r["duration_seconds"])
        if span:
            spans.append((int(r["id"]), *span))
    spans.sort(key=lambda s: s[1])
    out: dict[int, list[int]] = {}
    for i, (a, a0, a1) in enumerate(spans):
        for b, b0, b1 in spans[i + 1:]:
            if b0 >= a1:
                break
            shared = min(a1, b1) - max(a0, b0)
            if shared > 0.5 * min(a1 - a0, b1 - b0):
                out.setdefault(a, []).append(b)
                out.setdefault(b, []).append(a)
    for ids in sessions.values():
        for a in ids:
            for b in ids:
                if a != b and b not in out.get(a, []):
                    out.setdefault(a, []).append(b)
    for ids in out.values():
        ids.sort()
    return out


# ---------------------------------------------------------------------------
# Combined recordings (one meeting recorded on several devices)
# ---------------------------------------------------------------------------

# Bump when the combining itself improves, so stored results are redone.
COMBINE_VERSION = 3

# Recordings Agenda made itself, with a meeting.json the helper can read.
# Dropped files ("files") and Android recordings ("android", audio only,
# remote_meetings.py) join them once the Mac has transcribed their audio
# (see pending_transcriptions), which also writes a meeting.json.
DEVICE_SOURCES = {"iphone": "iPhone", "mac": "Mac", "files": "Recording", "android": "Android"}
# Recordings that arrive as audio and wait for the Mac's transcript.
AUDIO_ONLY_SOURCES = ("files", "android")
# How a transcribed drop names itself in a combined transcript.
DROP_DEVICES = {"zoom": "Zoom", "imported": "Recording"}


def _recording_files(folder: str) -> Optional[dict[str, Any]]:
    base = Path(folder) if folder else None
    if base is None or not (base / "meeting.json").is_file():
        return None
    audio = sorted(base.glob("audio.*"))
    if not audio:
        # A transcribed drop keeps its file's own name (Zoom's audio123.m4a).
        try:
            named = _loads((base / "meeting.json").read_text(encoding="utf-8"), {}).get("audioFile")
        except OSError:
            named = None
        if named and (base / named).is_file() and (base / named).resolve().is_relative_to(base.resolve()):
            audio = [base / named]
    return {"meeting_json": str(base / "meeting.json"), "audio": str(audio[0]) if audio else None}


def _shared_recording_label(meta: Path) -> Optional[str]:
    """For a transcript another person shared with this user's iPhone in a
    shared meeting (recordedOn "shared"): "Blake's recording", named after
    the person, never after a device type, since what they shared may come
    from a phone or a Mac. None for the user's own recordings."""
    data = _loads(meta.read_text(encoding="utf-8"), {})
    if not isinstance(data, dict) or data.get("recordedOn") != "shared":
        return None
    name = " ".join(str(data.get("sharedBy") or "").split())[:40]
    return f"{name}\u2019s recording" if name else "Shared recording"


def combine_groups(conn: sqlite3.Connection) -> list[dict[str, Any]]:
    """Groups of two or more device recordings of the same meeting (linked
    by session or by overlapping time), each with a key, a stamp that
    changes when any recording is filed again, and what to combine."""
    rows = {
        int(r["id"]): r for r in conn.execute(
            "SELECT id, external_id, title, started_at, source, folder FROM meetings "
            "WHERE trashed_at IS NULL AND shredded_at IS NULL AND source IN (%s)" % ",".join("?" * len(DEVICE_SOURCES)),
            tuple(DEVICE_SOURCES),
        ).fetchall()
    }
    # A drop is a recording here only once it has been transcribed (it has a
    # meeting.json); until then it mustn't link recordings through itself.
    rows = {m: r for m, r in rows.items() if r["source"] not in AUDIO_ONLY_SOURCES or _recording_files(r["folder"])}
    links = overlaps(conn)
    seen: set[int] = set()
    groups = []
    for start in sorted(rows):
        if start in seen:
            continue
        members, todo = [], [start]
        while todo:
            m = todo.pop()
            if m in seen or m not in rows:
                continue
            seen.add(m)
            members.append(m)
            todo.extend(links.get(m, []))
        members.sort()
        files = {m: _recording_files(rows[m]["folder"]) for m in members}
        members = [m for m in members if files[m]]
        if len(members) < 2:
            continue
        stamp = hashlib.sha1(f"v{COMBINE_VERSION};".encode())
        recordings = []
        counts: Counter = Counter()
        for m in members:
            f = files[m]
            meta = Path(f["meeting_json"])
            stamp.update(f"{m}:{meta.stat().st_mtime_ns}:{meta.stat().st_size};".encode())
            if f["audio"]:
                stamp.update(f"{Path(f['audio']).stat().st_size};".encode())
            device = DEVICE_SOURCES[rows[m]["source"]]
            if rows[m]["source"] == "files":
                recorded_on = _loads(meta.read_text(encoding="utf-8"), {}).get("recordedOn")
                device = DROP_DEVICES.get(str(recorded_on), device)
            elif rows[m]["source"] == "iphone":
                device = _shared_recording_label(meta) or device
            counts[device] += 1
            recordings.append({
                "meeting_id": m,
                "recording_id": rows[m]["external_id"] or str(m),
                "device": device if counts[device] == 1 else f"{device} {counts[device]}",
                "meeting_json": f["meeting_json"],
                "audio": f["audio"],
            })
        first = rows[members[0]]
        groups.append({
            "key": ",".join(str(m) for m in members),
            "meeting_ids": members,
            "title": first["title"],
            "stamp": stamp.hexdigest(),
            "recordings": recordings,
        })
    return groups


# ---------------------------------------------------------------------------
# Dropped recordings with no transcript (a Zoom local recording: audio and
# video, no captions). The Mac's meeting helper transcribes them like its
# own recordings; the result is filed beside the drop as meeting.json.
# ---------------------------------------------------------------------------

AUDIO_EXTS = {".m4a", ".mp3", ".wav", ".aac", ".caf", ".aiff"}


def _drop_audio(folder: Path) -> Optional[Path]:
    """The recording in a dropped folder: its largest audio file."""
    best = None
    for path in folder.rglob("*"):
        if path.is_file() and path.suffix.lower() in AUDIO_EXTS and not path.name.startswith("."):
            size = path.stat().st_size
            if best is None or size > best[0]:
                best = (size, path)
    return best[1] if best else None


def _drop_recorded_on(folder: Path, audio: Path, source: str = "files") -> str:
    """"android" for a recording sent from Agenda for Android, "zoom" for a
    Zoom local recording, else "imported"."""
    if source == "android":
        return "android"
    if any(folder.rglob("recording.conf")) or re.fullmatch(r"audio\d{6,}", audio.stem):
        return "zoom"
    return "imported"


def _parse_time(value: Any) -> Optional[datetime]:
    try:
        when = datetime.fromisoformat(str(value).replace("Z", "+00:00"))
    except (TypeError, ValueError):
        return None
    return when if when.tzinfo else when.astimezone()


def pending_transcriptions(conn: sqlite3.Connection) -> list[dict[str, Any]]:
    """Dropped meetings, and meetings sent from Agenda for Android, with
    audio but no transcript, oldest first."""
    out = []
    for row in conn.execute(
        "SELECT * FROM meetings WHERE source IN ('files', 'android') AND trashed_at IS NULL "
        "AND shredded_at IS NULL AND COALESCE(transcript, '') = '' ORDER BY started_at, id"
    ).fetchall():
        folder = Path(row["folder"] or "")
        if not row["folder"] or not folder.is_dir() or (folder / "meeting.json").exists():
            continue
        audio = _drop_audio(folder)
        if audio is None:
            continue
        names = [p.get("name") for p in _loads(row["participants_json"], []) if isinstance(p, dict)]
        projects = [t["name"] for t in tags(conn, [int(row["id"])])[int(row["id"])] if t["status"] == "tagged"]
        stat = audio.stat()
        expected = None
        if row["source"] == "android":
            details = _loads((folder / "android.json").read_text(encoding="utf-8"), {}) \
                if (folder / "android.json").is_file() else {}
            expected = details.get("expectedSpeakers") if details.get("expectedSpeakers") in (1, 2) else None
            if expected == 1:
                names = []
        out.append({
            "meeting_id": int(row["id"]),
            # An Android meeting keeps the phone's id end to end, so the
            # transcript's Meeting ID matches what the phone and android.json say.
            "recording_id": (row["external_id"] if row["source"] == "android" and row["external_id"]
                             else row["stable_uuid"]),
            "title": row["title"],
            "started_at": row["started_at"],
            "audio": str(audio),
            "audio_size": stat.st_size,
            "audio_modified_at": datetime.fromtimestamp(stat.st_mtime, timezone.utc).isoformat(timespec="seconds"),
            "attendees": [n for n in names if n],
            "project_name": projects[0] if projects else None,
            "recorded_on": _drop_recorded_on(folder, audio, row["source"]),
            "source": row["source"],
            # 1 just me, 2 one-on-one, None: let clustering count (Android
            # sends what was chosen; a drop says nothing).
            "expected_speakers": expected,
            "duration_seconds": float(row["duration_seconds"] or 0),
        })
    return out


def save_transcription(
    conn: sqlite3.Connection, meeting_id: int, transcript: dict[str, Any], markdown: str
) -> Optional[dict[str, Any]]:
    """File the Mac's transcript of a dropped recording: meeting.json and
    transcript.md beside the files, and the transcript into the row. Returns
    None if the meeting is gone or already has a transcript."""
    pending = next((p for p in pending_transcriptions(conn) if p["meeting_id"] == meeting_id), None)
    if pending is None:
        return None
    row = conn.execute("SELECT * FROM meetings WHERE id = ?", (meeting_id,)).fetchone()
    folder = Path(row["folder"])
    audio = Path(pending["audio"])
    # The helper is told no length for a drop: take it from the speech.
    ends = [float(t.get("end") or 0) for t in transcript.get("turns") or [] if isinstance(t, dict)]
    duration = float(transcript.get("durationSeconds") or 0) or max(ends, default=0.0)
    started = _parse_time(row["started_at"])
    dropped = _parse_time(row["created_at"])
    if row["source"] != "android" and started is not None and dropped is not None and duration > 0 \
            and started + timedelta(seconds=duration) > dropped + timedelta(minutes=2):
        # It can't have ended after it was dropped: the date came from the
        # file's modification time, which is when the recording ended.
        started = started - timedelta(seconds=duration)
    meta = dict(transcript)
    if row["source"] == "android" and float(row["duration_seconds"] or 0) > 0:
        # The phone measured it; the speech may stop before the end.
        duration = float(row["duration_seconds"])
    meta.update({
        "durationSeconds": duration,
        # An Android recording keeps the phone's id (its external_id), so
        # a backfill finds the same row; a drop has none until now.
        "meetingID": row["external_id"] if row["source"] == "android" and row["external_id"] else row["stable_uuid"],
        "title": row["title"],
        "recordedOn": pending["recorded_on"],
        "audioFile": audio.relative_to(folder).as_posix(),
    })
    if started is not None:
        meta["startedAt"] = started.astimezone(timezone.utc).isoformat(timespec="seconds").replace("+00:00", "Z")
    meta.pop("sessionID", None)
    from meetings import MEETING_FILE, TRANSCRIPT_FILE, _write_atomic, store_fields
    _write_atomic(folder / MEETING_FILE, json.dumps(meta, indent=2, ensure_ascii=False).encode("utf-8"))
    if not (folder / TRANSCRIPT_FILE).exists():
        _write_atomic(folder / TRANSCRIPT_FILE, markdown.encode("utf-8"))
    fields = store_fields(meta, str(folder), [])
    files = _loads(row["files_json"], [])
    known = {f.get("path") for f in files if isinstance(f, dict)}
    for name in (MEETING_FILE, TRANSCRIPT_FILE):
        if name not in known:
            files.append({"path": name, "kind": "file", "size": None})
    # Keep names already known (e.g. from Zoom's chat) beside the speakers.
    participants = fields["participants"]
    named = {p["name"] for p in participants}
    for p in _loads(row["participants_json"], []):
        if isinstance(p, dict) and p.get("name") and p["name"] not in named:
            participants.append(p)
    update_content(
        conn, meeting_id,
        transcript=fields["transcript"],
        duration_seconds=fields["duration_seconds"] or row["duration_seconds"],
        started_at=fields["started_at"],
        participants=participants,
        files=files,
    )
    conn.execute(
        "UPDATE meetings SET external_id = COALESCE(external_id, ?) WHERE id = ?",
        (row["stable_uuid"], meeting_id),
    )
    return get(conn, meeting_id, full=False)


def pending_combines(conn: sqlite3.Connection) -> list[dict[str, Any]]:
    """Groups with no combined transcript yet, or an out-of-date one."""
    stored = {
        r["group_key"]: r["stamp"]
        for r in conn.execute("SELECT group_key, stamp FROM meeting_combined").fetchall()
    }
    return [g for g in combine_groups(conn) if stored.get(g["key"]) != g["stamp"]]


def save_combined(
    conn: sqlite3.Connection, key: str, stamp: str, combined: dict[str, Any], markdown: str
) -> bool:
    """Stores a combined transcript if ``key`` is still a current group."""
    group = next((g for g in combine_groups(conn) if g["key"] == key), None)
    if group is None:
        return False
    conn.execute(
        "INSERT INTO meeting_combined (group_key, meeting_ids_json, stamp, combined_json, markdown, updated_at) "
        "VALUES (?, ?, ?, ?, ?, ?) ON CONFLICT(group_key) DO UPDATE SET "
        "meeting_ids_json = excluded.meeting_ids_json, stamp = excluded.stamp, "
        "combined_json = excluded.combined_json, markdown = excluded.markdown, "
        "updated_at = excluded.updated_at",
        (key, json.dumps(group["meeting_ids"]), stamp, json.dumps(combined), markdown, _now()),
    )
    conn.commit()
    return True


def combined_for(conn: sqlite3.Connection, meeting_id: int) -> Optional[dict[str, Any]]:
    """The combined transcript of the group this meeting belongs to, if any."""
    for group in combine_groups(conn):
        if meeting_id not in group["meeting_ids"]:
            continue
        row = conn.execute(
            "SELECT * FROM meeting_combined WHERE group_key = ?", (group["key"],)
        ).fetchone()
        if row is None:
            return None
        combined = _loads(row["combined_json"], {})
        by_recording = {r["recording_id"]: r["meeting_id"] for r in group["recordings"]}
        primary = next((r for r in combined.get("recordings", []) if r.get("primary")), {})
        return {
            "key": row["group_key"],
            "meeting_ids": group["meeting_ids"],
            "primary_meeting_id": by_recording.get(primary.get("recordingID")),
            "current": row["stamp"] == group["stamp"],
            "markdown": row["markdown"],
            "agreement": combined.get("agreement"),
            "open_questions": [
                {
                    "id": p.get("id"),
                    "start": p.get("start"),
                    "speaker": p.get("speakerKey"),
                    "readings": {r.get("device"): r.get("text") for r in p.get("readings", [])},
                }
                for p in combined.get("passages", []) if p.get("status") == "open"
            ],
            "settled": sum(1 for p in combined.get("passages", []) if p.get("status") == "settled"),
            "updated_at": row["updated_at"],
        }
    return None


# ---------------------------------------------------------------------------
# Transcript corrections (the original is kept)
# ---------------------------------------------------------------------------

def apply_corrections(
    conn: sqlite3.Connection, meeting_id: int, replacements: list[dict[str, Any]]
) -> list[dict[str, Any]]:
    """Replace mis-transcribed words in transcript, notes and chat.

    The text as first stored is saved once (``*_original``) so corrections
    can always be compared or undone. Returns each replacement with its
    count; applied ones are listed in the review as "from → to (n×)".
    """
    row = conn.execute(
        "SELECT transcript, notes_text, chat_text, transcript_original, notes_original, "
        "chat_original, review_json FROM meetings WHERE id = ?",
        (meeting_id,),
    ).fetchone()
    if row is None:
        raise KeyError(meeting_id)
    texts = {k: row[k] or "" for k in ("transcript", "notes_text", "chat_text")}
    results = []
    for rep in replacements:
        src = str(rep.get("from") or "")
        dst = str(rep.get("to") or "")
        if not src.strip() or src == dst:
            results.append({"from": src, "to": dst, "count": 0})
            continue
        pattern = re.escape(src)
        if rep.get("whole_word", True):
            pattern = r"(?<!\w)" + pattern + r"(?!\w)"
        flags = 0 if rep.get("case_sensitive", False) else re.IGNORECASE
        regex = re.compile(pattern, flags)
        count = 0
        for key, value in texts.items():
            # Text that already reads right isn't a fix: don't count it.
            count += sum(1 for hit in regex.finditer(value) if hit.group(0) != dst)
            texts[key] = regex.sub(lambda _m: dst, value)
        results.append({"from": src, "to": dst, "count": count})
    applied = [r for r in results if r["count"]]
    if not applied:
        return results
    review = _loads(row["review_json"], {})
    review.setdefault("corrections", []).extend(
        f"{r['from']} → {r['to']} ({r['count']}×)" for r in applied
    )
    for r in applied:
        _add_to_glossary(conn, meeting_id, r["from"], r["to"], r["count"])
    conn.execute(
        """
        UPDATE meetings SET
            transcript_original = COALESCE(transcript_original, transcript),
            notes_original = COALESCE(notes_original, notes_text),
            chat_original = COALESCE(chat_original, chat_text),
            transcript = ?, notes_text = ?, chat_text = ?, review_json = ?, updated_at = ?
        WHERE id = ?
        """,
        (texts["transcript"], texts["notes_text"], texts["chat_text"],
         json.dumps(review, ensure_ascii=False), _now(), meeting_id),
    )
    return results


def originals(conn: sqlite3.Connection, meeting_id: int) -> Optional[dict[str, str]]:
    row = conn.execute(
        "SELECT transcript, notes_text, chat_text, transcript_original, notes_original, "
        "chat_original FROM meetings WHERE id = ?",
        (meeting_id,),
    ).fetchone()
    if row is None:
        return None
    return {
        "transcript": row["transcript_original"] if row["transcript_original"] is not None else row["transcript"],
        "notes_text": row["notes_original"] if row["notes_original"] is not None else row["notes_text"],
        "chat_text": row["chat_original"] if row["chat_original"] is not None else row["chat_text"],
    }


# ---------------------------------------------------------------------------
# Video: still frames of shared screens, and a limited stay on disk
# ---------------------------------------------------------------------------

def set_frames(conn: sqlite3.Connection, meeting_id: int, frames: list[dict[str, Any]]) -> None:
    conn.execute(
        "UPDATE meetings SET frames_json = ?, updated_at = ? WHERE id = ?",
        (json.dumps(frames, ensure_ascii=False), _now(), meeting_id),
    )


def set_video(conn: sqlite3.Connection, meeting_id: int, **changes: Any) -> dict[str, Any]:
    row = conn.execute("SELECT video_json FROM meetings WHERE id = ?", (meeting_id,)).fetchone()
    if row is None:
        raise KeyError(meeting_id)
    video = _loads(row["video_json"], {})
    video.update({k: v for k, v in changes.items()})
    conn.execute(
        "UPDATE meetings SET video_json = ?, updated_at = ? WHERE id = ?",
        (json.dumps(video), _now(), meeting_id),
    )
    return video


def videos_due(conn: sqlite3.Connection, now: datetime) -> list[dict[str, Any]]:
    """Meetings whose kept video has passed its keep-until date."""
    due = []
    for r in conn.execute(
        "SELECT id, folder, video_json FROM meetings WHERE video_json LIKE '%\"kept\"%'"
    ).fetchall():
        video = _loads(r["video_json"], {})
        if video.get("status") != "kept" or not video.get("keep_until"):
            continue
        try:
            until = datetime.fromisoformat(video["keep_until"])
        except ValueError:
            continue
        if until.tzinfo is None:
            until = until.replace(tzinfo=timezone.utc)
        if until <= now:
            due.append({"id": int(r["id"]), "folder": r["folder"], "video": video})
    return due


# ---------------------------------------------------------------------------
# Guessing which projects a meeting is about
# ---------------------------------------------------------------------------

_WORD = re.compile(r"[a-z][a-z0-9'-]{2,}")
_STOP = set(
    """
    the and for are but not you all any can had her was one our out day get has him
    his how man new now old see two way who boy did its let put say she too use that
    with have this will your from they know want been good much some time very when
    come here just like long make many more only over such take than them well were
    what about after again also back because before being between both could down
    each even first going into look made most must need never other right same
    should since still their there these thing think those though through under
    until where which while would yeah okay sure really actually maybe kind sort
    lot gonna got yes thanks thank people mean said says something anything
    everything nothing someone everyone today tomorrow week next last then
    meeting meetings call zoom chat recording transcript speaker notes todo
    todos project projects work done doing does don't i'm it's that's we're
    you're they're i've we've can't won't didn't isn't there's let's
    """.split()
)


def _tokens(text: str) -> list[str]:
    return [
        w.strip("'-") for w in _WORD.findall((text or "").lower())
        if w.strip("'-") not in _STOP and len(w.strip("'-")) >= 3
    ]


def project_documents(conn: sqlite3.Connection) -> list[dict[str, Any]]:
    """Weighted text per active project: name, northstars, notes, open todos."""
    projects = conn.execute(
        "SELECT id, name, northstars, notes, paths_json FROM projects "
        "WHERE archived = 0 AND sync_deleted_at IS NULL"
    ).fetchall()
    todos: dict[int, list[str]] = {}
    for r in conn.execute(
        "SELECT project_id, text FROM todos WHERE completed = 0 AND sync_deleted_at IS NULL"
    ).fetchall():
        todos.setdefault(int(r["project_id"]), []).append(r["text"] or "")
    recent_done: dict[int, list[str]] = {}
    for r in conn.execute(
        "SELECT project_id, text FROM todos WHERE completed = 1 AND sync_deleted_at IS NULL "
        "ORDER BY completed_at DESC LIMIT 2000"
    ).fetchall():
        bucket = recent_done.setdefault(int(r["project_id"]), [])
        if len(bucket) < 60:
            bucket.append(r["text"] or "")
    docs = []
    for p in projects:
        weighted: Counter[str] = Counter()

        def add(text: str, weight: float) -> None:
            for tok in _tokens(text):
                weighted[tok] += weight

        add(p["name"], 6.0)
        for star in _loads(p["northstars"], []):
            add(str(star), 2.0)
        notes = _loads(p["notes"], [])
        for note in notes[:40]:
            add(note.get("text", "") if isinstance(note, dict) else str(note), 1.0)
        for text in todos.get(int(p["id"]), []):
            add(text, 2.0)
        for text in recent_done.get(int(p["id"]), []):
            add(text, 0.5)
        for path in _loads(p["paths_json"], []):
            add(re.sub(r"[/_.-]+", " ", str(path)), 1.0)
        docs.append({"id": int(p["id"]), "name": p["name"], "terms": weighted})
    return docs


def guess_projects(
    conn: sqlite3.Connection,
    text: str,
    participants: Iterable[str] = (),
    *,
    limit: int = MAX_SUGGESTIONS,
) -> list[dict[str, Any]]:
    """Projects ranked by how well they match the meeting, with a share.

    A TF-IDF cosine between the meeting's words and each project's words,
    plus a bonus when the project's name appears in the meeting or a
    participant's name appears in the project. ``share`` is the score's
    fraction of the candidates' total: a rough "how sure" for display.
    """
    docs = project_documents(conn)
    if not docs or not (text or "").strip():
        return []
    meeting_terms = Counter(_tokens(text))
    if not meeting_terms:
        return []
    n = len(docs)
    df: Counter[str] = Counter()
    for d in docs:
        df.update(d["terms"].keys())

    def idf(term: str) -> float:
        return math.log((n + 1) / (df.get(term, 0) + 0.5))

    m_vec = {t: (1 + math.log(c)) * idf(t) for t, c in meeting_terms.items() if df.get(t)}
    m_norm = math.sqrt(sum(v * v for v in m_vec.values())) or 1.0
    lowered = (text or "").lower()
    names = [p.strip().lower() for p in participants if p and len(p.strip()) >= 3]
    results = []
    for d in docs:
        p_vec = {t: (1 + math.log(c)) * idf(t) for t, c in d["terms"].items()}
        p_norm = math.sqrt(sum(v * v for v in p_vec.values())) or 1.0
        dot = sum(v * p_vec.get(t, 0.0) for t, v in m_vec.items())
        score = dot / (m_norm * p_norm)
        name = d["name"].lower().strip()
        if len(name) >= 3 and re.search(r"\b" + re.escape(name) + r"\b", lowered):
            score += 0.15
        if names:
            hits = sum(
                1 for who in names
                for part in who.split()
                if len(part) >= 3 and d["terms"].get(part)
            )
            score += min(0.06, 0.02 * hits)
        if score > 0:
            results.append({"project_id": d["id"], "name": d["name"], "score": round(score, 4)})
    results.sort(key=lambda r: -r["score"])
    top = results[: max(1, limit)]
    total = sum(r["score"] for r in top) or 1.0
    for r in top:
        r["share"] = round(r["score"] / total, 3)
    return top


def refresh_suggestions(
    conn: sqlite3.Connection, meeting_id: int, *, auto_tag: bool = False
) -> list[dict[str, Any]]:
    """Recompute guesses; keep tags and dismissals as the user left them.

    With ``auto_tag`` and no project tagged yet, the top guess is tagged
    when it clearly stands out (otherwise it stays a suggestion).
    """
    meeting = get(conn, meeting_id)
    if meeting is None:
        raise KeyError(meeting_id)
    names = [str(p.get("name", "")) for p in meeting["participants"] if isinstance(p, dict)]
    guesses = guess_projects(conn, material(meeting) or meeting["title"], names)
    fixed = {t["project_id"] for t in meeting["projects"]} | {
        t["project_id"] for t in meeting["dismissed"]
    }
    conn.execute(
        "DELETE FROM meeting_projects WHERE meeting_id = ? AND status = 'suggested'",
        (meeting_id,),
    )
    tag_first = (
        auto_tag
        and not meeting["projects"]
        and guesses
        and guesses[0]["share"] >= AUTO_TAG_SHARE
        and guesses[0]["score"] >= AUTO_TAG_MIN_SCORE
    )
    for i, g in enumerate(guesses):
        if g["project_id"] in fixed:
            continue
        status = "tagged" if (tag_first and i == 0) else "suggested"
        set_tag(conn, meeting_id, g["project_id"], status, score=g["score"], source="guess")
    return guesses


# ---------------------------------------------------------------------------
# Possible corrections: near misses of names and terms earlier reviews fixed
#
# The recognizer rarely mishears a term the same way twice, so the exact
# wrong forms known_corrections looks for catch only some of them. These
# are spellings in this meeting that look or sound like a term earlier
# reviews corrected to (or like one of its known wrong forms). They are
# lower-confidence than known_corrections: the reviewer confirms each in
# context, and nothing is applied automatically. Like known_corrections they
# come from the correction glossary, never from earlier transcripts.

_SPAN_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9'’&-]*")
_SPEAKER_RE = re.compile(r"^\s*\[[0-9:.]+\]\s*[^:\n]{0,60}:\s*")
_SENTENCE_END = ".?!"
_CLAUSE_BREAK = re.compile(r"[,;:()\"“”]|[.?!](?=\s|$)")
_EDGE_WORDS = frozenset(
    "a an and are as at be but by for from had has have he her his i if in is it its of on or our "
    "she so that the their them then there they this to was we were what when which who will with "
    "you your".split()
)
_SOUNDS = (("sch", "sk"), ("ph", "f"), ("ck", "k"), ("dg", "j"), ("gh", "g"), ("q", "k"),
           ("x", "ks"), ("z", "s"), ("b", "p"), ("d", "t"), ("g", "k"), ("v", "f"))
POSSIBLE_MIN_SCORE = 0.75  # names, acronyms and other capitalised spellings
POSSIBLE_MIN_SCORE_PLAIN = 0.85  # ordinary lowercase words: spelling only, stricter


def correction_pairs(conn: sqlite3.Connection, meeting_id: int) -> list[dict[str, Any]]:
    """The corrections other meetings' reviews made, newest meeting first:
    ``{"from", "to", "count", "meeting_id"}``.

    Read from ``meeting_glossary``, so they outlive the transcripts they came
    from; corrections from trashed meetings are left out, as in
    known_corrections. The one place possible_corrections reads them from.
    """
    rows = conn.execute(
        "SELECT g.wrong, g.right, g.count, g.meeting_id FROM meeting_glossary g "
        "LEFT JOIN meetings m ON m.id = g.meeting_id "
        "WHERE g.meeting_id != ? AND m.trashed_at IS NULL "
        "ORDER BY COALESCE(m.started_at, g.created_at) DESC, g.meeting_id DESC, g.created_at",
        (meeting_id,),
    ).fetchall()
    return [
        {"from": r["wrong"].strip(), "to": r["right"].strip(), "count": int(r["count"]),
         "meeting_id": int(r["meeting_id"])}
        for r in rows if r["wrong"].strip()
    ]


def _squash(text: str) -> str:
    """Spelling without case, spaces, hyphens or a trailing possessive."""
    text = re.sub(r"['’]s$", "", text.strip().lower())
    return re.sub(r"[^a-z0-9]", "", text)


def _sound(squashed: str) -> str:
    """A rough phonetic key: similar consonants merged, vowels after the first letter dropped."""
    s = squashed
    for a, b in _SOUNDS:
        s = s.replace(a, b)
    s = re.sub(r"c(?=[eiy])", "s", s).replace("c", "k")
    if len(s) > 1:
        s = s[0] + re.sub(r"[aeiouhwy]", "", s[1:])
    return re.sub(r"(.)\1+", r"\1", s)


def _similar(a: str, b: str, floor: float = 0.0) -> float:
    """1 - edit distance / longer length; 0 as soon as it can't reach ``floor``."""
    if a == b:
        return 1.0
    longer = max(len(a), len(b))
    if not a or not b:
        return 0.0
    most = int((1.0 - floor) * longer + 1e-9)  # edits allowed
    if abs(len(a) - len(b)) > most:
        return 0.0
    prev = list(range(len(b) + 1))
    for i, ca in enumerate(a, 1):
        cur = [i]
        for j, cb in enumerate(b, 1):
            cur.append(min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (ca != cb)))
        if min(cur) > most:
            return 0.0
        prev = cur
    return 1.0 - prev[-1] / longer


def _core(wrong: str, right: str) -> tuple[str, str]:
    """Drop the words a phrase fix left alone ("Cloud has → Claude has" → Cloud, Claude)."""
    w, r = wrong.split(), right.split()
    while len(w) > 1 and len(r) > 1 and w[0].lower() == r[0].lower():
        w, r = w[1:], r[1:]
    while len(w) > 1 and len(r) > 1 and w[-1].lower() == r[-1].lower():
        w, r = w[:-1], r[:-1]
    return " ".join(w), " ".join(r).rstrip(".,;:!?")


def _terms(pairs: list[dict[str, Any]]) -> list[dict[str, Any]]:
    """Group corrections by the name or term they fixed to, with its wrong forms."""
    terms: dict[str, dict[str, Any]] = {}
    for p in pairs:
        wrong, right = _core(p["from"], p["to"])
        key = _squash(right)
        words = right.split()
        # A name or term: capital or digit, some letters, at most three words.
        if (sum(c.isalpha() for c in key) < 2 or len(words) > 3
                or not any(c.isupper() or c.isdigit() for c in right)
                or (len(key) < 3 and not any(c.isupper() or c.isdigit() for c in right[1:]))):
            continue
        t = terms.setdefault(key, {"key": key, "forms": Counter(), "wrong": {}, "words": 0,
                                   "meeting_id": p["meeting_id"]})
        t["forms"][re.sub(r"['’]s$", "", right)] += 1
        t["words"] = max(t["words"], len(words))
        wkey = _squash(wrong)
        # Wrong forms that are names too ("Hall Gear"), not phrases of common words.
        if (wkey and wkey != key and _similar(wkey, key) >= 0.5
                and not any(w.lower() in _EDGE_WORDS for w in wrong.split())):
            t["wrong"].setdefault(wkey, wrong)
    for t in terms.values():
        t["to"] = t["forms"].most_common(1)[0][0]
        t["refs"] = [(t["key"], t["to"])] + list(t["wrong"].items())
        t["sounds"] = [(_sound(k), label) for k, label in t["refs"]]
    return list(terms.values())


def _spans(text: str, longest: int) -> Iterable[tuple[int, int, str, bool, str]]:
    """(line number, token start, span, looks like a name, line) for runs of
    1..longest words within a clause."""
    for ln, line in enumerate(text.splitlines()):
        head = _SPEAKER_RE.match(line)
        body_start = head.end() if head else 0
        tokens = []
        for m in _SPAN_RE.finditer(line, body_start):
            tok = m.group(0).rstrip("'’-")
            before = line[body_start:m.start()].rstrip()
            sentence_start = not before or before[-1] in _SENTENCE_END
            broken = bool(tokens) and bool(_CLAUSE_BREAK.search(line[tokens[-1][1]:m.start()]))
            # A capital inside the word, or a non-initial capital at a word's start.
            caps = any(c.isupper() for c in tok[1:]) or (tok[0].isupper() and not sentence_start)
            tokens.append((tok, m.end(), caps, broken))
        for i in range(len(tokens)):
            for n in range(1, longest + 1):
                run = tokens[i:i + n]
                if len(run) < n or any(t[3] for t in run[1:]):
                    break
                words = [t[0] for t in run]
                if n > 1 and (words[0].lower() in _EDGE_WORDS or words[-1].lower() in _EDGE_WORDS):
                    continue
                yield ln, i, " ".join(words), any(t[2] for t in run), line


def _excerpt(line: str, span: str, width: int = 120) -> str:
    line = line.strip()
    if len(line) <= width:
        return line
    at = max(0, line.find(span) - width // 3)
    return ("…" if at else "") + line[at:at + width].strip() + "…"


def possible_corrections(
    conn: sqlite3.Connection, meeting_id: int, text: str, *, limit: int = 30
) -> list[dict[str, Any]]:
    """Spellings in ``text`` close to a name or term earlier reviews corrected to.

    Close means the same letters give or take an edit or two (ignoring case,
    spaces and hyphens), or for capitalised words a similar sound. Exact
    earlier wrong forms are left to known_corrections. Short terms and
    short spellings (three letters or fewer) only count when they differ
    from the term by case or punctuation alone. Highest similarity first,
    then most frequent; each with its count and an example line. Suggestions
    only: the reviewer confirms each in context.
    """
    if not text:
        return []
    pairs = correction_pairs(conn, meeting_id)
    terms = _terms(pairs)
    if not terms:
        return []
    known = {p["from"].lower() for p in pairs}
    right_forms = {t["key"] for t in terms}
    longest = min(3, max(t["words"] for t in terms) + 1)
    hits: dict[tuple[int, int], list[tuple[float, int, str, dict[str, Any], str, str]]] = {}
    scored: dict[tuple[str, bool], Optional[tuple[float, dict[str, Any], str]]] = {}
    for ln, i, span, caps, line in _spans(text, longest):
        if span.lower() in known:
            continue
        if (span, caps) not in scored:
            scored[(span, caps)] = _best_term(span, caps, terms, right_forms)
        best = scored[(span, caps)]
        if best:
            score, term, like = best
            hits.setdefault((ln, i), []).append((score, len(span.split()), span, term, like, line))
    # Keep the best match where spans overlap (per line, by score, then shorter).
    taken: set[tuple[int, int]] = set()
    found: dict[tuple[str, str], dict[str, Any]] = {}
    ranked = sorted(((h, ln, i) for (ln, i), hs in hits.items() for h in hs),
                    key=lambda x: (-x[0][0], x[0][1]))
    for (score, n, span, term, like, line), ln, i in ranked:
        cells = {(ln, i + k) for k in range(n)}
        if cells & taken:
            continue
        taken |= cells
        item = found.setdefault((span, term["to"]), {
            "from": span, "to": term["to"], "count": 0, "score": round(score, 2),
            "like": like, "example": _excerpt(line, span), "meeting_id": term["meeting_id"],
        })
        item["count"] += 1
    out = sorted(found.values(), key=lambda d: (-d["score"], -d["count"], d["from"].lower()))
    return out[:limit]


def _best_term(span: str, caps: bool, terms: list[dict[str, Any]],
               right_forms: set[str]) -> Optional[tuple[float, dict[str, Any], str]]:
    key = _squash(span)
    if sum(c.isalpha() for c in key) < 2:
        return None
    sound = _sound(key)
    best: Optional[tuple[float, dict[str, Any], str]] = None
    for t in terms:
        if key == t["key"]:
            bare = re.sub(r"['’]s$", "", span)
            if any(bare == f or (bare[1:] == f[1:] and bare[0].isupper()) for f in t["forms"]):
                return None  # already right, or capitalised only at a sentence start
            if len(key) <= 3 and not caps:
                continue  # a short term in lowercase is likely an ordinary word
            score, like = 1.0, t["to"]
        elif key in right_forms:
            continue  # the right form of another term
        elif len(t["key"]) <= 3:
            continue  # too short to tell from a near miss
        elif len(key) <= 3:
            # Only a spelled-out start of the term, like "X-YZ" for "XYZWV".
            if not (len(key) == 3 and caps and re.search(r"-|[A-Z].*[A-Z]", span)
                    and t["key"].startswith(key)):
                continue
            score, like = 0.75, t["to"]
        else:
            floor = POSSIBLE_MIN_SCORE if caps else POSSIBLE_MIN_SCORE_PLAIN
            score, like = 0.0, ""
            # Ordinary lowercase words are compared by spelling with the term
            # itself; names and acronyms also by sound and with its wrong forms.
            refs = zip(t["refs"], t["sounds"]) if caps else [(t["refs"][0], t["sounds"][0])]
            for (ref, label), (ref_sound, _) in refs:
                if abs(len(ref) - len(key)) > max(2, len(ref) // 3):
                    continue
                s = _similar(key, ref, floor)
                if caps and len(ref_sound) >= 3:
                    s = max(s, 0.9 * _similar(sound, ref_sound, floor / 0.9))
                if s > score:
                    score, like = s, label
            if score < floor:
                continue
        if best is None or score > best[0]:
            best = (score, t, like)
    return best
