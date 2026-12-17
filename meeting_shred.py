"""Shredding a meeting's raw content after it has been reviewed.

Raw recordings and transcripts kept forever are a liability (discovery, a
lost or compromised device or account); what a meeting is worth keeping
for is its review. With shredding on, Agenda deletes a meeting's raw
content ``days_after_review`` days after the review, and an unreviewed
meeting's ``max(UNREVIEWED_MIN_DAYS, days_after_review)`` days after it
took place. The row stays as a tombstone: title, time, attendees, project
tags, the reviewed summary and lists (with transcript timestamps taken
out), bookmark labels, and a record of what was removed and when.

``raw_content`` is the one definition of what "raw content of meeting X"
is, and ``shred`` is the one code path that destroys it. Anything that
later wraps raw content (encrypting it with a per-meeting key, so that
destroying the key shreds it) hooks in at those two places.

While shredding is on, raw content is also kept out of backups: database
snapshots are scrubbed before they are published (``scrub_connection``),
and the meeting folders and live database are excluded from Time Machine
(``backup_exclusions``).

Defaults: the constants below. Change ``DEFAULT_DAYS_AFTER_REVIEW`` and
``DEFAULT_ENABLED_FOR_NEW_INSTALLS`` to change what new users get; existing
databases start with shredding off until the user turns it on (after a
preview of what would go and when).
"""

from __future__ import annotations

import json
import logging
import os
import re
import shutil
import sqlite3
import subprocess
import sys
from dataclasses import dataclass, field
from datetime import datetime, timedelta, timezone
from pathlib import Path
from typing import Any, Iterable, Optional

import meeting_store
import meetings

# Defaults (see the module docstring).
DEFAULT_ENABLED_FOR_NEW_INSTALLS = False
DEFAULT_DAYS_AFTER_REVIEW = 7
# An unreviewed meeting is shredded this many days after it took place, or
# days_after_review if that is longer.
UNREVIEWED_MIN_DAYS = 30
# Nothing is shredded sooner than this after shredding is turned on or the
# retention is shortened, so a mistaken setting can be undone.
ARMING_GRACE_HOURS = 24
MAX_DAYS = 3650

# Meeting fields that hold raw content, and what they become.
RAW_FIELDS: dict[str, Any] = {
    "transcript": "",
    "transcript_original": None,
    "notes_text": "",
    "notes_original": None,
    "chat_text": "",
    "chat_original": None,
    "auto_summary": "",
    "frames_json": "[]",
    "files_json": "[]",
}

LATER_COLUMNS = {
    "shredded_at": "TEXT",
    "shred_json": "TEXT NOT NULL DEFAULT '{}'",
    # When the iCloud copy (iPhone recordings) had its transcript and audio
    # removed; NULL while that is still to do.
    "cloud_stripped_at": "TEXT",
}

SETTINGS_SQL = """
CREATE TABLE IF NOT EXISTS meeting_shred_settings (
  id                 INTEGER PRIMARY KEY CHECK (id = 1),
  enabled            INTEGER NOT NULL DEFAULT 0,
  days_after_review  INTEGER NOT NULL,
  armed_at           TEXT,
  updated_at         TEXT NOT NULL
)
"""

_SAFE_ID = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$")


# Called as ``hook(conn, meeting_id, raw)`` just before ``shred`` deletes
# anything (the crypto-shredding trial notes what the plaintext was). A hook
# that fails is logged and skipped: nothing may stop or delay a shred.
BEFORE_SHRED_HOOKS: list = []


class ShredError(RuntimeError):
    """Raw content couldn't be removed; nothing in the database changed."""


def _now() -> datetime:
    return datetime.now(timezone.utc).replace(microsecond=0)


def _iso(when: datetime) -> str:
    return when.astimezone(timezone.utc).replace(microsecond=0).isoformat()


def _parse(value: Any) -> Optional[datetime]:
    if not value:
        return None
    try:
        when = datetime.fromisoformat(str(value).replace("Z", "+00:00"))
    except ValueError:
        return None
    return when if when.tzinfo else when.replace(tzinfo=timezone.utc)


# ---------------------------------------------------------------------------
# Schema and settings
# ---------------------------------------------------------------------------

