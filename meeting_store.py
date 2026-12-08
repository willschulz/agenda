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

import json
import math
import re
import sqlite3
import uuid
from collections import Counter
from datetime import datetime, timezone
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


def migrate(conn: sqlite3.Connection) -> None:
    conn.executescript(SCHEMA_SQL)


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
    return int(cur.lastrowid)


def update_content(conn: sqlite3.Connection, meeting_id: int, **fields: Any) -> None:
    """Replace stored content fields (used when a phone re-sends a meeting)."""
    allowed = {
        "title", "started_at", "duration_seconds", "folder", "transcript",
        "notes_text", "chat_text",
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


def delete(conn: sqlite3.Connection, meeting_id: int) -> bool:
    cur = conn.execute("DELETE FROM meetings WHERE id = ?", (meeting_id,))
    return cur.rowcount > 0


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
        "created_at": row["created_at"],
        "updated_at": row["updated_at"],
    }
    for key in LIST_FIELDS:
        d[key] = review.get(key, [])
    if full:
        d["dismissed"] = [t for t in tag_rows if t["status"] == "dismissed"]
        d["transcript"] = row["transcript"]
        d["notes_text"] = row["notes_text"]
        d["chat_text"] = row["chat_text"]
        d["files"] = _loads(row["files_json"], [])
    return d


def get(conn: sqlite3.Connection, meeting_id: int, *, full: bool = True) -> Optional[dict[str, Any]]:
    row = conn.execute("SELECT * FROM meetings WHERE id = ?", (meeting_id,)).fetchone()
    if row is None:
        return None
    return _row_to_dict(row, tags(conn, [meeting_id])[meeting_id], full)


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
    if review_status in REVIEW_STATUSES:
        where.append("review_status = ?")
        params.append(review_status)
    if query:
        words = [w for w in re.findall(r"\w+", query.lower()) if len(w) > 1][:6]
        for w in words:
            where.append(
                "(lower(title) LIKE ? OR lower(summary) LIKE ? OR lower(auto_summary) LIKE ? "
                "OR lower(review_json) LIKE ? OR lower(transcript) LIKE ? "
                "OR lower(notes_text) LIKE ? OR lower(participants_json) LIKE ?)"
            )
            params.extend([f"%{w}%"] * 7)
    sql = "SELECT * FROM meetings"
    if where:
        sql += " WHERE " + " AND ".join(where)
    sql += " ORDER BY started_at DESC, id DESC LIMIT ?"
    params.append(max(1, min(int(limit), 500)))
    rows = conn.execute(sql, params).fetchall()
    tag_map = tags(conn, [int(r["id"]) for r in rows])
    return [_row_to_dict(r, tag_map[int(r["id"])], False) for r in rows]


def material(meeting: dict[str, Any]) -> str:
    """The meeting as plain text, for summarizers and project guessing."""
    parts = []
    if meeting.get("transcript"):
        parts.append(meeting["transcript"])
    if meeting.get("notes_text"):
        parts.append(meeting["notes_text"])
    if meeting.get("chat_text"):
        parts.append("Chat:\n" + meeting["chat_text"])
    return "\n\n".join(parts)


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
