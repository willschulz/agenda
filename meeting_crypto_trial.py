"""Crypto-shredding trial: shadow copies of raw meeting content under
per-meeting keys, checked continuously, while plaintext stays authoritative.

Crypto-shredding (each meeting's raw content encrypted under its own key;
shredding = destroying the key) makes every copy Agenda can't reach
(iCloud, Time Machine, other backups) unreadable once the key is gone. Its
risk is the opposite one: a key lost early loses a meeting early. Before it
becomes the way Agenda stores meetings, it runs as a trial beside the
plain-file shredding in ``meeting_shred``, which stays exactly as it is.

Division of work:

- The native apps hold the keys (Keychain) and do all the cryptography.
  The Mac app's shadow worker asks this module for a work list
  (``work``), seals, checks and destroys shadows, and reports what it
  found (``report``). The server never sees a key.
- This module decides what to do and when, keeps the ledger, and is the
  one place that says which outcome would have lost a meeting
  (``would_lose``), which only means the trial couldn't tell
  (``coverage``), and which is fine (``ok`` / ``info``).

The ledger never holds meeting content. It holds SHA-256 hashes of the raw
content while the meeting is alive (to check shadows against), and drops
them when the meeting's key is destroyed. Every event is also appended to
``ShredTrial/events.jsonl`` beside the database, a log that survives even
when the database itself is restored from an older copy.
"""

from __future__ import annotations

import hashlib
import json
import logging
import os
import re
import sqlite3
from dataclasses import dataclass
from datetime import datetime, timedelta, timezone
from pathlib import Path
from typing import Any, Iterable, Optional

import meeting_shred

log = logging.getLogger(__name__)

# An iPhone's key may take this long to reach the Mac through iCloud
# Keychain before its absence counts as a would-be loss.
KEY_SYNC_GRACE_HOURS = 24
# A live meeting without a shadow for this long is a coverage gap.
UNSEALED_GRACE_HOURS = 24
# Every shadow is fully decrypted and re-hashed this often.
VERIFY_INTERVAL_HOURS = 24
# A shredded meeting whose shadow hasn't had its final check by then.
FINAL_OVERDUE_DAYS = 7
# Earlier plaintext digests kept per meeting (tells a shadow that lagged an
# edit apart from one that holds something else).
DIGEST_HISTORY = 8
# First-time seals handed out per work list (existing meetings when the
# trial is switched on), so the backlog doesn't stall the Mac.
FIRST_SEALS_PER_PASS = 3
FIRST_SEAL_BYTES_PER_PASS = 1 << 30
# The review bar (see summary()).
TRIAL_DAYS = 90

OK, INFO, COVERAGE, WOULD_LOSE = "ok", "info", "coverage", "would_lose"

SCHEMA = [
    """CREATE TABLE IF NOT EXISTS meeting_crypto_trial_settings (
      id          INTEGER PRIMARY KEY CHECK (id = 1),
      enabled     INTEGER NOT NULL DEFAULT 0,
      started_at  TEXT,
      updated_at  TEXT NOT NULL
    )""",
    """CREATE TABLE IF NOT EXISTS meeting_trial (
      meeting_id      INTEGER PRIMARY KEY,
      key_name        TEXT NOT NULL,
      key_origin      TEXT NOT NULL DEFAULT 'mac',
      created_at      TEXT NOT NULL,
      expected_at     TEXT,
      plain_digest    TEXT,
      digest_history  TEXT NOT NULL DEFAULT '[]',
      sealed_digest   TEXT,
      sealed_at       TEXT,
      sealed_by       TEXT,
      verified_at     TEXT,
      final_digest    TEXT,
      final_result    TEXT,
      final_at        TEXT,
      destroyed_at    TEXT
    )""",
    """CREATE TABLE IF NOT EXISTS meeting_trial_expected (
      external_id  TEXT PRIMARY KEY,
      key_name     TEXT NOT NULL,
      sent_at      TEXT NOT NULL
    )""",
    """CREATE TABLE IF NOT EXISTS meeting_trial_events (
      id          INTEGER PRIMARY KEY AUTOINCREMENT,
      ts          TEXT NOT NULL,
      meeting_id  INTEGER,
      key_name    TEXT,
      device      TEXT,
      kind        TEXT NOT NULL,
      severity    TEXT NOT NULL,
      detail_json TEXT NOT NULL DEFAULT '{}'
    )""",
    """CREATE TABLE IF NOT EXISTS meeting_trial_conditions (
      meeting_id  INTEGER NOT NULL,
      device      TEXT NOT NULL,
      kind        TEXT NOT NULL,
      severity    TEXT NOT NULL,
      since       TEXT NOT NULL,
      last_seen   TEXT NOT NULL,
      PRIMARY KEY (meeting_id, device, kind)
    )""",
    """CREATE TABLE IF NOT EXISTS meeting_trial_devices (
      device      TEXT PRIMARY KEY,
      platform    TEXT NOT NULL,
      capability  TEXT NOT NULL DEFAULT 'unknown',
      first_seen  TEXT NOT NULL,
      last_seen   TEXT NOT NULL,
      counts_json TEXT NOT NULL DEFAULT '{}'
    )""",
    """CREATE TABLE IF NOT EXISTS meeting_trial_hashes (
      meeting_id  INTEGER NOT NULL,
      member      TEXT NOT NULL,
      size        INTEGER NOT NULL,
      mtime_ns    INTEGER NOT NULL,
      sha256      TEXT NOT NULL,
      PRIMARY KEY (meeting_id, member)
    )""",
]