def migrate(conn: sqlite3.Connection) -> None:
    have = {r[1] for r in conn.execute("PRAGMA table_info(meetings)").fetchall()}
    for name, decl in LATER_COLUMNS.items():
        if name not in have:
            conn.execute(f"ALTER TABLE meetings ADD COLUMN {name} {decl}")
    conn.execute(SETTINGS_SQL)
    if conn.execute("SELECT 1 FROM meeting_shred_settings WHERE id = 1").fetchone() is None:
        # A database that already has meetings starts with shredding off:
        # nothing may disappear before the user has seen what would.
        fresh = conn.execute("SELECT 1 FROM meetings LIMIT 1").fetchone() is None
        enabled = DEFAULT_ENABLED_FOR_NEW_INSTALLS and fresh
        conn.execute(
            "INSERT INTO meeting_shred_settings (id, enabled, days_after_review, armed_at, updated_at) "
            "VALUES (1, ?, ?, ?, ?)",
            (1 if enabled else 0, DEFAULT_DAYS_AFTER_REVIEW, _iso(_now()) if enabled else None, _iso(_now())),
        )


def settings(conn: sqlite3.Connection) -> dict[str, Any]:
    row = conn.execute("SELECT * FROM meeting_shred_settings WHERE id = 1").fetchone()
    if row is None:
        return {"enabled": False, "days_after_review": DEFAULT_DAYS_AFTER_REVIEW, "armed_at": None}
    return {
        "enabled": bool(row["enabled"]),
        "days_after_review": int(row["days_after_review"]),
        "armed_at": row["armed_at"],
    }


def proposed(current: dict[str, Any], changes: dict[str, Any], now: Optional[datetime] = None) -> dict[str, Any]:
    """``current`` with ``changes`` applied. Turning shredding on, or
    shortening the retention while on, re-arms the grace period."""
    now = now or _now()
    out = dict(current)
    if changes.get("enabled") is not None:
        out["enabled"] = bool(changes["enabled"])
    if changes.get("days_after_review") is not None:
        days = int(changes["days_after_review"])
        if not 0 <= days <= MAX_DAYS:
            raise ValueError(f"days_after_review must be between 0 and {MAX_DAYS}")
        out["days_after_review"] = days
    turned_on = out["enabled"] and not current["enabled"]
    shortened = out["enabled"] and out["days_after_review"] < current["days_after_review"]
    if turned_on or shortened:
        out["armed_at"] = _iso(now)
    return out


def update_settings(conn: sqlite3.Connection, changes: dict[str, Any], now: Optional[datetime] = None) -> dict[str, Any]:
    out = proposed(settings(conn), changes, now)
    conn.execute(
        "UPDATE meeting_shred_settings SET enabled = ?, days_after_review = ?, armed_at = ?, updated_at = ? "
        "WHERE id = 1",
        (1 if out["enabled"] else 0, out["days_after_review"], out["armed_at"], _iso(now or _now())),
    )
    return settings(conn)


# ---------------------------------------------------------------------------
# What raw content a meeting has
# ---------------------------------------------------------------------------

def default_recordings_dir(db_path: Path) -> Path:
    """The Mac recorder's working folders (one per recording, kept after
    filing): ``Meetings`` beside the database, as the app lays it out."""
    override = os.environ.get("AGENDA_RECORDINGS_DIR")
    return Path(override).expanduser() if override else db_path.parent / "Meetings"


@dataclass
class RawContent:
    """Everything that is raw content of one meeting."""

    meeting_id: int
    fields: tuple[str, ...] = tuple(RAW_FIELDS)
    # The meeting's folder, when it is inside the meetings folder.
    folder: Optional[Path] = None
    # A folder outside the meetings folder is never deleted; it is reported.
    folder_outside: Optional[str] = None
    # The Mac recorder's / transcriber's working folders for it.
    recording_folders: list[Path] = field(default_factory=list)
    # Combined transcripts of groups it belongs to.
    combined_keys: list[str] = field(default_factory=list)
    # Its transcript and audio travelled through iCloud (iPhone recordings).
    cloud_record: Optional[str] = None
    # Bytes of text in the raw fields (for the tombstone).
    text_chars: int = 0

    def files(self) -> list[str]:
        if self.folder is None or not self.folder.is_dir():
            return []
        return sorted(p.relative_to(self.folder).as_posix() for p in self.folder.rglob("*") if p.is_file())