# Outcomes a device reports, and kinds of events this module records.
RESULTS = {"ok", "key_missing", "decrypt_failed", "mismatch", "ciphertext_missing", "changed", "error"}
_SAFE_KEY = re.compile(r"[^A-Za-z0-9._-]")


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


def _loads(text: Any, default: Any) -> Any:
    try:
        value = json.loads(text) if text else default
    except (TypeError, ValueError):
        return default
    return value if isinstance(value, type(default)) else default


# ---------------------------------------------------------------------------
# Schema and settings
# ---------------------------------------------------------------------------

def migrate(conn: sqlite3.Connection) -> None:
    for sql in SCHEMA:
        conn.execute(sql)
    if conn.execute("SELECT 1 FROM meeting_crypto_trial_settings WHERE id = 1").fetchone() is None:
        # Off everywhere until switched on: it is an experiment, not a default.
        conn.execute(
            "INSERT INTO meeting_crypto_trial_settings (id, enabled, started_at, updated_at) VALUES (1, 0, NULL, ?)",
            (_iso(_now()),),
        )


def settings(conn: sqlite3.Connection) -> dict[str, Any]:
    row = conn.execute("SELECT * FROM meeting_crypto_trial_settings WHERE id = 1").fetchone()
    if row is None:
        return {"enabled": False, "started_at": None}
    return {"enabled": bool(row["enabled"]), "started_at": row["started_at"]}


def set_enabled(conn: sqlite3.Connection, enabled: bool, now: Optional[datetime] = None) -> dict[str, Any]:
    """Switch the trial on or off. Switching on starts the clock (once: a
    later off/on keeps the first start, and the log says when it was off).
    Switching off has every shadow and key destroyed on the next pass."""
    now = now or _now()
    current = settings(conn)
    if bool(enabled) == current["enabled"]:
        return current
    started = current["started_at"] or (_iso(now) if enabled else None)
    conn.execute(
        "UPDATE meeting_crypto_trial_settings SET enabled = ?, started_at = ?, updated_at = ? WHERE id = 1",
        (1 if enabled else 0, started, _iso(now)),
    )
    record_event(conn, None, None, None, "trial_on" if enabled else "trial_off", INFO, {}, now)
    return settings(conn)


# ---------------------------------------------------------------------------
# The log
# ---------------------------------------------------------------------------

def log_path(conn: sqlite3.Connection) -> Optional[Path]:
    """``ShredTrial/events.jsonl`` beside the database (or under
    ``AGENDA_SHRED_TRIAL_DIR``); None for an in-memory database."""
    override = os.environ.get("AGENDA_SHRED_TRIAL_DIR")
    if override:
        return Path(override).expanduser() / "events.jsonl"
    row = conn.execute("PRAGMA database_list").fetchone()
    if not row or not row[2]:
        return None
    return Path(row[2]).parent / "ShredTrial" / "events.jsonl"


def record_event(
    conn: sqlite3.Connection,
    meeting_id: Optional[int],
    key_name: Optional[str],
    device: Optional[str],
    kind: str,
    severity: str,
    detail: dict[str, Any],
    now: datetime,
) -> None:
    stamp = _iso(now)
    conn.execute(
        "INSERT INTO meeting_trial_events (ts, meeting_id, key_name, device, kind, severity, detail_json) "
        "VALUES (?, ?, ?, ?, ?, ?, ?)",
        (stamp, meeting_id, key_name, device, kind, severity, json.dumps(detail, sort_keys=True)),
    )
    path = log_path(conn)
    if path is None:
        return
    line = {"ts": stamp, "meeting_id": meeting_id, "key": key_name, "device": device,
            "kind": kind, "severity": severity, **({"detail": detail} if detail else {})}
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        with path.open("a", encoding="utf-8") as fh:
            fh.write(json.dumps(line, sort_keys=True) + "\n")
    except OSError as exc:
        log.warning("shred trial log not written: %s", exc)


def _open_condition(
    conn: sqlite3.Connection, row: Optional[sqlite3.Row], device: str, kind: str, severity: str,
    detail: dict[str, Any], now: datetime,
) -> None:
    """Record a problem once when it starts; later sightings only touch it."""
    meeting_id = int(row["meeting_id"]) if row is not None else 0
    existing = conn.execute(
        "SELECT 1 FROM meeting_trial_conditions WHERE meeting_id = ? AND device = ? AND kind = ?",
        (meeting_id, device, kind),
    ).fetchone()
    if existing:
        conn.execute(
            "UPDATE meeting_trial_conditions SET last_seen = ? WHERE meeting_id = ? AND device = ? AND kind = ?",
            (_iso(now), meeting_id, device, kind),
        )
        return
    conn.execute(
        "INSERT INTO meeting_trial_conditions (meeting_id, device, kind, severity, since, last_seen) "
        "VALUES (?, ?, ?, ?, ?, ?)",
        (meeting_id, device, kind, severity, _iso(now), _iso(now)),
    )
    record_event(conn, meeting_id or None, row["key_name"] if row is not None else None, device, kind,
                 severity, detail, now)