def raw_content(
    conn: sqlite3.Connection, meeting_id: int, *, meetings_base: Path, recordings_dir: Path
) -> Optional[RawContent]:
    row = conn.execute("SELECT * FROM meetings WHERE id = ?", (meeting_id,)).fetchone()
    if row is None:
        return None
    raw = RawContent(meeting_id=meeting_id)
    if row["folder"]:
        folder = Path(row["folder"])
        base = meetings_base.resolve()
        try:
            resolved = folder.resolve()
            inside = resolved.is_relative_to(base) and resolved != base
        except OSError:
            inside = False
        if inside:
            raw.folder = folder
        elif folder.exists():
            raw.folder_outside = str(folder)
    names = {row["external_id"], row["stable_uuid"]}
    for name in sorted(n for n in names if n):
        candidate = recordings_dir / name
        if _SAFE_ID.match(name) and candidate.is_dir():
            raw.recording_folders.append(candidate)
    for r in conn.execute("SELECT group_key, meeting_ids_json FROM meeting_combined").fetchall():
        try:
            ids = json.loads(r["meeting_ids_json"] or "[]")
        except ValueError:
            ids = []
        if meeting_id in ids:
            raw.combined_keys.append(r["group_key"])
    if row["source"] == "iphone" and row["external_id"]:
        raw.cloud_record = row["external_id"]
    raw.text_chars = sum(len(row[f] or "") for f in RAW_FIELDS if f not in ("frames_json", "files_json"))
    return raw


# ---------------------------------------------------------------------------
# When
# ---------------------------------------------------------------------------

def _group_review(conn: sqlite3.Connection) -> dict[int, Optional[datetime]]:
    """meeting id -> when its meeting was first reviewed. Recordings of one
    meeting (another device, a Zoom drop) share the earliest review. The
    groups are the ones the board shows as one meeting (linked directly or
    through each other; ``meeting_store._recording_groups``), so a meeting
    shown as reviewed is on the reviewed clock."""
    rows = {
        int(r["id"]): r
        for r in conn.execute("SELECT id, started_at, review_status, reviewed_at FROM meetings").fetchall()
    }
    out: dict[int, Optional[datetime]] = {}
    for members in meeting_store._recording_groups(rows, meeting_store.overlaps(conn)):
        times = [
            t for t in (_parse(rows[m]["reviewed_at"]) for m in members if rows[m]["review_status"] == "reviewed")
            if t is not None
        ]
        first = min(times) if times else None
        for m in members:
            out[m] = first
    return out


def plan(
    conn: sqlite3.Connection, now: Optional[datetime] = None, policy: Optional[dict[str, Any]] = None
) -> list[dict[str, Any]]:
    """The dry run: every meeting with when its raw content goes.

    ``status`` is ``shredded``, ``due`` (would go on the next run),
    ``scheduled`` (goes on ``shred_on``), or ``off`` (shredding is off;
    ``shred_on`` says when it would go if it were on). ``run_due`` shreds
    exactly the ``due`` ones. ``policy`` previews other settings.
    """
    now = now or _now()
    policy = policy or settings(conn)
    days = int(policy["days_after_review"])
    armed = _parse(policy.get("armed_at"))
    floor = armed + timedelta(hours=ARMING_GRACE_HOURS) if armed else None
    reviews = _group_review(conn)
    out = []
    for r in conn.execute(
        "SELECT id, title, started_at, duration_seconds, source, review_status, reviewed_at, "
        "trashed_at, shredded_at, created_at FROM meetings ORDER BY started_at, id"
    ).fetchall():
        mid = int(r["id"])
        item = {
            "meeting_id": mid,
            "title": r["title"],
            "started_at": r["started_at"],
            "reviewed_at": _iso(reviews[mid]) if reviews.get(mid) else None,
            "trashed": r["trashed_at"] is not None,
        }
        if r["shredded_at"]:
            out.append({**item, "status": "shredded", "shred_on": r["shredded_at"], "reason": None})
            continue
        reviewed = reviews.get(mid)
        if reviewed is not None:
            # A recording added after its meeting was reviewed (a late Zoom
            # drop, another device's copy) still gets its full N days.
            added = _parse(r["created_at"])
            start = max(reviewed, added) if added is not None else reviewed
            when, reason = start + timedelta(days=days), "reviewed"
        else:
            started = _parse(r["started_at"]) or now
            when, reason = started + timedelta(days=max(UNREVIEWED_MIN_DAYS, days)), "unreviewed"
        if floor is not None and when < floor:
            when = floor
        if not policy["enabled"]:
            status = "off"
        else:
            status = "due" if when <= now else "scheduled"
        out.append({**item, "status": status, "shred_on": _iso(when), "reason": reason})
    return out


# ---------------------------------------------------------------------------
# Shredding
# ---------------------------------------------------------------------------

# Transcript timestamps ("[0:12:34]", "[12:34]", "(0:12:34)", ranges) are
# for finding things while reviewing; they aren't kept once the transcript
# they point into is gone.
_TIMESTAMP = re.compile(
    r"\s*(?:\[\s*\d{1,2}:\d{2}(?::\d{2})?(?:\s*[-–]\s*\d{1,2}:\d{2}(?::\d{2})?)?\s*\]"
    r"|\(\s*(?:at\s+)?\d{1,2}:\d{2}:\d{2}(?:\s*[-–]\s*\d{1,2}:\d{2}:\d{2})?\s*\))"
)


def strip_timestamps(text: str) -> str:
    out = _TIMESTAMP.sub("", text or "")
    out = re.sub(r"[ \t]{2,}", " ", out)
    out = re.sub(r" +([,.;:])", r"\1", out)
    return re.sub(r"(?m)^ +", "", out).strip()


def _secure_write(conn: sqlite3.Connection, statements: Iterable[tuple[str, tuple]]) -> None:
    """Run writes with SQLite's secure_delete on (freed space is zeroed),
    then fold the WAL back so old page images don't linger in it."""
    previous = conn.execute("PRAGMA secure_delete").fetchone()[0]
    conn.execute("PRAGMA secure_delete = ON")
    try:
        own = not conn.in_transaction
        if own:
            conn.execute("BEGIN IMMEDIATE")
        try:
            for sql, params in statements:
                conn.execute(sql, params)
        except BaseException:
            if own:
                conn.execute("ROLLBACK")
            raise
        if own:
            conn.execute("COMMIT")
    finally:
        conn.execute(f"PRAGMA secure_delete = {int(previous)}")
    if not conn.in_transaction:
        try:
            conn.execute("PRAGMA wal_checkpoint(TRUNCATE)")
        except sqlite3.DatabaseError:
            pass


def remove_path(path: Path) -> None:
    """Delete a folder (or one file) of raw content for good: not to the
    Trash. The one place shredding removes files, for meetings and for
    recordings that never became one (``meeting_unfiled``). Raises
    ShredError if anything is left."""
    if path.is_symlink():
        raise ShredError(f"refusing to follow a link: {path}")
    if not path.exists():
        return
    try:
        if path.is_dir():
            shutil.rmtree(path)
        else:
            path.unlink()
    except OSError as exc:
        raise ShredError(f"could not delete {path}: {exc}") from exc