def _close_conditions(
    conn: sqlite3.Connection, row: sqlite3.Row, device: Optional[str], kinds: Iterable[str], now: datetime
) -> None:
    kinds = list(kinds)
    sql = "SELECT * FROM meeting_trial_conditions WHERE meeting_id = ? AND kind IN (%s)" % ",".join("?" * len(kinds))
    params: list[Any] = [row["meeting_id"], *kinds]
    if device is not None:
        sql += " AND device = ?"
        params.append(device)
    for cond in conn.execute(sql, params).fetchall():
        conn.execute(
            "DELETE FROM meeting_trial_conditions WHERE meeting_id = ? AND device = ? AND kind = ?",
            (cond["meeting_id"], cond["device"], cond["kind"]),
        )
        since = _parse(cond["since"]) or now
        record_event(conn, row["meeting_id"], row["key_name"], cond["device"], "resolved", INFO,
                     {"was": cond["kind"], "open_hours": round((now - since).total_seconds() / 3600, 2)}, now)


# ---------------------------------------------------------------------------
# What is sealed: members and the digest
# ---------------------------------------------------------------------------

@dataclass
class Member:
    name: str
    sha256: str
    size: int
    path: Optional[str] = None  # files; other members are served by member_bytes()

    def as_dict(self) -> dict[str, Any]:
        out: dict[str, Any] = {"name": self.name, "sha256": self.sha256, "size": self.size}
        if self.path:
            out["path"] = self.path
        return out


def digest(members: Iterable[Member]) -> str:
    """One hash for a meeting's raw content: SHA-256 over the sorted lines
    ``name<TAB>sha256<TAB>size<LF>``. The native shadow code computes the
    same (``MeetingShadow.digest``); both test suites share a vector."""
    lines = sorted(f"{m.name}\t{m.sha256}\t{m.size}\n" for m in members)
    return hashlib.sha256("".join(lines).encode("utf-8")).hexdigest()


def _field_bytes(value: Any) -> Optional[bytes]:
    if value in (None, "", "[]"):
        return None
    return str(value).encode("utf-8")


def _combined_bytes(row: sqlite3.Row) -> bytes:
    return json.dumps({"combined_json": row["combined_json"], "markdown": row["markdown"]},
                      sort_keys=True, ensure_ascii=False).encode("utf-8")


def _file_members(conn: sqlite3.Connection, meeting_id: int, prefix: str, folder: Path) -> list[Member]:
    out = []
    if not folder.is_dir():
        return out
    for path in sorted(p for p in folder.rglob("*") if p.is_file() and not p.is_symlink()):
        name = f"{prefix}/{path.relative_to(folder).as_posix()}"
        try:
            st = path.stat()
        except OSError:
            continue
        cached = conn.execute(
            "SELECT sha256 FROM meeting_trial_hashes WHERE meeting_id = ? AND member = ? AND size = ? AND mtime_ns = ?",
            (meeting_id, name, st.st_size, st.st_mtime_ns),
        ).fetchone()
        if cached:
            sha = cached["sha256"]
        else:
            h = hashlib.sha256()
            try:
                with path.open("rb") as fh:
                    for chunk in iter(lambda: fh.read(1 << 20), b""):
                        h.update(chunk)
            except OSError:
                continue
            sha = h.hexdigest()
            conn.execute(
                "INSERT OR REPLACE INTO meeting_trial_hashes (meeting_id, member, size, mtime_ns, sha256) "
                "VALUES (?, ?, ?, ?, ?)",
                (meeting_id, name, st.st_size, st.st_mtime_ns, sha),
            )
        out.append(Member(name, sha, st.st_size, str(path)))
    return out


def members_of(conn: sqlite3.Connection, raw: meeting_shred.RawContent) -> list[Member]:
    """Every piece of ``raw`` (meeting_shred's one definition of a
    meeting's raw content), hashed."""
    row = conn.execute("SELECT * FROM meetings WHERE id = ?", (raw.meeting_id,)).fetchone()
    if row is None:
        return []
    out: list[Member] = []
    for name in raw.fields:
        data = _field_bytes(row[name])
        if data is not None:
            out.append(Member(f"field/{name}", hashlib.sha256(data).hexdigest(), len(data)))
    if raw.folder is not None:
        out += _file_members(conn, raw.meeting_id, "folder", raw.folder)
    for folder in raw.recording_folders:
        out += _file_members(conn, raw.meeting_id, f"recorder/{folder.name}", folder)
    for key in raw.combined_keys:
        combined = conn.execute("SELECT * FROM meeting_combined WHERE group_key = ?", (key,)).fetchone()
        if combined is not None:
            data = _combined_bytes(combined)
            out.append(Member(f"combined/{key}", hashlib.sha256(data).hexdigest(), len(data)))
    return out


def member_bytes(conn: sqlite3.Connection, meeting_id: int, name: str) -> Optional[bytes]:
    """The plaintext of a database member (a raw field or a combined
    transcript), for the worker to seal. Files are read from their path."""
    if name.startswith("field/"):
        field = name[len("field/"):]
        if field not in meeting_shred.RAW_FIELDS:
            return None
        row = conn.execute(f"SELECT {field} FROM meetings WHERE id = ?", (meeting_id,)).fetchone()
        return _field_bytes(row[0]) if row else None
    if name.startswith("combined/"):
        key = name[len("combined/"):]
        row = conn.execute("SELECT * FROM meeting_combined WHERE group_key = ?", (key,)).fetchone()
        if row is None or meeting_id not in _loads(row["meeting_ids_json"], []):
            return None
        return _combined_bytes(row)
    return None