def shred(
    conn: sqlite3.Connection,
    meeting_id: int,
    *,
    meetings_base: Path,
    recordings_dir: Path,
    reason: str = "manual",
    now: Optional[datetime] = None,
    forget_review: bool = False,
) -> dict[str, Any]:
    """Destroy a meeting's raw content and leave a tombstone. Returns it.

    Files go first (any failure raises ShredError and leaves the database
    as it was, to be retried); then the raw fields are emptied and combined
    transcripts removed in one transaction. ``forget_review`` also empties
    the review (used when a meeting the user trashed is purged).
    """
    now = now or _now()
    row = conn.execute("SELECT * FROM meetings WHERE id = ?", (meeting_id,)).fetchone()
    if row is None:
        raise KeyError(meeting_id)
    if row["shredded_at"]:
        return meeting_store._loads(row["shred_json"], {})
    raw = raw_content(conn, meeting_id, meetings_base=meetings_base, recordings_dir=recordings_dir)
    assert raw is not None
    labels = [b["label"] for b in meetings.bookmarks(row["folder"]) if b.get("label")]
    files = raw.files()
    for hook in BEFORE_SHRED_HOOKS:
        try:
            hook(conn, meeting_id, raw)
        except Exception:  # noqa: BLE001 - a hook may never stop a shred
            logging.getLogger(__name__).exception("meeting M%s: before-shred hook failed", meeting_id)
    for folder in ([raw.folder] if raw.folder is not None else []) + raw.recording_folders:
        remove_path(folder)
    policy = settings(conn)
    tombstone = {
        "shredded_at": _iso(now),
        "reason": reason,
        "policy_days": policy["days_after_review"] if reason in ("reviewed", "unreviewed") else None,
        "bookmark_labels": labels,
        "removed": {
            "fields": [f for f in RAW_FIELDS if row[f] not in (None, "", "[]")],
            "text_chars": raw.text_chars,
            "files": files,
            "folders": [str(p) for p in ([raw.folder] if raw.folder else []) + raw.recording_folders],
            "combined_groups": raw.combined_keys,
            "cloud": "pending" if raw.cloud_record else "none",
        },
        "not_removed": [raw.folder_outside] if raw.folder_outside else [],
    }
    review = meeting_store._loads(row["review_json"], {})
    if forget_review:
        review = {"corrections": review.get("corrections", [])}
        summary = ""
    else:
        for key in meeting_store.LIST_FIELDS:
            if isinstance(review.get(key), list):
                review[key] = [s for s in (strip_timestamps(str(x)) for x in review[key]) if s]
        summary = strip_timestamps(row["summary"] or "")
    video = meeting_store._loads(row["video_json"], {})
    sets = [f"{name} = ?" for name in RAW_FIELDS]
    values: list[Any] = list(RAW_FIELDS.values())
    sets += [
        "auto_summary_status = ?", "folder = ?", "video_json = ?", "summary = ?", "review_json = ?",
        "shredded_at = ?", "shred_json = ?", "cloud_stripped_at = ?", "updated_at = ?",
    ]
    values += [
        "shredded" if row["auto_summary"] else (row["auto_summary_status"] or ""),
        "",
        json.dumps({"status": "shredded"} if video else {}),
        summary,
        json.dumps(review, ensure_ascii=False),
        _iso(now),
        json.dumps(tombstone, ensure_ascii=False),
        None if raw.cloud_record else _iso(now),
        _iso(now),
    ]
    statements: list[tuple[str, tuple]] = [
        (f"UPDATE meetings SET {', '.join(sets)} WHERE id = ?", (*values, meeting_id)),
    ]
    statements += [("DELETE FROM meeting_combined WHERE group_key = ?", (k,)) for k in raw.combined_keys]
    _secure_write(conn, statements)
    return tombstone


def run_due(
    conn: sqlite3.Connection, *, meetings_base: Path, recordings_dir: Path, now: Optional[datetime] = None, log=None
) -> list[int]:
    """Shred every meeting ``plan`` lists as due. Returns their ids."""
    now = now or _now()
    done = []
    for item in plan(conn, now):
        if item["status"] != "due":
            continue
        try:
            shred(conn, item["meeting_id"], meetings_base=meetings_base, recordings_dir=recordings_dir,
                  reason=item["reason"], now=now)
        except ShredError as exc:
            if log is not None:
                log.warning("meeting M%s: shred postponed: %s", item["meeting_id"], exc)
            continue
        done.append(item["meeting_id"])
    return done


def is_shredded_external(conn: sqlite3.Connection, external_id: str) -> Optional[int]:
    """The id of the shredded meeting with this external id, if any."""
    row = conn.execute(
        "SELECT id FROM meetings WHERE external_id = ? AND shredded_at IS NOT NULL", (external_id,)
    ).fetchone()
    return int(row["id"]) if row else None


# ---------------------------------------------------------------------------
# iCloud copies (the Mac app strips them; see MeetingInbox)
# ---------------------------------------------------------------------------