def key_name_for(row: sqlite3.Row) -> str:
    """The Keychain account of a key the Mac makes for a meeting: ``m-`` and
    its external id; says nothing about the meeting. Keys the iPhone makes
    are ``p-…`` (``MeetingShadow.keyName``), so a Mac that never heard a
    meeting's key came from the iPhone makes a separate item rather than
    one that iCloud Keychain would merge with the iPhone's."""
    ident = row["external_id"] or row["stable_uuid"] or f"id{row['id']}"
    return "m-" + _SAFE_KEY.sub("_", str(ident))[:120]


# ---------------------------------------------------------------------------
# The ledger
# ---------------------------------------------------------------------------

def _row(conn: sqlite3.Connection, meeting_id: int) -> Optional[sqlite3.Row]:
    return conn.execute("SELECT * FROM meeting_trial WHERE meeting_id = ?", (meeting_id,)).fetchone()


def _ensure_row(conn: sqlite3.Connection, meeting: sqlite3.Row, now: datetime) -> sqlite3.Row:
    row = _row(conn, int(meeting["id"]))
    if row is not None and row["destroyed_at"] and not meeting["shredded_at"]:
        # Its shadow went when the trial was switched off; it is back on.
        conn.execute(
            "UPDATE meeting_trial SET created_at = ?, destroyed_at = NULL, sealed_digest = NULL, sealed_at = NULL, "
            "sealed_by = NULL, verified_at = NULL, final_digest = NULL, final_result = NULL, final_at = NULL "
            "WHERE meeting_id = ?",
            (_iso(now), row["meeting_id"]),
        )
        row = _row(conn, int(meeting["id"]))
    if row is not None:
        return row
    key_name, origin, expected_at = key_name_for(meeting), "mac", None
    if meeting["external_id"]:
        exp = conn.execute(
            "SELECT * FROM meeting_trial_expected WHERE external_id = ?", (meeting["external_id"],)
        ).fetchone()
        if exp is not None:
            key_name, origin, expected_at = exp["key_name"], "iphone", exp["sent_at"]
            conn.execute("DELETE FROM meeting_trial_expected WHERE external_id = ?", (meeting["external_id"],))
    conn.execute(
        "INSERT INTO meeting_trial (meeting_id, key_name, key_origin, created_at, expected_at) VALUES (?, ?, ?, ?, ?)",
        (int(meeting["id"]), key_name, origin, _iso(now), expected_at),
    )
    return _row(conn, int(meeting["id"]))  # type: ignore[return-value]


def _note_digest(conn: sqlite3.Connection, row: sqlite3.Row, value: str) -> None:
    if row["plain_digest"] == value:
        return
    history = _loads(row["digest_history"], [])
    if row["plain_digest"]:
        history = ([row["plain_digest"]] + [d for d in history if d != row["plain_digest"]])[:DIGEST_HISTORY]
    conn.execute(
        "UPDATE meeting_trial SET plain_digest = ?, digest_history = ? WHERE meeting_id = ?",
        (value, json.dumps(history), row["meeting_id"]),
    )


def before_shred(conn: sqlite3.Connection, meeting_id: int, raw: meeting_shred.RawContent) -> None:
    """meeting_shred calls this just before deleting anything: remember
    what the plaintext was at the moment of shredding, so the shadow can be
    checked against it afterwards (and its key then destroyed).

    Does nothing while the trial is off (its shadows are being discarded
    anyway): hashing a meeting's files may take a while, and a shred must
    not wait on the trial."""
    if not settings(conn)["enabled"]:
        return
    row = _row(conn, meeting_id)
    if row is None:
        meeting = conn.execute("SELECT * FROM meetings WHERE id = ?", (meeting_id,)).fetchone()
        if meeting is None:
            return
        row = _ensure_row(conn, meeting, _now())
    if row["destroyed_at"]:
        return
    final = digest(members_of(conn, raw))
    _note_digest(conn, row, final)
    conn.execute("UPDATE meeting_trial SET final_digest = ? WHERE meeting_id = ?", (final, meeting_id))


meeting_shred.BEFORE_SHRED_HOOKS.append(before_shred)


def _touch_device(conn: sqlite3.Connection, device: str, platform: str, now: datetime,
                  count: Optional[str] = None, capability: Optional[str] = None) -> None:
    row = conn.execute("SELECT * FROM meeting_trial_devices WHERE device = ?", (device,)).fetchone()
    if row is None:
        conn.execute(
            "INSERT INTO meeting_trial_devices (device, platform, first_seen, last_seen) VALUES (?, ?, ?, ?)",
            (device, platform, _iso(now), _iso(now)),
        )
        record_event(conn, None, None, device, "device_seen", INFO, {"platform": platform}, now)
        row = conn.execute("SELECT * FROM meeting_trial_devices WHERE device = ?", (device,)).fetchone()
    counts = _loads(row["counts_json"], {})
    if count:
        counts[count] = counts.get(count, 0) + 1
    conn.execute(
        "UPDATE meeting_trial_devices SET last_seen = ?, counts_json = ?, capability = COALESCE(?, capability) "
        "WHERE device = ?",
        (_iso(now), json.dumps(counts, sort_keys=True), capability, device),
    )


def _leftovers(conn: sqlite3.Connection) -> bool:
    """Shadows or keys the trial still has to destroy (after it was
    switched off): ledger rows not destroyed, or iPhone keys reported for
    meetings that are filed here."""
    return conn.execute(
        "SELECT 1 FROM meeting_trial WHERE destroyed_at IS NULL "
        "UNION ALL SELECT 1 FROM meeting_trial_expected e JOIN meetings m ON m.external_id = e.external_id "
        "LIMIT 1"
    ).fetchone() is not None


def work(
    conn: sqlite3.Connection,
    *,
    device: str,
    platform: str,
    meetings_base: Path,
    recordings_dir: Path,
    now: Optional[datetime] = None,
) -> dict[str, Any]:
    """What the shadow worker on ``device`` should do now.

    Each item has an ``action``: ``seal`` (no shadow yet, or the plaintext
    changed: seal ``members``; ``create_key`` says whether this device may
    make the key), ``verify`` (decrypt everything and report the digest),
    ``check_key`` (is the key there, is the shadow there), ``final`` (the
    meeting was shredded: decrypt everything and report the digest; keep
    the key until that report is filed), ``destroy`` / ``discard`` (delete
    key and shadow without a check: after a filed final check, or when the
    meeting or the trial is gone).
    """
    now = now or _now()
    cfg = settings(conn)
    if not cfg["enabled"] and not _leftovers(conn):
        # Off, and nothing of the trial's left to destroy: no device row,
        # no event, nothing written.
        return {"enabled": False, "started_at": cfg["started_at"], "now": _iso(now), "items": []}
    _touch_device(conn, device, platform, now)
    items: list[dict[str, Any]] = []
    live_ids: set[int] = set()
    # Keys an iPhone made: their meetings get a row even with the trial
    # off, so that the key is discarded rather than left in the keychain.
    for exp in conn.execute(
        "SELECT m.* FROM meeting_trial_expected e JOIN meetings m ON m.external_id = e.external_id"
    ).fetchall():
        _ensure_row(conn, exp, now)
    if cfg["enabled"]:
        for meeting in conn.execute(
            "SELECT * FROM meetings WHERE shredded_at IS NULL ORDER BY started_at, id"
        ).fetchall():
            live_ids.add(int(meeting["id"]))
            _ensure_row(conn, meeting, now)
    first_seals, first_bytes = 0, 0
    for row in conn.execute("SELECT * FROM meeting_trial WHERE destroyed_at IS NULL ORDER BY meeting_id").fetchall():
        mid = int(row["meeting_id"])
        meeting = conn.execute("SELECT * FROM meetings WHERE id = ?", (mid,)).fetchone()
        base = {"meeting_id": mid, "key_name": row["key_name"], "key_origin": row["key_origin"]}
        if meeting is None:
            items.append({**base, "action": "discard", "reason": "meeting removed"})
            continue
        if meeting["shredded_at"]:
            items.append({**base, "action": "destroy" if row["final_result"] else "final"})
            continue
        if not cfg["enabled"]:
            items.append({**base, "action": "discard", "reason": "trial off"})
            continue
        raw = meeting_shred.raw_content(conn, mid, meetings_base=meetings_base, recordings_dir=recordings_dir)
        if raw is None:
            continue
        members = members_of(conn, raw)
        current = digest(members)
        _note_digest(conn, row, current)
        if row["sealed_digest"] != current:
            size = sum(m.size for m in members)
            if row["sealed_digest"] is None:
                if first_seals >= FIRST_SEALS_PER_PASS or (first_seals and first_bytes + size > FIRST_SEAL_BYTES_PER_PASS):
                    continue
                first_seals += 1
                first_bytes += size
            items.append({
                **base, "action": "seal", "digest": current, "members": [m.as_dict() for m in members],
                "create_key": row["key_origin"] == platform,
            })
            continue
        verified = _parse(row["verified_at"])
        if verified is None or now - verified >= timedelta(hours=VERIFY_INTERVAL_HOURS):
            items.append({**base, "action": "verify", "digest": current})
        else:
            items.append({**base, "action": "check_key"})
    _sweep(conn, now)
    return {"enabled": cfg["enabled"], "started_at": cfg["started_at"], "now": _iso(now), "items": items}


def _sweep(conn: sqlite3.Connection, now: datetime) -> None:
    """Problems nobody reports: meetings that stay unsealed, and shredded
    meetings whose final check never came."""
    if settings(conn)["enabled"]:
        cutoff = _iso(now - timedelta(hours=UNSEALED_GRACE_HOURS))
        for row in conn.execute(
            "SELECT t.* FROM meeting_trial t JOIN meetings m ON m.id = t.meeting_id "
            "WHERE t.sealed_digest IS NULL AND t.destroyed_at IS NULL AND m.shredded_at IS NULL AND t.created_at < ?",
            (cutoff,),
        ).fetchall():
            _open_condition(conn, row, "-", "unsealed_24h", COVERAGE, {}, now)
    cutoff = _iso(now - timedelta(days=FINAL_OVERDUE_DAYS))
    for row in conn.execute(
        "SELECT t.* FROM meeting_trial t JOIN meetings m ON m.id = t.meeting_id "
        "WHERE t.final_result IS NULL AND t.destroyed_at IS NULL AND m.shredded_at IS NOT NULL AND m.shredded_at < ?",
        (cutoff,),
    ).fetchall():
        _open_condition(conn, row, "-", "final_overdue", COVERAGE, {}, now)


# ---------------------------------------------------------------------------
# Reports from devices, and what they mean
# ---------------------------------------------------------------------------

_PROBLEMS = ("key_missing", "key_not_synced", "key_sync_wait", "decrypt_failed", "mismatch",
             "ciphertext_missing", "seal_failed")