def cloud_pending(conn: sqlite3.Connection) -> list[dict[str, Any]]:
    return [
        {"meeting_id": int(r["id"]), "record_meeting_id": r["external_id"], "shredded_at": r["shredded_at"]}
        for r in conn.execute(
            "SELECT id, external_id, shredded_at FROM meetings WHERE shredded_at IS NOT NULL "
            "AND cloud_stripped_at IS NULL AND external_id IS NOT NULL ORDER BY shredded_at"
        ).fetchall()
    ]


def cloud_done(conn: sqlite3.Connection, record_meeting_ids: Iterable[str], now: Optional[datetime] = None) -> int:
    stamp = _iso(now or _now())
    n = 0
    for external in record_meeting_ids:
        row = conn.execute(
            "SELECT id, shred_json FROM meetings WHERE external_id = ? AND shredded_at IS NOT NULL", (external,)
        ).fetchone()
        if row is None:
            continue
        tomb = meeting_store._loads(row["shred_json"], {})
        tomb.setdefault("removed", {})["cloud"] = "stripped"
        conn.execute(
            "UPDATE meetings SET cloud_stripped_at = ?, shred_json = ? WHERE id = ?",
            (stamp, json.dumps(tomb, ensure_ascii=False), row["id"]),
        )
        n += 1
    return n


def cloud_restrip(conn: sqlite3.Connection, external_id: str) -> None:
    """A shredded meeting's record came back with content (an old device
    sent it again): strip it again."""
    conn.execute(
        "UPDATE meetings SET cloud_stripped_at = NULL WHERE external_id = ? AND shredded_at IS NOT NULL",
        (external_id,),
    )


# ---------------------------------------------------------------------------
# Backups
# ---------------------------------------------------------------------------

def scrub_connection(conn: sqlite3.Connection, *, only_if_enabled: bool = True) -> bool:
    """Remove every meeting's raw content from a database *copy* (a backup
    being made), then VACUUM so no freed page still holds it. With
    ``only_if_enabled``, does nothing unless the copy has shredding on.
    Returns whether it scrubbed. Never call this on the live database."""
    tables = {r[0] for r in conn.execute("SELECT name FROM sqlite_master WHERE type = 'table'").fetchall()}
    if "meetings" not in tables:
        return False
    if only_if_enabled:
        if "meeting_shred_settings" not in tables:
            return False
        row = conn.execute("SELECT enabled FROM meeting_shred_settings WHERE id = 1").fetchone()
        if not row or not row[0]:
            return False
    cols = {r[1] for r in conn.execute("PRAGMA table_info(meetings)").fetchall()}
    sets = [f"{name} = ?" for name in RAW_FIELDS if name in cols]
    values = [value for name, value in RAW_FIELDS.items() if name in cols]
    conn.execute("PRAGMA secure_delete = ON")
    conn.execute(f"UPDATE meetings SET {', '.join(sets)}", values)
    if "meeting_combined" in tables:
        conn.execute("DELETE FROM meeting_combined")
    if "meeting_trial" in tables:
        import meeting_crypto_trial  # the trial's plaintext hashes go too

        meeting_crypto_trial.scrub(conn)
    if conn.in_transaction:
        conn.commit()
    conn.execute("VACUUM")
    return True


def backup_exclusions(meetings_base: Path, recordings_dir: Path, db_path: Path) -> list[Path]:
    """What Time Machine must skip while shredding is on: the meeting
    folders, the recorder's working folders, and the live database (its
    scrubbed snapshots in ``backups/`` are still backed up)."""
    return [
        meetings_base,
        recordings_dir,
        db_path,
        db_path.with_name(db_path.name + "-wal"),
        db_path.with_name(db_path.name + "-shm"),
    ]


def set_time_machine_exclusions(paths: Iterable[Path], exclude: bool) -> list[str]:
    """Add (or remove) sticky Time Machine exclusions. macOS only; quiet
    elsewhere and when tmutil is missing. Returns the paths changed."""
    if sys.platform != "darwin" or os.environ.get("AGENDA_SKIP_TMUTIL"):
        return []
    tmutil = shutil.which("tmutil")
    if not tmutil:
        return []
    changed = []
    for path in paths:
        if not path.exists():
            continue
        result = subprocess.run(
            [tmutil, "addexclusion" if exclude else "removeexclusion", str(path)],
            capture_output=True, text=True, check=False,
        )
        if result.returncode == 0:
            changed.append(str(path))
    return changed