def _key_missing(conn, row, device, platform, now, detail) -> None:
    """A key that should be on ``device`` isn't. On the Mac, an iPhone's
    key that hasn't arrived yet is a wait (for a while), not a loss."""
    sent = _parse(row["expected_at"]) or _parse(row["created_at"]) or now
    waiting = (
        row["key_origin"] == "iphone" and platform == "mac" and row["sealed_digest"] is None
        and now - sent < timedelta(hours=KEY_SYNC_GRACE_HOURS)
    )
    if waiting:
        _open_condition(conn, row, device, "key_sync_wait", INFO, detail, now)
        return
    _close_conditions(conn, row, device, ["key_sync_wait"], now)
    kind = "key_not_synced" if row["key_origin"] != platform and row["sealed_digest"] is None else "key_missing"
    _open_condition(conn, row, device, kind, WOULD_LOSE, {**detail, "origin": row["key_origin"]}, now)


def _final(conn, row, device, result, reported, now, detail) -> None:
    final = row["final_digest"]
    history = _loads(row["digest_history"], [])
    if result == "ok":
        if not final:
            # No digest was taken at shred time (the hook failed): the
            # trial can't tell.
            kind, severity = "final_unchecked", COVERAGE
        elif reported == final:
            kind, severity = "final_ok", OK
        elif reported and (reported in history or reported == row["plain_digest"]):
            kind, severity = "stale_at_shred", COVERAGE
        else:
            kind, severity = "mismatch_at_shred", WOULD_LOSE
    elif result in ("ciphertext_missing", "key_missing") and row["sealed_digest"] is None:
        kind, severity = "never_sealed_at_shred", COVERAGE
    elif result in ("key_missing", "decrypt_failed", "ciphertext_missing", "mismatch"):
        kind, severity = f"{result}_at_shred", WOULD_LOSE
    else:
        kind, severity = "final_error", COVERAGE
    conn.execute(
        "UPDATE meeting_trial SET final_result = ?, final_at = ? WHERE meeting_id = ?",
        (kind, _iso(now), row["meeting_id"]),
    )
    record_event(conn, row["meeting_id"], row["key_name"], device, kind, severity, detail, now)
    _close_conditions(conn, row, None, ["final_overdue"], now)


def report(conn: sqlite3.Connection, item: dict[str, Any], now: Optional[datetime] = None) -> dict[str, Any]:
    """Take one result from a device's shadow worker. Returns
    ``{"kind", "severity"}`` of what it was filed as."""
    now = now or _now()
    device = str(item.get("device") or "?")[:80]
    platform = str(item.get("platform") or "mac")[:20]
    event = item.get("event")
    result = item.get("result") or "ok"
    if result not in RESULTS:
        result = "error"
    detail = {k: item[k] for k in ("detail", "phase") if item.get(k)}
    if item.get("detail"):
        detail["detail"] = str(item["detail"])[:500]

    if event == "capability":
        capability = str(item.get("capability") or "unknown")[:40]
        _touch_device(conn, device, platform, now, capability=capability)
        dummy = {"meeting_id": 0, "key_name": None}
        if capability == "ok":
            _close_conditions(conn, dummy, device, ["device_unusable"], now)  # type: ignore[arg-type]
            return {"kind": "capability", "severity": OK}
        _open_condition(conn, dummy, device, "device_unusable", COVERAGE,  # type: ignore[arg-type]
                        {"capability": capability}, now)
        return {"kind": "device_unusable", "severity": COVERAGE}

    if event == "import_check":
        return _import_check(conn, item, device, platform, result, detail, now)

    try:
        meeting_id = int(item.get("meeting_id"))
    except (TypeError, ValueError):
        # An iPhone's check, forwarded by the Mac, names its meeting by id.
        found = conn.execute(
            "SELECT id FROM meetings WHERE external_id = ? ORDER BY id LIMIT 1", (str(item.get("external_id") or ""),)
        ).fetchone()
        if found is None:
            return {"kind": "unknown_meeting", "severity": INFO}
        meeting_id = int(found["id"])
    row = _row(conn, meeting_id)
    if row is None and settings(conn)["enabled"]:
        meeting = conn.execute("SELECT * FROM meetings WHERE id = ? AND shredded_at IS NULL", (meeting_id,)).fetchone()
        if meeting is not None:
            row = _ensure_row(conn, meeting, now)
    if row is None or row["destroyed_at"]:
        return {"kind": "unknown_meeting", "severity": INFO}
    reported = item.get("digest")

    if event == "sealed":
        first = row["sealed_digest"] is None
        conn.execute(
            "UPDATE meeting_trial SET sealed_digest = ?, sealed_at = ?, sealed_by = ?, verified_at = ? WHERE meeting_id = ?",
            (reported, _iso(now), device, _iso(now), meeting_id),
        )
        _touch_device(conn, device, platform, now, "seal")
        if first and row["key_origin"] != platform:
            sent = _parse(row["expected_at"])
            detail["key_arrived_after_hours"] = round((now - sent).total_seconds() / 3600, 2) if sent else None
        if item.get("key_created"):
            detail["key_created"] = True
        _close_conditions(conn, row, device, _PROBLEMS, now)
        _close_conditions(conn, row, "-", ["unsealed_24h"], now)
        record_event(conn, meeting_id, row["key_name"], device, "sealed" if first else "resealed", INFO, detail, now)
        return {"kind": "sealed", "severity": INFO}

    if event == "seal_failed":
        _touch_device(conn, device, platform, now, "seal_failed")
        if result == "key_missing":
            _key_missing(conn, row, device, platform, now, detail)
            return {"kind": "key_missing", "severity": WOULD_LOSE}
        if result == "changed":
            return {"kind": "changed", "severity": INFO}  # the plaintext moved under it; next pass
        _open_condition(conn, row, device, "seal_failed", COVERAGE, detail, now)
        return {"kind": "seal_failed", "severity": COVERAGE}

    if event == "check":
        phase = item.get("phase") or "key"
        shredded = conn.execute("SELECT shredded_at FROM meetings WHERE id = ?", (meeting_id,)).fetchone()
        if shredded is not None and shredded[0]:
            # A late check (say, an iPhone's) of a meeting already shredded:
            # its key may be gone on purpose. The final check decides.
            return {"kind": "after_shred", "severity": INFO}
        _touch_device(conn, device, platform, now, f"check_{phase}")
        if result == "ok" and phase == "verify" and row["sealed_digest"] and reported != row["sealed_digest"]:
            result = "mismatch"
        if result == "ok":
            if phase == "verify":
                conn.execute("UPDATE meeting_trial SET verified_at = ? WHERE meeting_id = ?", (_iso(now), meeting_id))
            _close_conditions(conn, row, device, ("key_missing", "key_not_synced", "decrypt_failed", "mismatch",
                                                  "ciphertext_missing"), now)
            return {"kind": "ok", "severity": OK}
        if result == "key_missing":
            _key_missing(conn, row, device, platform, now, detail)
            return {"kind": "key_missing", "severity": WOULD_LOSE}
        if result in ("decrypt_failed", "mismatch", "ciphertext_missing"):
            if result == "ciphertext_missing" and row["sealed_digest"] is None:
                return {"kind": "not_sealed_yet", "severity": INFO}
            _open_condition(conn, row, device, result, WOULD_LOSE, detail, now)
            return {"kind": result, "severity": WOULD_LOSE}
        _open_condition(conn, row, device, "check_error", COVERAGE, detail, now)
        return {"kind": "check_error", "severity": COVERAGE}

    if event == "final":
        _touch_device(conn, device, platform, now, "final")
        _final(conn, row, device, result, reported, now, detail)
        kind = _row(conn, meeting_id)["final_result"]
        severity = conn.execute(
            "SELECT severity FROM meeting_trial_events WHERE meeting_id = ? AND kind = ? ORDER BY id DESC LIMIT 1",
            (meeting_id, kind),
        ).fetchone()[0]
        return {"kind": kind, "severity": severity}

    if event == "destroyed":
        _touch_device(conn, device, platform, now, "destroyed")
        conn.execute(
            "UPDATE meeting_trial SET destroyed_at = ?, plain_digest = NULL, digest_history = '[]', "
            "sealed_digest = NULL, final_digest = NULL WHERE meeting_id = ?",
            (_iso(now), meeting_id),
        )
        conn.execute("DELETE FROM meeting_trial_hashes WHERE meeting_id = ?", (meeting_id,))
        conn.execute("DELETE FROM meeting_trial_conditions WHERE meeting_id = ?", (meeting_id,))
        detail["reason"] = str(item.get("reason") or "")[:80] or None
        record_event(conn, meeting_id, row["key_name"], device, "destroyed", INFO,
                     {k: v for k, v in detail.items() if v}, now)
        return {"kind": "destroyed", "severity": INFO}

    return {"kind": "unknown_event", "severity": INFO}


def _import_check(conn, item, device, platform, result, detail, now) -> dict[str, Any]:
    """The Mac opened the sealed copy an iPhone sent with a meeting."""
    external = str(item.get("external_id") or "")[:128]
    key_name = str(item.get("key_name") or "")[:128]
    if not external or not key_name:
        return {"kind": "unknown_meeting", "severity": INFO}
    sent = _iso(_parse(item.get("sent_at")) or now)
    meeting = conn.execute("SELECT * FROM meetings WHERE external_id = ? ORDER BY id LIMIT 1", (external,)).fetchone()
    if meeting is None:
        conn.execute(
            "INSERT INTO meeting_trial_expected (external_id, key_name, sent_at) VALUES (?, ?, ?) "
            "ON CONFLICT(external_id) DO UPDATE SET key_name = excluded.key_name",
            (external, key_name, sent),
        )
        row = None
    else:
        row = _row(conn, int(meeting["id"]))
        if row is None:
            conn.execute(
                "INSERT INTO meeting_trial_expected (external_id, key_name, sent_at) VALUES (?, ?, ?) "
                "ON CONFLICT(external_id) DO NOTHING",
                (external, key_name, sent),
            )
            row = _ensure_row(conn, meeting, now)
    _touch_device(conn, device, platform, now, "check_import")
    if row is None:
        # Before the meeting is filed: remember whose key it is. The check
        # result is logged once the meeting exists (the next report).
        record_event(conn, None, key_name, device, "import_expected", INFO, {"result": result}, now)
        return {"kind": "import_expected", "severity": INFO}
    if row["key_origin"] != "iphone" and row["sealed_digest"] is None:
        conn.execute(
            "UPDATE meeting_trial SET key_origin = 'iphone', key_name = ?, expected_at = COALESCE(expected_at, ?) "
            "WHERE meeting_id = ?",
            (key_name, sent, row["meeting_id"]),
        )
        row = _row(conn, int(row["meeting_id"]))
    if result == "ok":
        _close_conditions(conn, row, device, ("key_sync_wait", "key_not_synced", "import_failed"), now)
        record_event(conn, row["meeting_id"], row["key_name"], device, "import_ok", OK, detail, now)
        return {"kind": "import_ok", "severity": OK}
    if result == "key_missing":
        _key_missing(conn, row, device, platform, now, detail)
        return {"kind": "key_missing", "severity": WOULD_LOSE}
    _open_condition(conn, row, device, "import_failed", WOULD_LOSE, {**detail, "result": result}, now)
    return {"kind": "import_failed", "severity": WOULD_LOSE}


# ---------------------------------------------------------------------------
# Summary (the API and the MCP tool)
# ---------------------------------------------------------------------------

def summary(conn: sqlite3.Connection, now: Optional[datetime] = None) -> dict[str, Any]:
    now = now or _now()
    cfg = settings(conn)
    started = _parse(cfg["started_at"])
    days = round((now - started).total_seconds() / 86400, 1) if started else 0
    rows = conn.execute(
        "SELECT t.*, m.shredded_at AS m_shredded FROM meeting_trial t LEFT JOIN meetings m ON m.id = t.meeting_id"
    ).fetchall()
    meetings = {
        "covered": len(rows),
        "live": sum(1 for r in rows if not r["m_shredded"] and not r["destroyed_at"]),
        "sealed": sum(1 for r in rows if r["sealed_digest"] and not r["destroyed_at"]),
        "iphone_keys": sum(1 for r in rows if r["key_origin"] == "iphone"),
        "final_ok": sum(1 for r in rows if r["final_result"] == "final_ok"),
        "awaiting_final": sum(1 for r in rows if r["m_shredded"] and not r["final_result"] and not r["destroyed_at"]),
        "destroyed": sum(1 for r in rows if r["destroyed_at"]),
    }
    by_severity: dict[str, dict[str, int]] = {}
    for r in conn.execute(
        "SELECT severity, kind, count(*) AS n FROM meeting_trial_events GROUP BY severity, kind"
    ).fetchall():
        by_severity.setdefault(r["severity"], {})[r["kind"]] = r["n"]
    losses = conn.execute(
        "SELECT count(*), count(DISTINCT meeting_id) FROM meeting_trial_events WHERE severity = ?", (WOULD_LOSE,)
    ).fetchone()
    unresolved = conn.execute(
        "SELECT count(DISTINCT meeting_id) FROM meeting_trial_conditions WHERE severity = ?", (WOULD_LOSE,)
    ).fetchone()[0]
    devices = []
    checks = 0
    for d in conn.execute("SELECT * FROM meeting_trial_devices ORDER BY first_seen").fetchall():
        counts = _loads(d["counts_json"], {})
        checks += sum(v for k, v in counts.items() if k.startswith("check_") or k == "final")
        devices.append({"device": d["device"], "platform": d["platform"], "capability": d["capability"],
                        "first_seen": d["first_seen"], "last_seen": d["last_seen"], "counts": counts})
    recent = [
        {"ts": e["ts"], "meeting_id": e["meeting_id"], "device": e["device"], "kind": e["kind"],
         "severity": e["severity"], **({"detail": _loads(e["detail_json"], {})} if e["detail_json"] != "{}" else {})}
        for e in conn.execute(
            "SELECT * FROM meeting_trial_events WHERE severity IN (?, ?) ORDER BY id DESC LIMIT 20",
            (WOULD_LOSE, COVERAGE),
        ).fetchall()
    ]
    open_conditions = [dict(c) for c in conn.execute(
        "SELECT * FROM meeting_trial_conditions ORDER BY since"
    ).fetchall()]
    usable = [d for d in devices if d["capability"] in ("ok", "unknown")]
    n_losses = int(losses[0])
    verdict = (
        f"{meetings['covered']} meetings, {len(usable)} device(s), {n_losses} would-be loss(es) "
        f"over {days:g} days"
    )
    if not cfg["enabled"] and not started:
        verdict = "Trial not started."
    bar = {
        "days": days >= TRIAL_DAYS,
        "no_would_be_losses": n_losses == 0,
        "final_checks": meetings["final_ok"] >= 5,
        "iphone_keys": meetings["iphone_keys"] >= 5,
        "no_open_coverage_gaps": not any(c["severity"] == COVERAGE for c in open_conditions),
    }
    return {
        **cfg,
        "days_running": days,
        "verdict": verdict,
        "meetings": meetings,
        "devices": devices,
        "checks": checks,
        "would_be_losses": {"events": n_losses, "meetings": int(losses[1]), "unresolved_meetings": int(unresolved),
                            "by_kind": by_severity.get(WOULD_LOSE, {})},
        "coverage_gaps": by_severity.get(COVERAGE, {}),
        "ok": by_severity.get(OK, {}),
        "open_conditions": open_conditions,
        "recent_problems": recent,
        "switch_bar": {**bar, "met": all(bar.values())},
        "log": str(log_path(conn) or ""),
    }


def scrub(conn: sqlite3.Connection) -> None:
    """For a backup copy (with meeting_shred.scrub_connection): drop the
    plaintext hashes. The event log and the ledger's states stay."""
    tables = {r[0] for r in conn.execute("SELECT name FROM sqlite_master WHERE type = 'table'").fetchall()}
    if "meeting_trial_hashes" in tables:
        conn.execute("DELETE FROM meeting_trial_hashes")
    if "meeting_trial" in tables:
        conn.execute(
            "UPDATE meeting_trial SET plain_digest = NULL, digest_history = '[]', sealed_digest = NULL, final_digest = NULL"
        )
