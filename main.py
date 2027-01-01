"""
Agenda -- FastAPI backend.

Run locally:
    uvicorn main:app --reload --port 8551

In the native app, PythonSupervisor (mac/Agenda) runs this server on
127.0.0.1:8552.

The server binds to localhost, which is the auth perimeter; there is no
app-level auth.
"""

from __future__ import annotations

import asyncio
import json
import logging
import os
import re
import shlex
import shutil
import signal
import sqlite3
import subprocess
import sys
import threading
import uuid
import zlib
from contextlib import asynccontextmanager, suppress
from datetime import datetime, timedelta, timezone
from pathlib import Path
from typing import Any, Callable, Literal, Optional

from fastapi import FastAPI, HTTPException, Query, Request
from fastapi.responses import FileResponse, HTMLResponse, JSONResponse, Response, StreamingResponse
from fastapi.staticfiles import StaticFiles
from pydantic import AliasChoices, BaseModel, Field, field_validator

import agent_start
import android_feedback
import board_order
import claude_statusline_setup
import custom_style
import db
import features
import insights as native_insights
import meetings
import meeting_crypto_trial
import meeting_drop
import meeting_shred
import meeting_store
import remote_devices
import remote_meetings
import suggest
import sync_recovery
import sync_tombstones
import todo_links
import todo_structure
import usage_collect
import usage_ledger
import usage_quota

LOCAL_AI_HELPER = os.environ.get("AGENDA_LOCAL_AI_HELPER", "").strip()
LLM_TITLE_THRESHOLD = 60  # chars; inputs longer than this trigger LLM generation
TITLE_MAX_WORDS = 8
TITLE_MAX_CHARACTERS = 60
LOCAL_AI_TIMEOUT_SECONDS = 45
_local_ai_availability: dict[str, Any] = {
    "status": "unavailable",
    "reason": "helper-not-configured",
}
# Completed todos with effort unset (UI "–") count at this weight in /api/stats.
DEFAULT_UNPOINTED_EFFORT = 0.25
SYNC_WIRE_SCHEMA_VERSION = 1
SYNC_TEST_PROJECT_NAME = "CloudKit Sync Test"

log = logging.getLogger("agenda")

STATIC_DIR = Path(__file__).resolve().parent / "static"
READ_ONLY = os.environ.get("AGENDA_READ_ONLY", "").lower() in {"1", "true", "yes"}

# ── Live-update (SSE) ─────────────────────────────────────────────────────────
# Every write endpoint calls _notify_change() so connected browser tabs reload
# immediately. The version counter lets the browser skip redundant reloads.
_board_version: int = 0
_board_event: asyncio.Event = asyncio.Event()


def _notify_change() -> None:
    """Increment the board version and wake all waiting SSE clients."""
    global _board_version, _board_event
    _board_version += 1
    old = _board_event
    _board_event = asyncio.Event()  # fresh event for the next wait cycle
    old.set()                        # wake all current waiters


# Uvicorn's graceful shutdown (on SIGTERM, Ctrl-C, or a --reload restart) waits
# for every open response to finish before it runs the lifespan shutdown. An
# SSE stream never finishes on its own, so one open board tab used to hang the
# server in "Waiting for connections to close" forever. When a stop signal
# arrives, _begin_shutdown() ends every stream; browsers reconnect by themselves.
_shutting_down: bool = False


def _begin_shutdown() -> None:
    """Make every SSE stream return so graceful shutdown can complete."""
    global _shutting_down
    _shutting_down = True
    _board_event.set()  # wake current waiters; they see _shutting_down and return


_SHUTDOWN_SIGNALS = (signal.SIGINT, signal.SIGTERM)


def _install_shutdown_signal_hook(loop: asyncio.AbstractEventLoop) -> Callable[[], None]:
    """Chain a handler in front of the server's own SIGINT/SIGTERM handlers.

    Lifespan startup runs after uvicorn has installed its handlers, so ours
    wraps uvicorn's: it schedules _begin_shutdown() on the event loop, then
    hands the signal on unchanged (uvicorn still sees a second Ctrl-C as a
    force quit). Returns a function that puts the previous handlers back.
    Signal handlers can only be set from the main thread; elsewhere (test
    clients run the app in a worker thread) this is a no-op.
    """
    if threading.current_thread() is not threading.main_thread():
        return lambda: None
    previous: dict[int, Any] = {}

    def handler(signum: int, frame) -> None:
        with suppress(RuntimeError):  # loop already closed
            loop.call_soon_threadsafe(_begin_shutdown)
        prev = previous.get(signum)
        if callable(prev):
            prev(signum, frame)
        elif prev == signal.SIG_DFL:
            signal.signal(signum, signal.SIG_DFL)
            signal.raise_signal(signum)

    for sig in _SHUTDOWN_SIGNALS:
        previous[sig] = signal.getsignal(sig)
        signal.signal(sig, handler)

    def restore() -> None:
        for sig, prev in previous.items():
            if signal.getsignal(sig) is handler and prev is not None:
                signal.signal(sig, prev)

    return restore


# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

def _now() -> str:
    """ISO-8601 UTC timestamp, second precision."""
    return datetime.now(timezone.utc).replace(microsecond=0).isoformat()


def note_entry(text: str, author: str = "human", ts: str | None = None) -> dict:
    """Create a canonical lab-note entry."""
    return {"ts": ts or _now(), "author": author, "text": text}


def note_text(entry) -> str:
    """Extract plain text from a lab-note entry or a legacy bare string."""
    if isinstance(entry, dict):
        return entry.get("text", "")
    return str(entry) if entry is not None else ""


def normalize_notes(items, default_ts: str | None = None) -> list:
    """Coerce a list (or JSON string) of notes to canonical entry dicts.

    Bare strings are wrapped as {ts: default_ts, author: 'human', text: s}.
    Dicts that already have a 'text' key are passed through unchanged.
    """
    if isinstance(items, str):
        try:
            items = json.loads(items or "[]")
        except Exception:
            items = []
    if not isinstance(items, list):
        return []
    result = []
    for item in items:
        if isinstance(item, dict) and "text" in item:
            result.append(item)
        elif isinstance(item, str):
            result.append({"ts": default_ts, "author": "human", "text": item})
    return result


def _notes_rev(notes: list) -> str:
    """Stable fingerprint of a todo's notes, so clients can cache note text."""
    raw = json.dumps(notes, sort_keys=True, ensure_ascii=False, separators=(",", ":"))
    return format(zlib.crc32(raw.encode("utf-8")), "08x") + format(len(raw), "x")


def _notes_latest_ts(notes: list) -> str | None:
    """The note timestamp that parses to the latest instant, as stored."""
    best, best_key = None, None
    for entry in notes:
        ts = entry.get("ts") if isinstance(entry, dict) else None
        if not isinstance(ts, str) or not ts:
            continue
        try:
            parsed = datetime.fromisoformat(ts.replace("Z", "+00:00"))
            if parsed.tzinfo is None:
                parsed = parsed.replace(tzinfo=timezone.utc)
            key = parsed.timestamp()
        except ValueError:
            continue
        if best_key is None or key > best_key:
            best, best_key = ts, key
    return best


def _summarize_todo_notes(todo: dict) -> dict:
    """Replace a todo's note text with count, latest timestamp, and revision."""
    notes = todo.pop("notes", None) or []
    todo["notes_count"] = len(notes)
    todo["notes_latest_ts"] = _notes_latest_ts(notes)
    todo["notes_rev"] = _notes_rev(notes)
    return todo


def _compute_project_deadlines(todos_by_project: dict[int, list[dict]]) -> dict[int, str | None]:
    """Return a mapping of project_id -> soonest non-completed todo deadline (or None)."""
    result: dict[int, str | None] = {}
    for pid, todos in todos_by_project.items():
        dates = [t["deadline"] for t in todos if not t["completed"] and t.get("deadline")]
        result[pid] = min(dates) if dates else None
    return result


def _project_to_dict(row) -> dict[str, Any]:
    d = dict(row)
    try:
        d["paths"] = json.loads(d.pop("paths_json") or "[]")
    except Exception:
        d["paths"] = []
    d["notes"] = normalize_notes(d.get("notes") or "[]")
    try:
        ns = json.loads(d.get("northstars") or "[]")
        d["northstars"] = ns if isinstance(ns, list) else []
    except Exception:
        d["northstars"] = []
    d["archived"] = bool(d["archived"])
    return d


def _todo_to_dict(row, calendar: Optional[bool] = None) -> dict[str, Any]:
    d = dict(row)
    # scheduled_date belongs to the Labs calendar switch: while it's off the
    # key is absent, as before the feature (the stored day is kept).
    if not (_calendar_on() if calendar is None else calendar):
        d.pop("scheduled_date", None)
    d["is_blocker"] = bool(d["is_blocker"])
    d["for_later"] = bool(d["for_later"])
    # One-release compatibility mirror for older app clients.
    d["is_followup"] = d["for_later"]
    d["in_progress"] = bool(d.get("in_progress", 0))
    d["flagged"] = bool(d.get("flagged", 0))
    d["owner"] = d.get("owner") or ""
    d["brief"] = d.get("brief") or ""
    d["running"] = bool(d.get("running", 0))
    d["awaiting_review"] = bool(d.get("awaiting_review", 0))
    d["completed"] = bool(d["completed"])
    d["touched"] = db.todo_is_touched(d)
    d["title_status"] = d.get("title_status") or ""
    d["suggestions_status"] = d.get("suggestions_status") or ""
    try:
        d["suggestions_json"] = json.loads(d.get("suggestions_json") or "[]")
        if not isinstance(d["suggestions_json"], list):
            d["suggestions_json"] = []
    except Exception:
        d["suggestions_json"] = []
    try:
        d["paths"] = json.loads(d.pop("paths_json") or "[]")
    except Exception:
        d["paths"] = []
    d["notes"] = normalize_notes(d.get("notes") or "[]")
    return d


def _sync_snapshot(conn) -> dict[str, Any]:
    """Serialize device-portable board fields, keyed by stable UUIDs.

    Local integer ids never identify anything here. A todo's id travels only
    as its display "number".
    """
    projects = conn.execute(
        "SELECT * FROM projects WHERE sync_deleted_at IS NULL "
        "ORDER BY category, display_order, id"
    ).fetchall()
    todos = conn.execute(
        "SELECT t.*, p.stable_uuid AS project_stable_uuid, "
        "parent.stable_uuid AS parent_stable_uuid "
        "FROM todos t "
        "JOIN projects p ON p.id = t.project_id "
        "LEFT JOIN todos parent ON parent.id = t.parent_id "
        "WHERE t.sync_deleted_at IS NULL AND p.sync_deleted_at IS NULL "
        "ORDER BY t.project_id, t.display_order, t.id"
    ).fetchall()
    return {
        "schema_version": SYNC_WIRE_SCHEMA_VERSION,
        "generated_at": _now(),
        "projects": [
            {
                "stable_id": row["stable_uuid"],
                "name": row["name"],
                "category": row["category"],
                "display_order": row["display_order"],
                "structure_revision": row["sync_structure_revision"],
                "notes": normalize_notes(row["notes"] or "[]"),
                "northstars": json.loads(row["northstars"] or "[]"),
                "archived": bool(row["archived"]),
                "created_at": row["created_at"],
                "updated_at": row["updated_at"],
            }
            for row in projects
        ],
        "todos": [
            {
                "stable_id": row["stable_uuid"],
                # The todo's number on this Mac (#1234), for display only:
                # clients never use it as an identity. Optional and additive
                # (older phones ignore it). The Mac's canonical reconciliation
                # treats it as additive (agendaCanonicalAdditivePayloadKeys), so
                # canonicals already in iCloud without it aren't conflicts.
                "number": row["id"],
                "project_stable_id": row["project_stable_uuid"],
                "parent_stable_id": row["parent_stable_uuid"],
                "text": row["text"],
                "is_blocker": bool(row["is_blocker"]),
                "for_later": bool(row["for_later"]),
                "is_followup": bool(row["for_later"]),
                "in_progress": bool(row["in_progress"]),
                "flagged": bool(row["flagged"]),
                "awaiting_review": bool(row["awaiting_review"]),
                "owner": row["owner"] or "",
                "brief": row["brief"] or "",
                "display_order": row["display_order"],
                "completed": bool(row["completed"]),
                "completed_at": row["completed_at"],
                "notes": normalize_notes(row["notes"] or "[]"),
                "effort": row["effort"],
                "deadline": row["deadline"],
                # The day it's planned for (the calendar, Labs): "YYYY-MM-DD"
                # or null, whether or not the switch is on here, since each
                # device has its own. Optional and additive: older phones
                # ignore it; canonicals already in iCloud without it aren't
                # conflicts (agendaCanonicalAdditivePayloadKeys) and gain it
                # at their next revision, with the board order's
                # scheduled_dates covering open todos until then.
                "scheduled_date": row["scheduled_date"]
                if "scheduled_date" in row.keys() else None,
                "created_at": row["created_at"],
                "updated_at": row["updated_at"],
            }
            for row in todos
        ],
    }


def _root_for_later(conn, parent_id: int) -> bool:
    """Walk up the parent chain to find the root todo's for_later value."""
    row = conn.execute("SELECT parent_id, for_later FROM todos WHERE id = ?", (parent_id,)).fetchone()
    if row is None:
        return False
    if row["parent_id"] is None:
        return bool(row["for_later"])
    return _root_for_later(conn, row["parent_id"])


def _next_display_order(table: str, where_sql: str, params: tuple) -> int:
    cur = db.get_conn().execute(
        f"SELECT COALESCE(MAX(display_order), -1) + 1 AS next FROM {table} WHERE {where_sql}",
        params,
    )
    return int(cur.fetchone()["next"])


def _prepend_todo_display_order(
    project_id: int, parent_id: Optional[int], for_later: bool
) -> int:
    """Place a new todo at the front of its sibling group (MIN - 10; empty → 0)."""
    cur = db.get_conn().execute(
        "SELECT COALESCE(MIN(display_order), 10) - 10 AS next FROM todos "
        "WHERE project_id = ? AND parent_id IS ? AND for_later = ?",
        (project_id, parent_id, int(for_later)),
    )
    return int(cur.fetchone()["next"])


_KNOWN_TAGS = {"fr": "FR", "bug": "BUG", "nit": "NIT"}
_TAG_RE = re.compile(r'^(fr|bug|nit):\s*', re.IGNORECASE)


def _extract_tag(raw: str) -> tuple[str, str]:
    """Return (normalized_prefix, body) if raw starts with fr:/bug:/nit:, else ('', raw)."""
    m = _TAG_RE.match(raw)
    if m:
        return f"{_KNOWN_TAGS[m.group(1).lower()]}: ", raw[m.end():]
    return "", raw


def _normalize_title_candidate(raw: str, prefix: str = "") -> str | None:
    """Accept only one-line, compact provider output."""
    lines = [line.strip() for line in raw.splitlines() if line.strip()]
    if len(lines) != 1:
        return None
    body = re.sub(r"^(?:[-*•]|\d+[.)])\s*", "", lines[0]).strip()
    if (
        len(body) >= 2
        and body[0] == body[-1]
        and body[0] in {'"', "'", "`"}
    ):
        body = body[1:-1].strip()
    body = body.rstrip(".!?;").strip()
    for known_prefix in ("FR: ", "BUG: ", "NIT: "):
        if body.upper().startswith(known_prefix):
            body = body[len(known_prefix):].strip()
            break
    title = prefix + body
    if (
        not body
        or len(body.split()) > TITLE_MAX_WORDS
        or len(title) > TITLE_MAX_CHARACTERS
    ):
        return None
    return title


def _fallback_title(raw: str, prefix: str = "") -> str:
    """Return a deterministic word-boundary title satisfying the same contract."""
    body = raw.strip()
    for known_prefix in ("FR: ", "BUG: ", "NIT: "):
        if body.upper().startswith(known_prefix):
            body = body[len(known_prefix):].strip()
            break
    words = body.split()
    available = max(1, TITLE_MAX_CHARACTERS - len(prefix))
    selected: list[str] = []
    for word in words:
        if len(selected) == TITLE_MAX_WORDS:
            break
        candidate = " ".join([*selected, word])
        if len(candidate) > available:
            break
        selected.append(word)
    truncated = len(selected) < len(words)
    result = " ".join(selected)
    if not result and words:
        result = words[0][: max(1, available - 1)]
        truncated = len(result) < len(words[0])
    if truncated:
        result = result[: max(1, available - 1)].rstrip() + "…"
    return prefix + result


async def _invoke_local_ai(
    payload: dict[str, Any],
    timeout_seconds: Optional[float] = None,
) -> dict[str, Any]:
    if not LOCAL_AI_HELPER or not os.access(LOCAL_AI_HELPER, os.X_OK):
        return {"status": "unavailable", "reason": "helper-not-configured"}
    process = await asyncio.create_subprocess_exec(
        LOCAL_AI_HELPER,
        stdin=asyncio.subprocess.PIPE,
        stdout=asyncio.subprocess.PIPE,
        stderr=asyncio.subprocess.PIPE,
    )
    try:
        stdout, stderr = await asyncio.wait_for(
            process.communicate(json.dumps(payload).encode()),
            timeout=(
                timeout_seconds
                if timeout_seconds is not None
                else LOCAL_AI_TIMEOUT_SECONDS
            ),
        )
    except (TimeoutError, asyncio.TimeoutError):
        process.kill()
        await process.wait()
        return {"status": "error", "reason": "timeout"}
    if process.returncode != 0:
        detail = stderr.decode(errors="replace").strip()
        return {"status": "error", "reason": detail or f"exit-{process.returncode}"}
    try:
        result = json.loads(stdout)
    except (json.JSONDecodeError, UnicodeDecodeError):
        return {"status": "error", "reason": "invalid-json"}
    return result if isinstance(result, dict) else {
        "status": "error",
        "reason": "invalid-response",
    }


async def _probe_local_ai() -> dict[str, Any]:
    return await _invoke_local_ai({"operation": "availability"})


def _title_provider_configured() -> bool:
    return _local_ai_availability.get("status") == "available"


async def _local_title(body: str, prefix: str) -> str | None:
    result = await _invoke_local_ai(
        {"operation": "title", "text": body, "prefix": prefix}
    )
    if result.get("status") != "ok":
        log.info("local title unavailable: %s", result.get("reason") or result.get("status"))
        return None
    return _normalize_title_candidate(str(result.get("title") or ""), prefix)


async def _select_generated_title(raw_input: str) -> tuple[str | None, str | None]:
    """Use Apple Foundation Models when available; never make a network call."""
    if _local_ai_availability.get("status") != "available":
        return None, None
    prefix, body = _extract_tag(raw_input)
    try:
        title = await _local_title(body, prefix)
    except Exception as exc:
        log.warning("local title provider failed: %s", exc)
        return None, None
    if title:
        return title, "apple-foundation-models"
    log.warning("local title provider returned invalid or empty output")
    return None, None


async def _generate_title(todo_id: int, raw_input: str) -> None:
    """Generate a bounded title without ever replacing the safe fallback on failure."""
    new_text, provider = await _select_generated_title(raw_input)
    new_status = "generated" if new_text else "failed"
    if provider:
        log.info("_generate_title todo_id=%d provider=%s", todo_id, provider)

    conn = db.get_conn()
    now = _now()
    if new_text:
        conn.execute(
            "UPDATE todos SET text=?, title_status=?, updated_at=? WHERE id=?",
            (new_text, new_status, now, todo_id),
        )
    else:
        conn.execute(
            "UPDATE todos SET title_status=?, updated_at=? WHERE id=?",
            (new_status, now, todo_id),
        )
    _notify_change()


async def _run_backup_loop() -> None:
    """Create retained local snapshots without blocking API requests."""
    interval = max(300, int(os.environ.get("AGENDA_BACKUP_INTERVAL", "21600")))
    while True:
        await asyncio.sleep(interval)
        try:
            path = await asyncio.to_thread(db.create_backup)
            log.info("automatic database backup created: %s", path)
        except Exception:
            log.exception("automatic database backup failed")


_usage_scan_lock = asyncio.Lock()


def _usage_state_path() -> Path:
    return db.DB_PATH.parent / "usage-collector-state.json"


def _scan_local_usage() -> dict[str, int]:
    """Collect this Mac's AI usage and ingest it directly (runs in a thread)."""
    import socket

    state_path = _usage_state_path()
    state = usage_collect._load_state(state_path)
    found = usage_collect.collect_claude_code(state)
    config = usage_ledger.get_config()
    totals = {"inserted": 0, "duplicates": 0, "sessions": 0, "markers_inserted": 0}
    for part in usage_ledger.iter_batches(found):
        batch = usage_collect.build_batch(
            config["local_machine_id"], socket.gethostname(),
            usage_collect.SOURCE_CLAUDE_CODE, part,
        )
        for k, v in usage_ledger.ingest(batch).items():
            totals[k] += v
    usage_collect._save_state(state_path, state)  # only after ingest committed
    return totals


async def _run_usage_scan(force: bool = False) -> dict[str, Any]:
    if not force and not usage_ledger.get_config()["enabled"]:
        return {"status": "disabled"}
    async with _usage_scan_lock:
        try:
            counts = await asyncio.to_thread(_scan_local_usage)
        except Exception:
            log.exception("AI usage scan failed")
            usage_ledger.record_scan("error", None)
            return {"status": "error"}
    usage_ledger.record_scan("ok", counts)
    return {"status": "ok", **counts}


async def _run_quota_ingest_loop() -> None:
    """Pick up status-line usage-limit snapshots every 30 seconds."""
    while True:
        try:
            await asyncio.to_thread(usage_quota.ingest_spool)
        except Exception:
            log.exception("quota snapshot ingest failed")
        await asyncio.sleep(30)


async def _run_stale_running_loop() -> None:
    """Clear agents' running flags that have gone quiet (db.STALE_RUNNING_HOURS)."""
    await asyncio.sleep(90)  # let the startup usage scan log recent activity first
    while True:
        try:
            cleared = await asyncio.to_thread(db.clear_stale_running, db.get_conn())
            if cleared:
                log.info("cleared stale running on todos %s", cleared)
                _notify_change()
        except Exception:
            log.exception("stale running sweep failed")
        await asyncio.sleep(15 * 60)


async def _run_usage_scan_loop() -> None:
    """Scan local AI tool logs periodically while the user has opted in."""
    await asyncio.sleep(30)
    while True:
        try:
            await _run_usage_scan()
            minutes = usage_ledger.get_config()["scan_interval_minutes"]
        except Exception:
            log.exception("AI usage scan loop error")
            minutes = 15
        await asyncio.sleep(max(1, minutes) * 60)


# ---------------------------------------------------------------------------
# Pydantic schemas
# ---------------------------------------------------------------------------

class ProjectCreate(BaseModel):
    name: str = Field(..., min_length=1, max_length=200)
    category: str
    notes: list = Field(default_factory=list)
    paths: list[str] = Field(default_factory=list)
    northstars: list[str] = Field(default_factory=list)
    git_repo: Optional[str] = None  # absolute path to the git repo root, if tracked
    display_order: Optional[int] = None

    @field_validator("category")
    @classmethod
    def _check_category(cls, v: str) -> str:
        keys = db.row_keys()
        if v not in keys:
            raise ValueError(f"category must be one of the board's rows: {keys}")
        return v


class ProjectUpdate(BaseModel):
    name: Optional[str] = Field(default=None, min_length=1, max_length=200)
    category: Optional[str] = None
    notes: Optional[list] = None
    paths: Optional[list[str]] = None
    northstars: Optional[list[str]] = None
    git_repo: Optional[str] = None       # pass "" to clear
    git_repo_set: bool = False           # explicit: True means use git_repo (incl null/empty)
    display_order: Optional[int] = None
    archived: Optional[bool] = None

    @field_validator("category")
    @classmethod
    def _check_category(cls, v):
        if v is not None:
            keys = db.row_keys()
            if v not in keys:
                raise ValueError(f"category must be one of the board's rows: {keys}")
        return v


class BoardRowIn(BaseModel):
    key: Optional[str] = None            # existing row
    id: Optional[str] = None             # "new:<n>" for a row created in this edit
    label: str = Field(..., max_length=200)


class BoardRowDeletion(BaseModel):
    key: str
    move_to: str                         # existing key or a "new:<n>" id


class BoardRowsPlan(BaseModel):
    rows: list[BoardRowIn] = Field(..., min_length=1, max_length=50)
    deletions: list[BoardRowDeletion] = Field(default_factory=list, max_length=50)


class TodoReorderItem(BaseModel):
    id: int
    project_id: Optional[int] = None   # when set, may differ from current DB value to move todo
    parent_id: Optional[int] = None
    display_order: int
    for_later: Optional[bool] = Field(
        default=None,
        validation_alias=AliasChoices("for_later", "is_followup"),
    )


MAX_OWNER_LENGTH = 60
# A todo's brief: short markdown pinned atop its dialog (what to open, what
# to decide). Rendered as markdown with raw HTML stripped.
MAX_BRIEF_LENGTH = 4000


def _clean_brief(v):
    if v is None:
        return v
    v = str(v).strip()
    if len(v) > MAX_BRIEF_LENGTH:
        raise ValueError(f"brief must be at most {MAX_BRIEF_LENGTH} characters")
    return v


def _clean_scheduled_date(v):
    """A real calendar day as "YYYY-MM-DD", or None."""
    if v is None:
        return None
    v = str(v).strip()
    try:
        if len(v) != 10 or datetime.strptime(v, "%Y-%m-%d").strftime("%Y-%m-%d") != v:
            raise ValueError
    except ValueError:
        raise ValueError("scheduled_date must be a date like 2026-12-31") from None
    return v


def _calendar_on(conn=None) -> bool:
    """The Labs calendar switch (features.py, docs/features/calendar.md).
    Off for a database without switches yet (feature_flags missing)."""
    try:
        return features.effective_value(conn or db.get_conn(), "calendar") is True
    except sqlite3.OperationalError:
        return False


CALENDAR_OFF_DETAIL = "Turn on Calendar in Settings (under Labs) to plan todos for a day."


class TodoCreate(BaseModel):
    project_id: int
    text: str = Field(..., min_length=1)
    parent_id: Optional[int] = None
    is_blocker: bool = False
    for_later: bool = Field(
        default=False,
        validation_alias=AliasChoices("for_later", "is_followup"),
    )
    in_progress: bool = False
    flagged: bool = False
    running: bool = False
    awaiting_review: bool = False
    # Someone other than the user who is responsible ('' = the user). A root
    # todo with an owner shows in the project's Others section.
    owner: str = ""
    # Short markdown pinned atop the todo dialog ('' = none).
    brief: str = ""
    display_order: Optional[int] = None
    notes: list = Field(default_factory=list)
    paths: list[str] = Field(default_factory=list)
    effort: Optional[int] = None
    deadline: Optional[str] = None  # ISO date "YYYY-MM-DD"
    # The day the todo is planned for, "YYYY-MM-DD" (Labs: calendar switch).
    scheduled_date: Optional[str] = None
    raw_input: Optional[str] = None  # if provided and long, triggers LLM title generation

    @field_validator("scheduled_date")
    @classmethod
    def _check_scheduled_date(cls, v):
        return _clean_scheduled_date(v)

    @field_validator("effort")
    @classmethod
    def _check_effort(cls, v):
        if v is not None and v not in (1, 2, 3, 5, 8, 13):
            raise ValueError("effort must be one of 1, 2, 3, 5, 8, 13")
        return v

    @field_validator("owner")
    @classmethod
    def _check_owner(cls, v):
        if v is None:
            return v
        v = " ".join(str(v).split())
        if len(v) > MAX_OWNER_LENGTH:
            raise ValueError(f"owner must be at most {MAX_OWNER_LENGTH} characters")
        return v

    @field_validator("brief")
    @classmethod
    def _check_brief(cls, v):
        return _clean_brief(v)


class TodoUpdate(BaseModel):
    text: Optional[str] = Field(default=None, min_length=1)
    parent_id: Optional[int] = None
    parent_id_set: bool = False
    is_blocker: Optional[bool] = None
    for_later: Optional[bool] = Field(
        default=None,
        validation_alias=AliasChoices("for_later", "is_followup"),
    )
    in_progress: Optional[bool] = None
    flagged: Optional[bool] = None
    running: Optional[bool] = None
    awaiting_review: Optional[bool] = None
    owner: Optional[str] = None  # '' returns the todo to the user's own list
    brief: Optional[str] = None  # '' removes the brief
    display_order: Optional[int] = None
    completed: Optional[bool] = None
    notes: Optional[list] = None
    paths: Optional[list[str]] = None
    effort: Optional[int] = None
    effort_set: bool = False   # True means write effort (including null to clear)
    deadline: Optional[str] = None  # ISO date "YYYY-MM-DD"
    deadline_set: bool = False      # True means write deadline (including null to clear)
    # The day the todo is planned for (Labs: calendar switch).
    scheduled_date: Optional[str] = None
    scheduled_date_set: bool = False  # True means write scheduled_date (including null to clear)
    title_status: Optional[str] = None       # internal: ''|'pending'|'generated'|'failed'
    suggestions_json: Optional[str] = None   # JSON-encoded list[str]; pass '[]' to clear
    suggestions_status: Optional[str] = None  # internal: ''|'pending'|'generated'|'failed'

    @field_validator("effort")
    @classmethod
    def _check_effort(cls, v):
        if v is not None and v not in (1, 2, 3, 5, 8, 13):
            raise ValueError("effort must be one of 1, 2, 3, 5, 8, 13")
        return v

    @field_validator("scheduled_date")
    @classmethod
    def _check_scheduled_date(cls, v):
        return _clean_scheduled_date(v)

    @field_validator("owner")
    @classmethod
    def _check_owner(cls, v):
        if v is None:
            return v
        v = " ".join(str(v).split())
        if len(v) > MAX_OWNER_LENGTH:
            raise ValueError(f"owner must be at most {MAX_OWNER_LENGTH} characters")
        return v

    @field_validator("brief")
    @classmethod
    def _check_brief(cls, v):
        return _clean_brief(v)

    @field_validator("title_status")
    @classmethod
    def _check_title_status(cls, v):
        if v is not None and v not in ("", "pending", "generated", "failed"):
            raise ValueError("title_status must be one of '', 'pending', 'generated', 'failed'")
        return v

    @field_validator("suggestions_status")
    @classmethod
    def _check_suggestions_status(cls, v):
        if v is not None and v not in ("", "pending", "generated", "failed"):
            raise ValueError("suggestions_status must be one of '', 'pending', 'generated', 'failed'")
        return v


class SyncTestTodoApply(BaseModel):
    schema_version: int
    stable_id: str
    text: str = Field(..., min_length=1, max_length=500)
    base_updated_at: str

    @field_validator("schema_version")
    @classmethod
    def _check_schema_version(cls, value: int) -> int:
        if value != SYNC_WIRE_SCHEMA_VERSION:
            raise ValueError(
                f"schema_version must be {SYNC_WIRE_SCHEMA_VERSION}"
            )
        return value

    @field_validator("stable_id")
    @classmethod
    def _check_stable_id(cls, value: str) -> str:
        try:
            return str(uuid.UUID(value))
        except ValueError as exc:
            raise ValueError("stable_id must be a UUID") from exc


class SyncMutationApply(BaseModel):
    schema_version: int
    mutation_id: str
    device_id: str
    entity_kind: Optional[str] = None
    entity_id: str
    operation: str
    base_revision: int
    base_structure_revision: Optional[int] = None
    note_id: Optional[str] = None
    note_payload: Optional[str] = None
    proposed_payload: Optional[str] = None
    device_sequence: Optional[int] = None


# ---------------------------------------------------------------------------
# App lifecycle
# ---------------------------------------------------------------------------

@asynccontextmanager
async def lifespan(app: FastAPI):
    global _local_ai_availability, _shutting_down
    _shutting_down = False
    restore_signal_handlers = _install_shutdown_signal_hook(asyncio.get_running_loop())
    db.init_schema()
    _local_ai_availability = await _probe_local_ai()
    log.info("local AI title availability: %s", _local_ai_availability)
    try:
        backup_path = await asyncio.to_thread(db.create_backup)
        log.info("startup database backup created: %s", backup_path)
    except Exception:
        # A backup problem must be visible in logs but must never make the
        # user's local board unavailable.
        log.exception("startup database backup failed")
    backup_task = asyncio.create_task(_run_backup_loop())
    usage_task = asyncio.create_task(_run_usage_scan_loop())
    quota_task = asyncio.create_task(_run_quota_ingest_loop())
    video_task = asyncio.create_task(_run_video_expiry_loop())
    shred_task = asyncio.create_task(_run_meeting_shred_loop())
    stale_running_task = asyncio.create_task(_run_stale_running_loop())

    async def _startup_backfill():
        try:
            counts = await _backfill_and_summarize()
            if counts["imported"]:
                log.info("stored %d meetings filed before the database: %s", counts["imported"], counts)
        except Exception:
            log.exception("meeting backfill failed")

    _spawn_meeting_task(_startup_backfill())
    try:
        # Android uploads nobody finished in a month (the phone still has them).
        await asyncio.to_thread(remote_meetings.sweep_stale)
    except Exception:
        log.exception("sweeping stale Android meeting uploads failed")
    try:
        if await asyncio.to_thread(claude_statusline_setup.repair_if_broken):
            log.info("Claude Code status line repointed at this Agenda install")
    except Exception:
        log.exception("Claude Code status line check failed")
    conn = db.get_conn()
    now = _now()
    abandoned_titles = conn.execute(
        "SELECT COUNT(*) FROM todos WHERE title_status = 'pending'"
    ).fetchone()[0]
    if abandoned_titles:
        terminal_status = "failed" if _title_provider_configured() else ""
        conn.execute(
            "UPDATE todos SET title_status=?, updated_at=? WHERE title_status='pending'",
            (terminal_status, now),
        )
        print(
            f"[startup] reset {abandoned_titles} abandoned pending-title todos "
            f"to {terminal_status or 'idle'}"
        )
    abandoned_suggestions = conn.execute(
        "SELECT COUNT(*) FROM todos WHERE suggestions_status = 'pending'"
    ).fetchone()[0]
    if abandoned_suggestions:
        terminal_status = ""
        conn.execute(
            "UPDATE todos SET suggestions_status=?, updated_at=? WHERE suggestions_status='pending'",
            (terminal_status, now),
        )
        print(
            f"[startup] reset {abandoned_suggestions} abandoned pending-suggestions "
            f"todos to {terminal_status or 'idle'}"
        )
    try:
        yield
    finally:
        for task in (backup_task, usage_task, quota_task, video_task, shred_task, stale_running_task):
            task.cancel()
            with suppress(asyncio.CancelledError):
                await task
        restore_signal_handlers()


app = FastAPI(title="Agenda", lifespan=lifespan)
app.mount("/static", StaticFiles(directory=str(STATIC_DIR)), name="static")


@app.middleware("http")
async def _revalidate_static(request: Request, call_next):
    """Make browsers (and the Mac app's web view) check static files on every
    load. Without this, Safari reuses a cached stylesheet or script after an
    update and the page runs old code; the check is a cheap 304 when nothing
    changed."""
    response = await call_next(request)
    if request.url.path.startswith("/static/"):
        response.headers.setdefault("Cache-Control", "no-cache")
    return response


@app.middleware("http")
async def _read_only_guard(request: Request, call_next):
    """Prevent replica fallback from accumulating unsyncable local writes."""
    if READ_ONLY and request.method != "GET":
        return JSONResponse(
            status_code=503,
            content={"detail": "This local Agenda replica is read-only until reconnect sync is available."},
        )
    return await call_next(request)


@app.middleware("http")
async def _board_version_header(request: Request, call_next):
    """Attach X-Board-Version to every mutation response.

    The frontend reads this after any write and updates _liveVersion so the
    pending SSE event for that same mutation is seen as v <= _liveVersion and
    skipped — eliminating the redundant reload/flash after user actions.
    Background SSE events (from other clients or async tasks) still trigger
    reloads because they produce a version higher than anything the client has
    seen.
    """
    response = await call_next(request)
    if request.method in ("POST", "PATCH", "DELETE"):
        response.headers["X-Board-Version"] = str(_board_version)
    return response


LOCAL_HOSTS = {"127.0.0.1", "localhost", "[::1]"}
SAFE_METHODS = {"GET", "HEAD", "OPTIONS"}


def _host_name(netloc: str) -> str:
    """The host part of a Host header or an origin's netloc, lower-cased."""
    netloc = netloc.strip().lower()
    if netloc.startswith("["):
        return netloc[: netloc.find("]") + 1] if "]" in netloc else netloc
    return netloc.rsplit(":", 1)[0] if netloc.count(":") == 1 else netloc


def request_refusal(method: str, host: Optional[str], origin: Optional[str]) -> Optional[str]:
    """Why a request must be refused because it may come from another website,
    or None. Agenda listens only on this Mac, so a browser request is ours only
    when it names this Mac (a page on another site that points its own domain
    at 127.0.0.1, "DNS rebinding", names that domain) and, for a change, when
    it comes from Agenda's own page. Requests without these headers come from
    programs on this Mac (the app, the MCP server, scripts) and are allowed."""
    if host is not None and _host_name(host) not in LOCAL_HOSTS:
        return "Agenda answers only requests addressed to this Mac (127.0.0.1 or localhost)."
    if method.upper() not in SAFE_METHODS and origin is not None:
        own = {f"http://{host.strip().lower()}"} if host else set()
        if origin.strip().lower() not in own:
            return "Agenda accepts changes only from its own page."
    return None


def _remote_mode_on() -> bool:
    try:
        return remote_devices.enabled(db.get_conn())
    except sqlite3.Error:
        return False


@app.middleware("http")
async def _refuse_other_sites(request: Request, call_next):
    """Refuse requests another website makes through the visitor's browser
    (see request_refusal). Added last, so it runs before every other check.

    Once remote access is open (Settings › Other devices: this Mac's
    Tailscale name saved and a device paired; remote_devices.enabled), a
    request that isn't addressed to this Mac, or that came through a proxy,
    may instead be a paired device reaching Agenda through tailscale serve:
    remote_devices.remote_refusal decides it. Until then, and for every local
    request, this is exactly the check above."""
    host = request.headers.get("host")
    reason = request_refusal(request.method, host, request.headers.get("origin"))
    host_is_local = host is None or _host_name(host) in LOCAL_HOSTS
    maybe_remote = (not host_is_local) or (reason is None and remote_devices.looks_proxied(request.headers))
    if maybe_remote and _remote_mode_on():
        decision = remote_devices.remote_refusal(
            db.get_conn(), method=request.method, path=request.url.path,
            host_name=_host_name(host or ""), peer=request.client.host if request.client else None,
            headers=request.headers)
        if decision.status:
            # The reason and path only: never headers, which hold the token.
            log.info("remote request refused (%d): %s %s", decision.status, request.method, request.url.path)
            headers = {"Retry-After": "60"} if decision.status == 429 else None
            if decision.status == 429:
                await asyncio.sleep(1)
            return JSONResponse(status_code=decision.status, content={"detail": decision.reason}, headers=headers)
        request.scope["agenda_remote_device"] = {"id": decision.device["id"], "name": decision.device["name"]}
        return await call_next(request)
    if reason:
        return JSONResponse(status_code=403, content={"detail": reason})
    return await call_next(request)


# ---------------------------------------------------------------------------
# Static / PWA routes
# ---------------------------------------------------------------------------

@app.get("/", include_in_schema=False)
async def index():
    # Stamp each local stylesheet and script with its modification time, so a
    # browser that cached an older copy loads the new one after an update.
    html = (STATIC_DIR / "index.html").read_text(encoding="utf-8")

    def stamp(match: re.Match) -> str:
        path = STATIC_DIR / match.group(2)
        try:
            version = int(path.stat().st_mtime)
        except OSError:
            return match.group(0)
        return f'{match.group(1)}/static/{match.group(2)}?v={version}"'

    html = re.sub(r'((?:href|src)=")/static/([^"?]+\.(?:css|js))"', stamp, html)
    return HTMLResponse(html, headers={"Cache-Control": "no-cache"})


@app.get("/manifest.webmanifest", include_in_schema=False)
async def manifest():
    return FileResponse(
        STATIC_DIR / "manifest.webmanifest",
        media_type="application/manifest+json",
    )


@app.get("/apple-touch-icon.png", include_in_schema=False)
async def apple_touch_icon():
    return FileResponse(STATIC_DIR / "icons" / "apple-touch-icon.png", media_type="image/png")


@app.get("/icon-192.png", include_in_schema=False)
async def icon_192():
    return FileResponse(STATIC_DIR / "icons" / "icon-192.png", media_type="image/png")


@app.get("/icon-512.png", include_in_schema=False)
async def icon_512():
    return FileResponse(STATIC_DIR / "icons" / "icon-512.png", media_type="image/png")


@app.get("/favicon.ico", include_in_schema=False)
async def favicon():
    fav = STATIC_DIR / "icons" / "favicon.ico"
    if fav.exists():
        return FileResponse(fav, media_type="image/x-icon")
    return FileResponse(STATIC_DIR / "icons" / "icon-192.png", media_type="image/png")


# ---------------------------------------------------------------------------
# API: projects
# ---------------------------------------------------------------------------

@app.get("/api/health")
async def health():
    """Lightweight health check — no DB I/O."""
    return {"ok": True}


@app.get("/api/events")
async def board_events(request: Request):
    """Server-Sent Events: push board_version to all connected clients on any write.

    Clients reconnect automatically (SSE spec); a 25 s keepalive comment prevents
    proxy/browser timeout between real events. The X-Accel-Buffering header disables
    nginx response buffering so events are flushed immediately.
    """
    async def generator():
        yield f"data: {_board_version}\n\n"
        while not _shutting_down:
            ev = _board_event
            try:
                await asyncio.wait_for(asyncio.shield(ev.wait()), timeout=25.0)
            except asyncio.TimeoutError:
                yield ": keepalive\n\n"
                continue
            if _shutting_down or await request.is_disconnected():
                return
            yield f"data: {_board_version}\n\n"

    return StreamingResponse(
        generator(),
        media_type="text/event-stream",
        headers={"Cache-Control": "no-cache", "X-Accel-Buffering": "no"},
    )


@app.get("/api/projects")
async def list_projects(
    include_archived: bool = Query(default=False),
    todo_notes: str = Query(default="full", pattern="^(full|summary)$"),
):
    """All projects with their todos, grouped by category.

    todo_notes=summary drops each todo's note text (most of the payload) and
    sends notes_count, notes_latest_ts, and notes_rev instead; clients fetch
    the text from /api/todo-notes only for revisions they have not cached.
    """
    conn = db.get_conn()
    where = "" if include_archived else "WHERE archived = 0"
    proj_rows = conn.execute(
        f"SELECT * FROM projects {where} "
        "ORDER BY category, display_order, id"
    ).fetchall()
    todo_rows = conn.execute(
        "SELECT * FROM todos ORDER BY project_id, "
        "for_later, (parent_id IS NOT NULL), display_order, id"
    ).fetchall()

    todos_by_project: dict[int, list[dict]] = {}
    calendar = _calendar_on(conn)
    for r in todo_rows:
        todo = _todo_to_dict(r, calendar)
        if todo_notes == "summary":
            _summarize_todo_notes(todo)
        todos_by_project.setdefault(r["project_id"], []).append(todo)

    computed_deadlines = _compute_project_deadlines(todos_by_project)
    sort_mode = board_order.board_sort_mode(conn)
    activity = board_order.project_activity(conn)

    rows = db.list_rows(conn)
    grouped: dict[str, list[dict]] = {r["key"]: [] for r in rows}
    for r in proj_rows:
        proj = _project_to_dict(r)
        proj["todos"] = todos_by_project.get(proj["id"], [])
        proj["deadline"] = computed_deadlines.get(proj["id"])
        proj["activity"] = activity.get(proj["id"], 0.0)
        grouped.setdefault(proj["category"], []).append(proj)
    # Each row arrives in board order (settings.board_sort; see board_order.py).
    grouped = {
        key: board_order.order_projects(items, sort_mode, activity)
        for key, items in grouped.items()
    }

    return {
        "categories": [r["key"] for r in rows],
        "rows": [{"key": r["key"], "label": r["label"], "locked": r["locked"]} for r in rows],
        "board_sort": sort_mode,
        "projects": grouped,
    }


@app.get("/api/todo-notes")
async def list_todo_notes(ids: str = Query(default="")):
    """Note text and revision for the given todo ids (comma-separated).

    With no ids, returns every todo that has notes. Unknown ids are omitted.
    Pairs with GET /api/projects?todo_notes=summary.
    """
    conn = db.get_conn()
    wanted: list[int] = []
    for part in ids.split(","):
        part = part.strip()
        if not part:
            continue
        if not part.isdigit():
            raise HTTPException(status_code=422, detail=f"invalid todo id: {part!r}")
        wanted.append(int(part))
    if len(wanted) > 500:
        raise HTTPException(status_code=422, detail="at most 500 ids per request")
    if wanted:
        marks = ",".join("?" for _ in wanted)
        rows = conn.execute(
            f"SELECT id, notes FROM todos WHERE id IN ({marks})", wanted
        ).fetchall()
    else:
        rows = conn.execute(
            "SELECT id, notes FROM todos WHERE notes IS NOT NULL "
            "AND notes NOT IN ('', '[]')"
        ).fetchall()
    result: dict[str, dict] = {}
    for r in rows:
        notes = normalize_notes(r["notes"] or "[]")
        if not wanted and not notes:
            continue
        result[str(r["id"])] = {"rev": _notes_rev(notes), "notes": notes}
    # Pages other tools attached (todo_links.py). The key is there only for a
    # todo that has some, so without such a tool this answer never changes.
    for todo_id, links in todo_links.for_todos(conn, wanted).items():
        if str(todo_id) in result:
            result[str(todo_id)]["links"] = links
    return {"todos": result}


class TodoLinkItem(BaseModel):
    todo: int = Field(ge=1, le=2**63 - 1)
    url: str = Field(max_length=todo_links.MAX_URL)
    title: str = Field(max_length=todo_links.MAX_URL)  # stored cut to MAX_TITLE


class TodoLinksUpdate(BaseModel):
    links: list[TodoLinkItem] = Field(max_length=todo_links.MAX_LINKS)


@app.get("/api/todo-links")
async def list_todo_link_sources():
    """The tools that attached links to todos, and how many each has."""
    return {"sources": todo_links.sources(db.get_conn())}


@app.put("/api/todo-links/{source}")
async def put_todo_links(source: str, body: TodoLinksUpdate):
    """Replace one tool's whole list of links to todos (docs/links_from_tools.md).
    Todos themselves aren't changed, so nothing reloads or syncs: a todo's
    window asks for its links when it opens."""
    try:
        with db.transaction() as txn:
            return todo_links.replace(txn, source, [link.model_dump() for link in body.links])
    except todo_links.LinkError as exc:
        raise HTTPException(status_code=400, detail=str(exc))


@app.get("/api/sync/snapshot")
async def sync_snapshot():
    """Versioned, read-only device snapshot keyed only by stable UUIDs."""
    return _sync_snapshot(db.get_conn())


@app.get("/api/sync/board-order")
async def sync_board_order():
    """Mac-parity per-category project order keyed by stable UUID."""
    return {
        "schema_version": 2,
        "generated_at": _now(),
        "rows": board_order.build_board_order(db.get_conn()),
        # Optional (older clients ignore it): the user's rows, top to bottom.
        "row_definitions": [
            {"key": r["key"], "label": r["label"]} for r in db.list_rows()
        ],
        # Optional: when false, clients hide effort points (stored values are kept).
        "points_enabled": db.points_enabled(),
        **_sync_progress_fields(db.get_conn()),
    }


@app.get("/api/sync/usage-limits")
async def sync_usage_limits():
    """The usage-limit dials' readings, for the iPhone (read-only)."""
    def _read():
        usage_quota.ingest_spool()
        return usage_ledger.sync_limits_payload(usage_quota.state(), _now())
    return await asyncio.to_thread(_read)


@app.get("/api/sync/usage-summary")
async def sync_usage_summary():
    """The AI usage panel's data, for the iPhone (read-only)."""
    def _read():
        local = datetime.now().astimezone()
        # Minutes behind UTC, as the board's page sends them.
        tz = -int(local.utcoffset().total_seconds() // 60)
        return usage_ledger.sync_summary_payload(
            config=usage_ledger.get_config(),
            by_project=lambda since, until: usage_ledger.by_project(since, until, tz),
            colors=usage_ledger.project_colors(),
            today=local.date(),
            generated_at=_now(),
        )
    return await asyncio.to_thread(_read)


def _sync_progress_fields(conn) -> dict[str, Any]:
    """Optional board-order fields for the iPhone's progress dots and statuses.

    Older clients ignore them. Running is carried here rather than on each
    todo so an agent starting or stopping work never bumps a todo's revision
    (which would turn a phone edit made meanwhile into a conflict).
    """
    tables = {
        r["name"] for r in conn.execute("SELECT name FROM sqlite_master WHERE type = 'table'")
    }
    todo_columns = {r[1] for r in conn.execute("PRAGMA table_info(todos)")}
    settings = db.get_settings()
    fields: dict[str, Any] = {
        "daily_goal": int(settings["daily_goal"]),
        # The rest of the board settings, for the phone's settings pane.
        "settings": {
            "vel_goal": float(settings["vel_goal"]),
            "retire_hours": int(settings["retire_hours"]),
            "board_sort": settings["board_sort"],
        },
    }
    if "day_overrides" in tables:
        fields["day_overrides"] = sorted(
            r["date"] for r in conn.execute("SELECT date FROM day_overrides")
        )
    if "running" in todo_columns:
        fields["running_todo_ids"] = [
            r["stable_uuid"]
            for r in conn.execute(
                "SELECT stable_uuid FROM todos "
                "WHERE running = 1 AND completed = 0 AND sync_deleted_at IS NULL "
                "ORDER BY stable_uuid"
            )
        ]
    if {"touched_at", "active_since"} <= todo_columns:
        # Worked on before and not finished, with nobody on it now (the Mac's
        # touched look). In-progress ones are included so the phone can show
        # touched as soon as it clears in-progress; it hides touched while a
        # todo is in progress, as the Mac does.
        fields["touched_todo_ids"] = [
            r["stable_uuid"]
            for r in conn.execute(
                "SELECT stable_uuid, touched_at, active_since, in_progress, running "
                "FROM todos WHERE completed = 0 AND running = 0 "
                "AND sync_deleted_at IS NULL ORDER BY stable_uuid"
            )
            if db.todo_is_touched(dict(r))
        ]
    # Open todos' numbers (#1234), for display. The same number rides in
    # each todo's canonical payload, but canonicals published before it
    # existed only gain it at their next revision; this map shows open todos'
    # numbers now without bumping a revision or republishing a canonical.
    fields["todo_numbers"] = {
        r["stable_uuid"]: r["id"]
        for r in conn.execute(
            "SELECT t.id, t.stable_uuid FROM todos t "
            "JOIN projects p ON p.id = t.project_id "
            "WHERE t.completed = 0 AND t.sync_deleted_at IS NULL "
            "AND p.sync_deleted_at IS NULL"
        )
    }
    # Planned days (the calendar, Labs) of todos whose canonical in iCloud
    # may predate the payload's scheduled_date, as todo_numbers does for
    # numbers: open todos, and finished ones planned for the last 45 days
    # (the phone's calendar lists a day's finished planned todos too). Its
    # presence, even empty, also tells the phone this Mac accepts
    # scheduled_date in a phone's edits; older Macs refuse the field.
    if "scheduled_date" in todo_columns:
        fields["scheduled_dates"] = {
            r["stable_uuid"]: r["scheduled_date"]
            for r in conn.execute(
                "SELECT t.stable_uuid, t.scheduled_date FROM todos t "
                "JOIN projects p ON p.id = t.project_id "
                "WHERE t.scheduled_date IS NOT NULL "
                "AND t.sync_deleted_at IS NULL AND p.sync_deleted_at IS NULL "
                "AND (t.completed = 0 OR t.scheduled_date >= ?)",
                ((datetime.now().date() - timedelta(days=45)).isoformat(),),
            )
        }
    # This Mac accepts a phone's sequenced edits that build on the same
    # phone's earlier unconfirmed ones (sync_recovery.stale_gap), so the
    # phone may send another change to a todo without waiting.
    fields["chained_scalar_edits"] = True
    # It also takes note_edits (new and rewritten todo notes) in those edits.
    fields["note_edits"] = True
    return fields


@app.get("/api/sync/tombstones")
async def sync_tombstone_snapshot():
    """Active schema-2 tombstones emitted from Mac-canonical deletion state."""
    return {
        "schema_version": sync_tombstones.SCHEMA_VERSION,
        "generated_at": _now(),
        "tombstones": sync_tombstones.list_active(db.get_conn()),
    }


@app.get("/api/sync/canonical-v2")
async def sync_canonical_v2():
    """Mac-authored live envelopes that can supersede older tombstones."""
    conn = db.get_conn()
    snapshot = _sync_snapshot(conn)
    project_revisions = {
        row["stable_uuid"]: row["sync_revision"]
        for row in conn.execute(
            "SELECT stable_uuid, sync_revision FROM projects"
        ).fetchall()
    }
    project_structure_revisions = {
        row["stable_uuid"]: row["sync_structure_revision"]
        for row in conn.execute(
            "SELECT stable_uuid, sync_structure_revision FROM projects"
        ).fetchall()
    }
    todo_revisions = {
        row["stable_uuid"]: row["sync_revision"]
        for row in conn.execute(
            "SELECT stable_uuid, sync_revision FROM todos"
        ).fetchall()
    }
    records = [
        {
            "schema_version": 2,
            "entity_kind": "project",
            "stable_id": value["stable_id"],
            "revision": project_revisions[value["stable_id"]],
            "structure_revision": project_structure_revisions[value["stable_id"]],
            "deleted": False,
            "payload_json": json.dumps(
                {
                    **value,
                    "structure": [
                        {
                            "stable_id": todo["stable_id"],
                            "parent_stable_id": todo["parent_stable_id"],
                            "display_order": todo["display_order"],
                            "for_later": todo["for_later"],
                        }
                        for todo in snapshot["todos"]
                        if todo["project_stable_id"] == value["stable_id"]
                    ],
                },
                sort_keys=True,
            ),
        }
        for value in snapshot["projects"]
    ] + [
        {
            "schema_version": 2,
            "entity_kind": "todo",
            "stable_id": value["stable_id"],
            "revision": todo_revisions[value["stable_id"]],
            "deleted": False,
            "payload_json": json.dumps(value, sort_keys=True),
        }
        for value in snapshot["todos"]
    ]
    return {"schema_version": 2, "generated_at": _now(), "records": records}


@app.post("/api/sync/mutations")
async def apply_sync_mutation(payload: SyncMutationApply):
    entity_kind = payload.entity_kind
    if entity_kind is None:
        conn = db.get_conn()
        if conn.execute(
            "SELECT 1 FROM projects WHERE stable_uuid = ?", (payload.entity_id,)
        ).fetchone():
            entity_kind = "project"
        elif conn.execute(
            "SELECT 1 FROM todos WHERE stable_uuid = ?", (payload.entity_id,)
        ).fetchone():
            entity_kind = "todo"
        elif conn.execute(
            "SELECT entity_kind FROM sync_tombstones "
            "WHERE stable_uuid = ? ORDER BY revision DESC LIMIT 1",
            (payload.entity_id,),
        ).fetchone() is not None:
            entity_kind = conn.execute(
                "SELECT entity_kind FROM sync_tombstones "
                "WHERE stable_uuid = ? ORDER BY revision DESC LIMIT 1",
                (payload.entity_id,),
            ).fetchone()["entity_kind"]
    if entity_kind == "day":
        try:
            mutation = sync_recovery.proposal_from_dict(payload.model_dump())
            with db.transaction() as txn:
                result = sync_recovery.apply_day_mutation(txn, mutation=mutation)
        except (KeyError, TypeError, ValueError) as error:
            raise HTTPException(status_code=400, detail="invalid mutation") from error
        if result["outcome"] == "accept":
            _notify_change()
        return result
    if entity_kind == "setting":
        try:
            mutation = sync_recovery.proposal_from_dict(payload.model_dump())
            with db.transaction() as txn:
                result = sync_recovery.apply_setting_mutation(
                    txn, mutation=mutation, patch_settings=db.patch_settings
                )
        except (KeyError, TypeError, ValueError) as error:
            raise HTTPException(status_code=400, detail="invalid mutation") from error
        if result["outcome"] == "accept":
            _notify_change()
        return result
    if entity_kind not in {"project", "todo"}:
        raise HTTPException(status_code=400, detail="unsupported entity kind")
    try:
        mutation = sync_recovery.proposal_from_dict(payload.model_dump())
    except (KeyError, TypeError, ValueError) as error:
        raise HTTPException(status_code=400, detail="invalid mutation") from error
    with db.transaction() as txn:
        result = sync_recovery.apply_mutation(
            txn,
            entity_kind=entity_kind,
            mutation=mutation,
        )
    if result["outcome"] == "accept":
        _notify_change()
    return result


@app.get("/api/sync/results")
async def sync_results():
    return {
        "schema_version": 2,
        "results": sync_recovery.list_results(db.get_conn()),
    }


@app.get("/api/sync/conflicts")
async def sync_conflicts():
    return {
        "schema_version": 2,
        "conflicts": sync_recovery.list_conflicts(db.get_conn()),
    }


@app.post("/api/sync/tombstones/{entity_kind}/{stable_id}/restore")
async def restore_sync_tombstone(entity_kind: str, stable_id: str):
    """Explicitly resurrect one entity; parents must be restored first."""
    try:
        with db.transaction() as txn:
            row = sync_tombstones.restore(txn, entity_kind, stable_id)
    except sync_tombstones.TombstoneConflict as error:
        raise HTTPException(status_code=409, detail=str(error)) from error
    _notify_change()
    if entity_kind == "project":
        return _project_with_todos(row["id"])
    return _todo_to_dict(row)


@app.post("/api/sync/test-todo")
async def apply_sync_test_todo(payload: SyncTestTodoApply):
    """Apply one optimistic text edit inside the designated test project."""
    conn = db.get_conn()
    row = conn.execute(
        "SELECT t.id, t.updated_at, p.name AS project_name "
        "FROM todos t JOIN projects p ON p.id = t.project_id "
        "WHERE t.stable_uuid = ? AND t.sync_deleted_at IS NULL",
        (payload.stable_id,),
    ).fetchone()
    if row is None:
        raise HTTPException(status_code=404, detail="sync todo not found")
    if row["project_name"] != SYNC_TEST_PROJECT_NAME:
        raise HTTPException(
            status_code=403,
            detail="inbound sync is limited to the CloudKit Sync Test project",
        )
    if row["updated_at"] != payload.base_updated_at:
        raise HTTPException(
            status_code=409,
            detail={
                "reason": "concurrent_change",
                "current_updated_at": row["updated_at"],
            },
        )
    now = _now()
    cur = conn.execute(
        "UPDATE todos SET text = ?, updated_at = ? "
        "WHERE id = ? AND updated_at = ?",
        (payload.text.strip(), now, row["id"], payload.base_updated_at),
    )
    if cur.rowcount != 1:
        raise HTTPException(status_code=409, detail="concurrent_change")
    updated = conn.execute(
        "SELECT * FROM todos WHERE id = ?", (row["id"],)
    ).fetchone()
    _notify_change()
    return {
        "schema_version": SYNC_WIRE_SCHEMA_VERSION,
        "stable_id": updated["stable_uuid"],
        "text": updated["text"],
        "updated_at": updated["updated_at"],
    }


@app.post("/api/projects", status_code=201)
async def create_project(payload: ProjectCreate):
    conn = db.get_conn()
    now = _now()
    order = (
        payload.display_order
        if payload.display_order is not None
        else _next_display_order(
            "projects", "category = ? AND archived = 0", (payload.category,)
        )
    )
    cur = conn.execute(
        "INSERT INTO projects "
        "(name, category, display_order, deadline, notes, paths_json, git_repo, northstars, archived, created_at, updated_at, stable_uuid) "
        "VALUES (?, ?, ?, NULL, ?, ?, ?, ?, 0, ?, ?, ?)",
        (
            payload.name.strip(),
            payload.category,
            order,
            json.dumps(normalize_notes(payload.notes, default_ts=now)),
            json.dumps(payload.paths),
            payload.git_repo or None,
            json.dumps(payload.northstars),
            now,
            now,
            str(uuid.uuid4()),
        ),
    )
    pid = cur.lastrowid
    row = conn.execute("SELECT * FROM projects WHERE id = ?", (pid,)).fetchone()
    proj = _project_to_dict(row)
    proj["todos"] = []
    return proj


class ProjectReorder(BaseModel):
    category: str = Field(..., min_length=1, max_length=100)
    project_ids: list[int] = Field(..., max_length=1000)


@app.post("/api/projects/reorder")
async def reorder_projects(payload: ProjectReorder):
    """Set the manual order of one row: project_ids top/left first.

    Only rewrites display_order where it changes, so an unchanged row sends
    nothing to sync. Projects in the row but missing from the list keep their
    relative order after the listed ones.
    """
    if len(set(payload.project_ids)) != len(payload.project_ids):
        raise HTTPException(status_code=422, detail="duplicate project ids")
    with db.transaction() as txn:
        rows = txn.execute(
            "SELECT id, display_order FROM projects "
            "WHERE category = ? AND archived = 0 ORDER BY display_order, id",
            (payload.category,),
        ).fetchall()
        current = {r["id"]: r["display_order"] for r in rows}
        unknown = [pid for pid in payload.project_ids if pid not in current]
        if unknown:
            raise HTTPException(
                status_code=422,
                detail=f"not active projects in {payload.category}: {unknown}",
            )
        listed = set(payload.project_ids)
        ordered = list(payload.project_ids) + [r["id"] for r in rows if r["id"] not in listed]
        now = _now()
        changed = 0
        for index, pid in enumerate(ordered):
            target = index * 10
            if current[pid] != target:
                txn.execute(
                    "UPDATE projects SET display_order = ?, updated_at = ? WHERE id = ?",
                    (target, now, pid),
                )
                changed += 1
    if changed:
        _notify_change()
    return {"category": payload.category, "project_ids": ordered, "changed": changed}


@app.patch("/api/projects/{project_id}")
async def update_project(project_id: int, payload: ProjectUpdate):
    conn = db.get_conn()
    row = conn.execute("SELECT * FROM projects WHERE id = ?", (project_id,)).fetchone()
    if row is None:
        raise HTTPException(status_code=404, detail="project not found")

    fields: list[str] = []
    values: list[Any] = []
    if payload.name is not None:
        fields.append("name = ?")
        values.append(payload.name.strip())
    if payload.category is not None:
        fields.append("category = ?")
        values.append(payload.category)
    if payload.notes is not None:
        fields.append("notes = ?")
        values.append(json.dumps(normalize_notes(payload.notes, default_ts=_now())))
    if payload.northstars is not None:
        fields.append("northstars = ?")
        values.append(json.dumps(payload.northstars))
    if payload.paths is not None:
        fields.append("paths_json = ?")
        values.append(json.dumps(payload.paths))
    if payload.git_repo_set:
        fields.append("git_repo = ?")
        values.append(payload.git_repo.strip() if payload.git_repo else None)
    if payload.display_order is not None:
        fields.append("display_order = ?")
        values.append(payload.display_order)
    if payload.archived is not None:
        fields.append("archived = ?")
        values.append(1 if payload.archived else 0)

    if not fields:
        return _project_with_todos(project_id)

    fields.append("updated_at = ?")
    values.append(_now())
    values.append(project_id)
    conn.execute(f"UPDATE projects SET {', '.join(fields)} WHERE id = ?", values)
    _notify_change()
    return _project_with_todos(project_id)


@app.delete("/api/projects/{project_id}", status_code=204)
async def delete_project(project_id: int):
    with db.transaction() as txn:
        row = txn.execute(
            "SELECT archived FROM projects WHERE id = ?", (project_id,)
        ).fetchone()
        if row is None:
            raise HTTPException(status_code=404, detail="project not found")
        if not row["archived"]:
            raise HTTPException(
                status_code=409, detail="archive the project before deleting"
            )
        sync_tombstones.delete_project(txn, project_id)
    _notify_change()
    return None


def _project_with_todos(project_id: int) -> dict[str, Any]:
    conn = db.get_conn()
    pr = conn.execute("SELECT * FROM projects WHERE id = ?", (project_id,)).fetchone()
    if pr is None:
        raise HTTPException(status_code=404, detail="project not found")
    proj = _project_to_dict(pr)
    todos = conn.execute(
        "SELECT * FROM todos WHERE project_id = ? "
        "ORDER BY for_later, (parent_id IS NOT NULL), display_order, id",
        (project_id,),
    ).fetchall()
    calendar = _calendar_on(conn)
    proj["todos"] = [_todo_to_dict(t, calendar) for t in todos]
    todos_by_project = {project_id: proj["todos"]}
    proj["deadline"] = _compute_project_deadlines(todos_by_project).get(project_id)
    return proj


# ---------------------------------------------------------------------------
# API: todos
# ---------------------------------------------------------------------------

@app.post("/api/todos", status_code=201)
async def create_todo(payload: TodoCreate):
    conn = db.get_conn()
    proj = conn.execute("SELECT id FROM projects WHERE id = ?", (payload.project_id,)).fetchone()
    if proj is None:
        raise HTTPException(status_code=404, detail="project not found")
    if payload.scheduled_date is not None and not _calendar_on(conn):
        raise HTTPException(status_code=409, detail=CALENDAR_OFF_DETAIL)
    # Children inherit Later placement from their root ancestor.
    effective_for_later = payload.for_later
    if payload.parent_id is not None:
        parent = conn.execute(
            "SELECT id, project_id FROM todos WHERE id = ?", (payload.parent_id,)
        ).fetchone()
        if parent is None:
            raise HTTPException(status_code=404, detail="parent todo not found")
        if parent["project_id"] != payload.project_id:
            raise HTTPException(status_code=400, detail="parent todo belongs to a different project")
        effective_for_later = _root_for_later(conn, payload.parent_id)

    now = _now()
    order = (
        payload.display_order
        if payload.display_order is not None
        else _prepend_todo_display_order(
            payload.project_id, payload.parent_id, effective_for_later
        )
    )

    # Determine text, notes, and title_status based on raw_input length.
    raw = payload.raw_input.strip() if payload.raw_input else None
    has_long_raw = bool(raw and len(raw) > LLM_TITLE_THRESHOLD)
    use_llm = bool(has_long_raw and _title_provider_configured())
    if has_long_raw:
        tag, body = _extract_tag(raw)
        todo_text = _fallback_title(body, prefix=tag)
        # Store raw as first entry so retry-title can recover it via note_text(notes[0]).
        todo_notes = [note_entry(raw, "human", now)] + normalize_notes(payload.notes, default_ts=now)
        title_status = "pending" if use_llm else ""
        suggestions_status = ""
    else:
        todo_text = payload.text.strip()
        todo_notes = normalize_notes(payload.notes, default_ts=now)
        title_status = ""
        suggestions_status = ""

    with db.transaction() as txn:
        cur = txn.execute(
            "INSERT INTO todos "
            "(project_id, parent_id, text, is_blocker, for_later, in_progress, flagged, running, awaiting_review, display_order, "
            " completed, completed_at, notes, paths_json, title_status, suggestions_json, "
            " suggestions_status, deadline, created_at, updated_at, stable_uuid, owner, brief, "
            " scheduled_date) "
            "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0, NULL, ?, ?, ?, '[]', ?, ?, ?, ?, ?, ?, ?, ?)",
            (
                payload.project_id,
                payload.parent_id,
                todo_text,
                int(payload.is_blocker),
                int(effective_for_later),
                int(payload.in_progress),
                int(payload.flagged),
                int(payload.running),
                int(payload.awaiting_review),
                order,
                json.dumps(todo_notes),
                json.dumps(payload.paths),
                title_status,
                suggestions_status,
                payload.deadline,
                now,
                now,
                str(uuid.uuid4()),
                payload.owner or "",
                payload.brief or "",
                payload.scheduled_date,
            ),
        )
        tid = cur.lastrowid
        todo_structure.bump_project_structure_revisions(
            txn,
            [payload.project_id],
            updated_at=now,
        )

    if use_llm:
        asyncio.create_task(_generate_title(tid, raw))

    row = conn.execute("SELECT * FROM todos WHERE id = ?", (tid,)).fetchone()
    _notify_change()
    return _todo_to_dict(row)


@app.patch("/api/todos/{todo_id}")
async def update_todo(todo_id: int, payload: TodoUpdate):
    conn = db.get_conn()
    row = conn.execute("SELECT * FROM todos WHERE id = ?", (todo_id,)).fetchone()
    if row is None:
        raise HTTPException(status_code=404, detail="todo not found")
    # Planning a day needs the calendar switch on; clearing one always works.
    if payload.scheduled_date_set and payload.scheduled_date is not None and not _calendar_on(conn):
        raise HTTPException(status_code=409, detail=CALENDAR_OFF_DETAIL)
    # Moving a todo into or out of Later changes the card's layout, so it
    # counts as structural: a phone reorder planned before the move then
    # conflicts instead of writing back the todo's old Later state.
    structural_change = (
        payload.parent_id_set
        or payload.display_order is not None
        or (
            payload.for_later is not None
            and bool(payload.for_later) != bool(row["for_later"])
        )
    )
    if payload.parent_id_set and payload.parent_id is not None:
        parent = conn.execute(
            "SELECT id, project_id FROM todos WHERE id = ?",
            (payload.parent_id,),
        ).fetchone()
        if parent is None:
            raise HTTPException(status_code=404, detail="parent todo not found")
        if parent["project_id"] != row["project_id"]:
            raise HTTPException(
                status_code=400,
                detail="parent todo belongs to a different project",
            )
        try:
            todo_structure.validate_no_cycles(
                conn,
                {todo_id: payload.parent_id},
            )
        except todo_structure.StructureValidationError as error:
            raise HTTPException(status_code=400, detail=str(error)) from error

    fields: list[str] = []
    values: list[Any] = []
    if payload.text is not None:
        fields.append("text = ?")
        values.append(payload.text.strip())
    if payload.parent_id_set:
        fields.append("parent_id = ?")
        values.append(payload.parent_id)
        # When reparenting, inherit Later placement from the new root ancestor.
        if payload.parent_id is not None:
            inherited = _root_for_later(conn, payload.parent_id)
            fields.append("for_later = ?")
            values.append(int(inherited))
    if payload.is_blocker is not None:
        fields.append("is_blocker = ?")
        values.append(int(payload.is_blocker))
    if payload.for_later is not None:
        fields.append("for_later = ?")
        values.append(int(payload.for_later))
    if payload.in_progress is not None:
        fields.append("in_progress = ?")
        values.append(int(payload.in_progress))
    if payload.flagged is not None:
        fields.append("flagged = ?")
        values.append(int(payload.flagged))
    if payload.running is not None:
        fields.append("running = ?")
        values.append(int(payload.running))
    if payload.awaiting_review is not None:
        fields.append("awaiting_review = ?")
        values.append(int(payload.awaiting_review))
    if payload.owner is not None:
        fields.append("owner = ?")
        values.append(payload.owner)
    if payload.brief is not None:
        fields.append("brief = ?")
        values.append(payload.brief)
    if payload.display_order is not None:
        fields.append("display_order = ?")
        values.append(payload.display_order)
    if payload.completed is not None:
        fields.append("completed = ?")
        values.append(int(payload.completed))
        if payload.completed and not row["completed"]:
            fields.append("completed_at = ?")
            values.append(_now())
            fields.append("in_progress = ?")
            values.append(0)
            fields.append("flagged = ?")
            values.append(0)
            fields.append("running = ?")
            values.append(0)
            fields.append("awaiting_review = ?")
            values.append(0)
        elif not payload.completed:
            fields.append("completed_at = ?")
            values.append(None)
    if payload.notes is not None:
        fields.append("notes = ?")
        values.append(json.dumps(normalize_notes(payload.notes, default_ts=_now())))
    if payload.paths is not None:
        fields.append("paths_json = ?")
        values.append(json.dumps(payload.paths))
    if payload.effort_set:
        fields.append("effort = ?")
        values.append(payload.effort)
    if payload.deadline_set:
        fields.append("deadline = ?")
        values.append(payload.deadline)
    if payload.scheduled_date_set:
        fields.append("scheduled_date = ?")
        values.append(payload.scheduled_date)
    if payload.title_status is not None:
        fields.append("title_status = ?")
        values.append(payload.title_status)
    if payload.suggestions_json is not None:
        fields.append("suggestions_json = ?")
        values.append(payload.suggestions_json)
    if payload.suggestions_status is not None:
        fields.append("suggestions_status = ?")
        values.append(payload.suggestions_status)

    if not fields:
        return _todo_to_dict(row)

    now = _now()
    fields.append("updated_at = ?")
    values.append(now)
    values.append(todo_id)
    with db.transaction() as txn:
        txn.execute(
            f"UPDATE todos SET {', '.join(fields)} WHERE id = ?",
            values,
        )
        if structural_change:
            todo_structure.bump_project_structure_revisions(
                txn,
                [int(row["project_id"])],
                updated_at=now,
            )
    row = conn.execute("SELECT * FROM todos WHERE id = ?", (todo_id,)).fetchone()
    _notify_change()
    return _todo_to_dict(row)


@app.delete("/api/todos/{todo_id}", status_code=204)
async def delete_todo(todo_id: int):
    with db.transaction() as txn:
        row = txn.execute(
            "SELECT project_id FROM todos WHERE id = ?",
            (todo_id,),
        ).fetchone()
        if row is None:
            raise HTTPException(status_code=404, detail="todo not found")
        deleted = sync_tombstones.delete_todo_tree(txn, todo_id)
        if deleted == 0:
            raise HTTPException(status_code=404, detail="todo not found")
        todo_structure.bump_project_structure_revisions(
            txn,
            [int(row["project_id"])],
            updated_at=_now(),
        )
    _notify_change()
    return None


@app.post("/api/todos/{todo_id}/retry-title")
async def retry_todo_title(todo_id: int):
    """
    Re-trigger LLM title generation for a todo whose title_status is 'failed'.

    The raw input is recovered from notes[0] (where create_todo stores it when
    raw_input is provided).  Returns 409 if the todo is not in a retryable state.
    """
    if not _title_provider_configured():
        raise HTTPException(status_code=503, detail="No title provider is available")

    conn = db.get_conn()
    row = conn.execute("SELECT * FROM todos WHERE id = ?", (todo_id,)).fetchone()
    if not row:
        raise HTTPException(status_code=404, detail="todo not found")

    todo = _todo_to_dict(row)
    if todo["title_status"] != "failed":
        raise HTTPException(
            status_code=409,
            detail=f"todo title_status is '{todo['title_status']}', expected 'failed'",
        )

    notes = todo.get("notes") or []
    raw = note_text(notes[0]).strip() if notes else ""
    if not raw:
        raise HTTPException(
            status_code=409,
            detail="no raw_input preserved in notes[0]; cannot retry",
        )

    conn.execute(
        "UPDATE todos SET title_status=?, updated_at=? WHERE id=?",
        ("pending", _now(), todo_id),
    )
    asyncio.create_task(_generate_title(todo_id, raw))
    row = conn.execute("SELECT * FROM todos WHERE id = ?", (todo_id,)).fetchone()
    _notify_change()
    return _todo_to_dict(row)


@app.post("/api/todos/reorder")
async def reorder_todos(updates: list[TodoReorderItem]):
    """
    Atomically update project_id, parent_id, and display_order for a set of todos.
    Frontend sends the full card(s) worth of todos after each drag, re-indexed in
    10s gaps.  project_id may differ from the current DB value to move a todo to a
    different project card; all descendants not in the payload are cascade-updated.
    """
    if not updates:
        return {"updated": 0}
    conn = db.get_conn()

    # Validate all ids exist; record their current project.
    ids = [u.id for u in updates]
    placeholders = ",".join("?" * len(ids))
    rows = conn.execute(
        f"SELECT id, project_id FROM todos WHERE id IN ({placeholders})", ids
    ).fetchall()
    found = {r["id"]: r["project_id"] for r in rows}
    if len(found) != len(ids):
        missing = set(ids) - set(found)
        raise HTTPException(status_code=404, detail=f"todo ids not found: {missing}")

    # Resolve each item's intended project_id (payload wins; fall back to current DB).
    intended_project: dict[int, int] = {
        u.id: (u.project_id if u.project_id is not None else found[u.id])
        for u in updates
    }

    # Validate parent-child project consistency.
    for u in updates:
        if u.parent_id is None:
            continue
        child_proj = intended_project[u.id]
        if u.parent_id in intended_project:
            parent_proj = intended_project[u.parent_id]
        else:
            pr = conn.execute(
                "SELECT project_id FROM todos WHERE id = ?", (u.parent_id,)
            ).fetchone()
            if not pr:
                raise HTTPException(
                    status_code=404, detail=f"parent todo {u.parent_id} not found"
                )
            parent_proj = pr["project_id"]
        if parent_proj != child_proj:
            raise HTTPException(
                status_code=400,
                detail=(
                    f"todo {u.id} targets project {child_proj} but its parent "
                    f"{u.parent_id} belongs to project {parent_proj}"
                ),
            )

    now = _now()
    payload_ids = set(ids)
    try:
        todo_structure.validate_no_cycles(
            conn,
            {update.id: update.parent_id for update in updates},
        )
    except todo_structure.StructureValidationError as error:
        raise HTTPException(status_code=400, detail=str(error)) from error
    affected_project_ids = set(found.values()) | set(intended_project.values())

    with db.transaction() as txn:
        for u in updates:
            txn.execute(
                "UPDATE todos SET project_id = ?, parent_id = ?, display_order = ?, updated_at = ? WHERE id = ?",
                (intended_project[u.id], u.parent_id, u.display_order, now, u.id),
            )
        # Apply explicit for_later for root items FIRST so that child inheritance
        # below reads the already-updated parent value. (Doing this after child
        # inheritance was the bug: children read the stale parent flag.)
        for u in updates:
            if u.parent_id is None and u.for_later is not None:
                txn.execute(
                    "UPDATE todos SET for_later = ? WHERE id = ?",
                    (int(u.for_later), u.id),
                )
        # Children inherit for_later from the (now-updated) root ancestor.
        for u in updates:
            if u.parent_id is not None:
                inherited = _root_for_later(txn, u.parent_id)
                txn.execute(
                    "UPDATE todos SET for_later = ? WHERE id = ?",
                    (int(inherited), u.id),
                )
        # Cascade project_id to any descendants NOT in the payload (safety net:
        # the frontend normally includes all card todos, but guard against gaps).
        _cascade_project_to_orphans(txn, intended_project, found, payload_ids, now)
        # Cascade for_later to any descendants NOT in the payload.
        _cascade_for_later_to_orphans(txn, updates, payload_ids, now)
        todo_structure.bump_project_structure_revisions(
            txn,
            affected_project_ids,
            updated_at=now,
        )

    _notify_change()
    return {"updated": len(updates)}


def _cascade_for_later_to_orphans(
    txn, updates: list, payload_ids: set[int], now: str,
) -> None:
    """BFS: for roots in the payload that have an explicit for_later value,
    cascade that value to any descendants NOT already in the payload.  Mirrors
    _cascade_project_to_orphans so a frontend that sends only the dragged root
    (and not all its children) still produces a consistent DB state."""
    from collections import deque
    queue: deque[tuple[int, int]] = deque()
    for u in updates:
        if u.parent_id is None and u.for_later is not None:
            queue.append((u.id, int(u.for_later)))
    seen = set(payload_ids)
    while queue:
        parent_id, for_later_value = queue.popleft()
        children = txn.execute(
            "SELECT id FROM todos WHERE parent_id = ?", (parent_id,)
        ).fetchall()
        for child in children:
            cid = child["id"]
            if cid not in seen:
                seen.add(cid)
                txn.execute(
                    "UPDATE todos SET for_later = ?, updated_at = ? WHERE id = ?",
                    (for_later_value, now, cid),
                )
                queue.append((cid, for_later_value))


def _cascade_project_to_orphans(
    txn, intended_project: dict[int, int], found: dict[int, int],
    payload_ids: set[int], now: str,
) -> None:
    """BFS: for todos that changed project, cascade to any descendants missing from payload."""
    from collections import deque
    queue: deque[tuple[int, int]] = deque()
    for tid, new_proj in intended_project.items():
        if new_proj != found.get(tid, new_proj):
            queue.append((tid, new_proj))
    seen = set(payload_ids)
    while queue:
        parent_id, new_proj = queue.popleft()
        children = txn.execute(
            "SELECT id FROM todos WHERE parent_id = ?", (parent_id,)
        ).fetchall()
        for child in children:
            cid = child["id"]
            if cid not in seen:
                seen.add(cid)
                txn.execute(
                    "UPDATE todos SET project_id = ?, updated_at = ? WHERE id = ?",
                    (new_proj, now, cid),
                )
                queue.append((cid, new_proj))


@app.post("/api/todos/{todo_id}/complete")
async def complete_todo(todo_id: int):
    conn = db.get_conn()
    row = conn.execute("SELECT * FROM todos WHERE id = ?", (todo_id,)).fetchone()
    if row is None:
        raise HTTPException(status_code=404, detail="todo not found")
    now = _now()
    conn.execute(
        "UPDATE todos SET completed = 1, in_progress = 0, flagged = 0, running = 0, awaiting_review = 0, completed_at = ?, updated_at = ? WHERE id = ?",
        (now, now, todo_id),
    )
    row = conn.execute("SELECT * FROM todos WHERE id = ?", (todo_id,)).fetchone()
    _notify_change()
    return _todo_to_dict(row)


@app.post("/api/todos/{todo_id}/uncomplete")
async def uncomplete_todo(todo_id: int):
    conn = db.get_conn()
    row = conn.execute("SELECT * FROM todos WHERE id = ?", (todo_id,)).fetchone()
    if row is None:
        raise HTTPException(status_code=404, detail="todo not found")
    now = _now()
    conn.execute(
        "UPDATE todos SET completed = 0, completed_at = NULL, updated_at = ? WHERE id = ?",
        (now, todo_id),
    )
    row = conn.execute("SELECT * FROM todos WHERE id = ?", (todo_id,)).fetchone()
    _notify_change()
    return _todo_to_dict(row)


# ---------------------------------------------------------------------------
# API: stats (data ready for v2 progress viz)
# ---------------------------------------------------------------------------

@app.get("/api/stats")
async def stats(
    since: Optional[str] = Query(default=None),
    tz_offset_minutes: int = Query(default=0),
):
    """
    Return completed-todo effort sums grouped by local calendar day.

    `since` is a local ISO date; defaults to 30 days ago.
    `tz_offset_minutes` is JS Date.getTimezoneOffset() — minutes UTC is ahead
    of local time (e.g. 420 for UTC-7). The backend negates it to shift UTC
    timestamps into the caller's local date before grouping.
    """
    conn = db.get_conn()
    if since is None:
        from datetime import timedelta
        since = (datetime.now(timezone.utc) - timedelta(days=30)).date().isoformat()

    # SQLite modifier to convert UTC stored timestamps → local calendar date.
    # getTimezoneOffset() is positive when local is behind UTC, so negate it.
    offset_modifier = f"{-tz_offset_minutes} minutes"
    # With effort points off, every completed todo counts as 1. Stored points
    # are untouched, so turning points back on restores the old weights.
    points_on = db.points_enabled(conn)
    unpointed = DEFAULT_UNPOINTED_EFFORT if points_on else 1.0
    weight = "COALESCE(effort, ?)" if points_on else "?"

    rows = conn.execute(
        "SELECT date(completed_at, ?) AS day, project_id, "
        f"       SUM({weight}) AS n "
        "FROM todos "
        "WHERE completed = 1 AND completed_at IS NOT NULL "
        "  AND date(completed_at, ?) >= date(?) "
        "GROUP BY day, project_id "
        "ORDER BY day, project_id",
        (offset_modifier, unpointed, offset_modifier, since),
    ).fetchall()

    by_day: dict[str, dict[str, float]] = {}
    for r in rows:
        by_day.setdefault(r["day"], {})[str(r["project_id"])] = float(r["n"])

    accomplishment_rows = conn.execute(
        "SELECT date(t.completed_at, ?) AS day, t.id AS todo_id, "
        "       t.project_id, p.name AS project_name, t.text, "
        f"       {weight.replace('effort', 't.effort')} AS effort "
        "FROM todos t JOIN projects p ON p.id = t.project_id "
        "WHERE t.completed = 1 AND t.completed_at IS NOT NULL "
        "  AND date(t.completed_at, ?) >= date(?) "
        "ORDER BY day DESC, t.completed_at DESC, t.id DESC",
        (offset_modifier, unpointed, offset_modifier, since),
    ).fetchall()
    # Sub-tasks at every level below each todo, so the UI can celebrate
    # finishing a big parent. Display only: it never changes any count.
    children: dict[int, list[int]] = {}
    for link in conn.execute("SELECT id, parent_id FROM todos WHERE parent_id IS NOT NULL"):
        children.setdefault(link["parent_id"], []).append(link["id"])

    def subtask_count(todo_id: int) -> int:
        total, stack, seen = 0, list(children.get(todo_id, [])), set()
        while stack:
            child = stack.pop()
            if child in seen:
                continue
            seen.add(child)
            total += 1
            stack.extend(children.get(child, []))
        return total

    accomplishments_by_day: dict[str, list[dict[str, Any]]] = {}
    for row in accomplishment_rows:
        accomplishments_by_day.setdefault(row["day"], []).append(
            {
                "todo_id": row["todo_id"],
                "project_id": row["project_id"],
                "project_name": row["project_name"],
                "text": row["text"],
                "effort": float(row["effort"]),
                "subtask_count": subtask_count(row["todo_id"]),
            }
        )

    total = conn.execute(
        "SELECT COUNT(*) AS n FROM todos "
        "WHERE completed = 1 AND date(completed_at, ?) >= date(?)",
        (offset_modifier, since),
    ).fetchone()["n"]

    return {
        "since": since,
        "total_completed": int(total),
        "by_day": by_day,
        "accomplishments_by_day": accomplishments_by_day,
        "points_enabled": points_on,
    }


# ---------------------------------------------------------------------------
# Day overrides (click-to-toggle holiday / workday on heatmap dots)
# ---------------------------------------------------------------------------

class SettingsUpdate(BaseModel):
    daily_goal: Optional[int] = Field(default=None, ge=1, le=50)
    vel_goal: Optional[float] = Field(default=None, ge=0.1, le=20.0)
    retire_hours: Optional[int] = Field(default=None, ge=1, le=720)
    points_enabled: Optional[bool] = None
    board_sort: Optional[Literal["activity", "manual"]] = None


class DayOverrideIn(BaseModel):
    date: str  # YYYY-MM-DD


@app.get("/api/day-overrides")
async def get_day_overrides():
    rows = db.get_conn().execute("SELECT date FROM day_overrides").fetchall()
    return {"dates": [r["date"] for r in rows]}


@app.post("/api/day-overrides/toggle")
async def toggle_day_override(body: DayOverrideIn):
    conn = db.get_conn()
    existing = conn.execute(
        "SELECT 1 FROM day_overrides WHERE date = ?", (body.date,)
    ).fetchone()
    if existing:
        conn.execute("DELETE FROM day_overrides WHERE date = ?", (body.date,))
    else:
        conn.execute("INSERT INTO day_overrides (date) VALUES (?)", (body.date,))
    rows = conn.execute("SELECT date FROM day_overrides").fetchall()
    _notify_change()
    return {"dates": [r["date"] for r in rows]}


# ---------------------------------------------------------------------------
# Settings (server-synced across devices; theme stays client-only)
# ---------------------------------------------------------------------------

@app.get("/api/search")
async def search_todos(
    q: str = Query(default=""),
    include_completed: bool = Query(default=False),
):
    """
    Keyword search over todos (matches text and notes fields).

    q is split on whitespace into tokens; a todo matches if ANY token appears
    in its text or notes (OR semantics). Single-token queries behave as before.
    A token of the form "#123" or "123" also matches todo id 123 exactly; such
    exact-id hits sort ahead of other results.

    Returns enriched context per result for use by agents / RAG pipelines:
      - todo:                 full todo object
      - project:              id, name, category
      - ancestors:            chain of parent todos from root → direct parent
      - recently_completed:   up to 10 most recently completed todos in same project
      - sibling_count:        active (non-completed) todos sharing the same parent
      - effort:               todo.effort (may be null)

    By default only active (non-completed) todos are searched.
    Pass include_completed=true to also match completed todos.
    """
    q = q.strip()
    if not q:
        return {"q": q, "results": []}
    tokens = [t for t in q.lower().split() if t]
    if not tokens:
        return {"q": q, "results": []}

    conn = db.get_conn()

    # Non-archived projects
    proj_rows = conn.execute(
        "SELECT * FROM projects WHERE archived = 0 ORDER BY category, display_order, id"
    ).fetchall()
    if not proj_rows:
        return {"q": q, "results": []}
    projects_by_id: dict[int, dict] = {r["id"]: _project_to_dict(r) for r in proj_rows}
    pid_placeholders = ",".join("?" * len(projects_by_id))

    # All todos for those projects (needed for ancestor chain, sibling count, recently_completed)
    all_rows = conn.execute(
        f"SELECT * FROM todos WHERE project_id IN ({pid_placeholders})",
        list(projects_by_id.keys()),
    ).fetchall()
    todos_by_id: dict[int, dict] = {}
    todos_by_project: dict[int, list[dict]] = {}
    calendar = _calendar_on(conn)
    for r in all_rows:
        t = _todo_to_dict(r, calendar)
        todos_by_id[t["id"]] = t
        todos_by_project.setdefault(t["project_id"], []).append(t)

    id_tokens = {int(m.group(1)) for t in tokens if (m := re.fullmatch(r"#?(\d+)", t))}

    def _todo_matches(todo: dict) -> bool:
        if todo["id"] in id_tokens:
            return True
        text = (todo["text"] or "").lower()
        notes_lower = [note_text(n).lower() for n in (todo.get("notes") or [])]
        return any(
            tok in text or any(tok in n for n in notes_lower)
            for tok in tokens
        )

    results = []
    for todo in todos_by_id.values():
        if not include_completed and todo["completed"]:
            continue
        if not _todo_matches(todo):
            continue

        project = projects_by_id.get(todo["project_id"])
        if project is None:
            continue

        # Ancestor chain: root → direct parent (outermost first)
        ancestors: list[dict] = []
        cur_id = todo.get("parent_id")
        while cur_id is not None:
            anc = todos_by_id.get(cur_id)
            if anc is None:
                break
            ancestors.insert(0, {
                "id": anc["id"],
                "text": anc["text"],
                "completed": anc["completed"],
            })
            cur_id = anc.get("parent_id")

        # Recently completed in same project (last 10 by completed_at DESC)
        proj_todos = todos_by_project.get(todo["project_id"], [])
        recently_completed = sorted(
            [t for t in proj_todos if t["completed"] and t.get("completed_at")],
            key=lambda t: t.get("completed_at") or "",
            reverse=True,
        )[:10]

        # Active sibling count (same parent, not completed, not self)
        parent_id = todo.get("parent_id")
        sibling_count = sum(
            1 for t in proj_todos
            if t["id"] != todo["id"]
            and t.get("parent_id") == parent_id
            and not t["completed"]
        )

        results.append({
            "todo": todo,
            "project": {
                "id": project["id"],
                "name": project["name"],
                "category": project["category"],
            },
            "ancestors": ancestors,
            "recently_completed": [
                {
                    "id": t["id"],
                    "text": t["text"],
                    "completed_at": t.get("completed_at"),
                    "effort": t.get("effort"),
                }
                for t in recently_completed
            ],
            "sibling_count": sibling_count,
            "effort": todo.get("effort"),
        })

    # Exact-id hits first, then active, then completed; otherwise preserve insertion order
    results.sort(key=lambda r: (r["todo"]["id"] not in id_tokens, bool(r["todo"]["completed"])))
    return {"q": q, "results": results}


@app.get("/api/rows")
async def list_board_rows():
    """The board's rows (priority tiers), top to bottom, with project counts."""
    return {"rows": db.list_rows()}


@app.put("/api/rows")
async def apply_board_rows(payload: BoardRowsPlan):
    """Apply a row-editor session (rename, add, reorder, delete + move) atomically."""
    try:
        rows = db.apply_row_plan(
            [item.model_dump() for item in payload.rows],
            [item.model_dump() for item in payload.deletions],
        )
    except db.RowError as exc:
        raise HTTPException(400, str(exc)) from exc
    _notify_change()
    return {"rows": rows}


@app.post("/api/onboarding/complete")
async def complete_onboarding():
    """Clear the first-run Learn Agenda offer."""
    db.set_onboarding_pending(False)
    _notify_change()
    return db.get_settings()


@app.post("/api/onboarding/restart")
async def restart_onboarding():
    """Offer the first-run Learn Agenda setup again on next load."""
    db.set_onboarding_pending(True)
    _notify_change()
    return db.get_settings()


@app.get("/api/settings")
async def get_settings():
    """Return the current server-side settings."""
    return db.get_settings()


@app.patch("/api/settings")
async def patch_settings(payload: SettingsUpdate):
    """Update one or more settings; broadcasts an SSE event so other clients refresh."""
    data = payload.model_dump(exclude_none=True)
    result = db.patch_settings(data)
    _notify_change()
    return result


# ---------------------------------------------------------------------------
# API: custom style (Settings › Appearance; custom_style.py)
# The board's own CSS, kept in its database with a short history. Every
# write is sanitized here before it's stored; an empty style changes nothing.
# ---------------------------------------------------------------------------

class StyleUpdate(BaseModel):
    css: str = Field(default="", max_length=custom_style.MAX_CSS * 2)
    summary: str = Field(default="", max_length=500)
    source: Literal["app", "agent"] = "app"
    dry_run: bool = False


class StyleRevert(BaseModel):
    version: Optional[int] = None
    source: Literal["app", "agent"] = "app"


def _style_payload(result: dict) -> dict:
    # "enabled" is always true now that Custom style is no longer a switch;
    # kept so an older MCP server reading it doesn't report the style as off.
    return {**result, "enabled": True}


@app.get("/api/style")
async def get_style(reference: bool = False):
    """The current custom style. With reference=true, also the styling API
    (tokens, hooks, rules, an example) that custom CSS should use."""
    out = _style_payload(custom_style.current(db.get_conn()))
    if reference:
        out["reference"] = custom_style.reference()
    return out


@app.put("/api/style")
async def put_style(body: StyleUpdate):
    """Replace the custom style. Anything that could load from the network is
    removed (listed in "dropped"); CSS too malformed to check is refused."""
    try:
        result = custom_style.save(db.get_conn(), body.css, body.summary, body.source, body.dry_run)
    except custom_style.StyleError as exc:
        raise HTTPException(status_code=400, detail=str(exc))
    if result["changed"] and not body.dry_run:
        _notify_change()
    return _style_payload(result)


@app.get("/api/style/history")
async def get_style_history(limit: int = Query(10, ge=1, le=custom_style.HISTORY_KEEP),
                            css: bool = True):
    """Kept versions, newest first (the first is the current style)."""
    return {"versions": custom_style.history(db.get_conn(), limit, with_css=css),
            "kept": custom_style.HISTORY_KEEP}


@app.post("/api/style/revert")
async def revert_style(body: StyleRevert):
    """Go back to an earlier version (default: the one before the current),
    saved as a new version so the revert can be undone too."""
    try:
        result = custom_style.revert(db.get_conn(), body.version, body.source)
    except custom_style.StyleError as exc:
        raise HTTPException(status_code=400, detail=str(exc))
    _notify_change()
    return _style_payload(result)


# ---------------------------------------------------------------------------
# API: use Agenda on your other devices (Settings › Other devices;
# remote_devices.py, docs/remote_devices.md). Only /api/remote/hello
# is reachable from a paired device; the rest are for Settings on this Mac,
# which the request check above keeps to this Mac.
# ---------------------------------------------------------------------------

@app.get("/api/remote/hello")
async def remote_hello(request: Request):
    """What a paired device sees first: which Mac and Agenda it reached."""
    conn = db.get_conn()
    if not remote_devices.enabled(conn):
        raise HTTPException(status_code=404, detail="Not Found")
    device = request.scope.get("agenda_remote_device") or {}
    return {"ok": True, "mac": await asyncio.to_thread(remote_devices.mac_name),
            "agenda_version": remote_devices.agenda_version(),
            "sync_schema": remote_devices.SYNC_SCHEMA, "device": device.get("name")}


@app.get("/api/remote")
async def remote_status(request: Request, detect: bool = True):
    """Settings' view: the configured name, what Tailscale reports, the
    serve command, the paired devices, and whether remote access is open
    ("enabled": the name is saved and a device is paired). Settings asks only
    when the user opens Other devices, so Tailscale isn't read before that."""
    conn = db.get_conn()
    found = await asyncio.to_thread(remote_devices.detect_tailscale) if detect else \
        {"cli": remote_devices.tailscale_cli(), "name": None, "error": None}
    port = request.url.port or int(os.environ.get("AGENDA_PORT", "8552"))
    return {"enabled": remote_devices.enabled(conn), "tailscale_name": remote_devices.configured_name(conn),
            "detected": found, "serve_command": remote_devices.serve_command(found.get("cli"), port),
            "devices": remote_devices.list_devices(conn)}


class RemoteConfig(BaseModel):
    tailscale_name: str


@app.put("/api/remote/config")
async def remote_config(body: RemoteConfig):
    conn = db.get_conn()
    try:
        name = remote_devices.set_configured_name(conn, body.tailscale_name)
    except ValueError as exc:
        raise HTTPException(status_code=400, detail=str(exc))
    return {"tailscale_name": name}


class RemoteDeviceCreate(BaseModel):
    name: str


@app.post("/api/remote/devices")
async def remote_add_device(body: RemoteDeviceCreate):
    """Pair a device. The token is in this response and nowhere else."""
    conn = db.get_conn()
    try:
        mac = await asyncio.to_thread(remote_devices.mac_name)
        result = remote_devices.add_device(conn, body.name, mac=mac)
    except ValueError as exc:
        raise HTTPException(status_code=400, detail=str(exc))
    return JSONResponse(result, headers={"Cache-Control": "no-store"})


@app.delete("/api/remote/devices/{device_id}")
async def remote_revoke_device(device_id: int):
    """Revoke a device at once. Revoking the last one closes remote access."""
    if not remote_devices.revoke_device(db.get_conn(), device_id):
        raise HTTPException(status_code=404, detail="No such paired device")
    return {"ok": True, "devices": remote_devices.list_devices(db.get_conn())}


# Feedback from a paired Android phone (android_feedback.py). Only the POST is
# on REMOTE_ROUTES; reading it back is for programs on this Mac.

def _feedback_root():
    return android_feedback.feedback_dir(db.DB_PATH)


@app.post("/api/remote/feedback")
async def remote_feedback(request: Request):
    """A tester's note and screenshot from a paired phone, saved beside the
    board. Capped at android_feedback.MAX_BODY_BYTES, refused unread past it."""
    device = request.scope.get("agenda_remote_device")
    if not device:
        raise HTTPException(status_code=403, detail="Only a paired device sends feedback.")
    cap = android_feedback.MAX_BODY_BYTES
    try:
        declared = int(request.headers.get("content-length") or 0)
    except ValueError:
        declared = 0
    if declared > cap:
        raise HTTPException(status_code=413, detail="That feedback is too large for this Mac.")
    body = bytearray()
    async for chunk in request.stream():
        body += chunk
        if len(body) > cap:
            raise HTTPException(status_code=413, detail="That feedback is too large for this Mac.")
    try:
        payload = json.loads(bytes(body) or b"{}")
    except ValueError:
        raise HTTPException(status_code=400, detail="Feedback must be JSON.")
    if not isinstance(payload, dict):
        raise HTTPException(status_code=400, detail="Feedback must be a JSON object.")
    try:
        result = await asyncio.to_thread(android_feedback.save, payload, device, _feedback_root())
    except android_feedback.FeedbackError as exc:
        raise HTTPException(status_code=exc.status, detail=str(exc))
    log.info("feedback received from a paired device: %s", result["id"])
    return result


@app.get("/api/feedback")
async def feedback_list():
    """Feedback from paired phones, newest first (local only)."""
    return {"folder": str(_feedback_root()), "items": android_feedback.list_items(_feedback_root())}


@app.get("/api/feedback/{item_id}")
async def feedback_item(item_id: str):
    item = android_feedback.get_item(item_id, _feedback_root())
    if item is None:
        raise HTTPException(status_code=404, detail="No such feedback")
    return item


@app.get("/api/feedback/{item_id}/screenshot")
async def feedback_screenshot(item_id: str):
    item = android_feedback.get_item(item_id, _feedback_root())
    if item is None or not item.get("screenshot_path"):
        raise HTTPException(status_code=404, detail="No screenshot")
    media = "image/png" if item["screenshot_path"].endswith(".png") else "image/jpeg"
    return FileResponse(item["screenshot_path"], media_type=media)


# ---------------------------------------------------------------------------
# API: meetings recorded on a paired Android phone (remote_meetings.py).
# Reachable from a paired device (REMOTE_ROUTES) and from this Mac; only
# once remote access is open (remote_devices.enabled: a name saved and a device paired).
# ---------------------------------------------------------------------------

_remote_meeting_locks: dict[str, asyncio.Lock] = {}


def _remote_meetings_conn() -> sqlite3.Connection:
    conn = db.get_conn()
    if not remote_devices.enabled(conn):
        raise HTTPException(status_code=404, detail="Not Found")
    return conn


def _remote_device_name(request: Request) -> Optional[str]:
    return (request.scope.get("agenda_remote_device") or {}).get("name")


def _remote_problem(exc: "remote_meetings.Problem") -> JSONResponse:
    return JSONResponse(status_code=exc.status, content={"detail": exc.detail, **exc.extra})


async def _remote_json(request: Request) -> dict[str, Any]:
    if (request.headers.get("content-type") or "").split(";")[0].strip().lower() != "application/json":
        raise remote_meetings.Problem(415, "Send this as JSON.")
    raw = await request.body()
    if len(raw) > 256_000:
        raise remote_meetings.Problem(413, "That's too much for a meeting's details.")
    try:
        body = json.loads(raw or b"{}")
    except ValueError:
        raise remote_meetings.Problem(400, "That isn't JSON.")
    if not isinstance(body, dict):
        raise remote_meetings.Problem(400, "Send a JSON object.")
    return body


@app.post("/api/remote/meetings/upload")
async def remote_meeting_upload(request: Request):
    """Declare a recording; answers how much of it this Mac already has."""
    conn = _remote_meetings_conn()
    try:
        body = await _remote_json(request)
        return await asyncio.to_thread(remote_meetings.start, conn, body, device=_remote_device_name(request))
    except remote_meetings.Problem as exc:
        return _remote_problem(exc)


@app.put("/api/remote/meetings/audio")
async def remote_meeting_audio(request: Request, meeting_id: str = Query(...), offset: int = Query(..., ge=0)):
    """Append one chunk of the recording, at exactly where the upload stopped."""
    _remote_meetings_conn()
    try:
        meeting_id = remote_meetings.check_id(meeting_id)
        kind = (request.headers.get("content-type") or "").split(";")[0].strip().lower()
        if kind != remote_meetings.CHUNK_CONTENT_TYPE:
            raise remote_meetings.Problem(415, "Send the audio as application/octet-stream.")
        declared = request.headers.get("content-length")
        length = int(declared) if declared and declared.isdigit() else None
        lock = _remote_meeting_locks.setdefault(meeting_id, asyncio.Lock())
        if lock.locked():
            raise remote_meetings.Problem(409, "This recording is already being sent.",
                                          received=remote_meetings.received(meeting_id))
        async with lock:
            part, manifest = remote_meetings.chunk_target(meeting_id, offset, length)
            room = min(remote_meetings.MAX_CHUNK_BYTES, int(manifest["size"]) - offset)
            buffer = bytearray()
            async for piece in request.stream():
                buffer.extend(piece)
                if len(buffer) > room:
                    raise remote_meetings.Problem(413, "That's more audio than this upload can take.",
                                                  received=remote_meetings.received(meeting_id))
            if length is not None and len(buffer) != length:
                raise remote_meetings.Problem(400, "The chunk was cut short.",
                                              received=remote_meetings.received(meeting_id))

            def append() -> int:
                with part.open("ab") as handle:
                    handle.write(buffer)
                    handle.flush()
                    os.fsync(handle.fileno())
                return remote_meetings.received(meeting_id)
            try:
                have = await asyncio.to_thread(append)
            except OSError as exc:
                raise remote_meetings.Problem(507, f"Couldn't store the audio on this Mac: {exc}",
                                              received=remote_meetings.received(meeting_id))
            return {"state": "uploading", "received": have}
    except remote_meetings.Problem as exc:
        return _remote_problem(exc)


@app.post("/api/remote/meetings/finish")
async def remote_meeting_finish(request: Request):
    """All the audio is here: check it and file the meeting (idempotent)."""
    conn = _remote_meetings_conn()
    try:
        body = await _remote_json(request)
        meeting_id = remote_meetings.check_id(body.get("meeting_id"))
        async with _remote_meeting_locks.setdefault(meeting_id, asyncio.Lock()):
            result = await asyncio.to_thread(remote_meetings.finish, conn, body, device=_remote_device_name(request))
        _remote_meeting_locks.pop(meeting_id, None)
    except remote_meetings.Problem as exc:
        return _remote_problem(exc)
    if result.pop("created", False):
        # Like a drop: the project note now; the summary again once the
        # Mac's meeting helper has transcribed it.
        _spawn_meeting_task(_summarize_meeting(result["mac_meeting_id"], note=True))
        _notify_change()
    return result


@app.get("/api/remote/meetings/status")
async def remote_meeting_status(ids: str = Query("", max_length=8000)):
    """Each recording's state here: unknown, uploading, filed, transcribed or removed."""
    conn = _remote_meetings_conn()
    wanted = [i for i in ids.split(",") if i.strip()][: remote_meetings.MAX_STATUS_IDS]
    out: dict[str, Any] = {}
    for raw in wanted:
        try:
            meeting_id = remote_meetings.check_id(raw)
        except remote_meetings.Problem:
            continue
        out[meeting_id] = remote_meetings.state(conn, meeting_id)
    return {"meetings": out}


@app.post("/api/remote/meetings/details")
async def remote_meeting_details(request: Request):
    """Title, project, who was there or Sensitive changed on the phone after filing."""
    conn = _remote_meetings_conn()
    try:
        body = await _remote_json(request)
        result = await asyncio.to_thread(remote_meetings.update_details, conn, body)
    except remote_meetings.Problem as exc:
        return _remote_problem(exc)
    _notify_change()
    return result


# ---------------------------------------------------------------------------
# API: feature switches (features.py is the registry)
# ---------------------------------------------------------------------------

@app.get("/api/features")
async def get_features():
    """Every registered switch with its current value. Device-scope switches
    report their default: each browser keeps its own choice in localStorage."""
    return {"features": features.list_features(db.get_conn())}


@app.patch("/api/features")
async def patch_features(request: Request):
    """Set board-scope switches: {"key": value, ...}. Rejects unknown keys,
    device-scope keys, and values the registry doesn't allow; writes nothing
    unless every entry is valid."""
    try:
        payload = await request.json()
    except ValueError:
        raise HTTPException(status_code=400, detail="body must be JSON")
    try:
        result = features.set_features(db.get_conn(), payload)
    except features.FeatureError as exc:
        raise HTTPException(status_code=400, detail=str(exc))
    _notify_change()
    return {"features": result}


@app.get("/api/features/{key}/doc")
async def get_feature_doc(key: str):
    """The plain-language half of a switch's docs/features page (Learn more)."""
    text = features.read_doc(key)
    if text is None:
        raise HTTPException(status_code=404, detail=f"no doc for feature {key!r}")
    return {"key": key, "markdown": text}


# ---------------------------------------------------------------------------
# API: AI usage ledger (opt-in, local only)
# ---------------------------------------------------------------------------

_ISO_DATE = r"^\d{4}-\d{2}-\d{2}$"


class UsageConfigUpdate(BaseModel):
    enabled: Optional[bool] = None
    scan_interval_minutes: Optional[int] = Field(default=None, ge=1, le=1440)


class UsageEventIn(BaseModel):
    event_key: str = Field(..., min_length=1, max_length=300)
    ts: str = Field(..., min_length=10, max_length=40)
    model: str = Field(..., min_length=1, max_length=200)
    session_id: Optional[str] = Field(default=None, max_length=300)
    provider: Optional[str] = Field(default=None, max_length=100)
    cwd: Optional[str] = Field(default=None, max_length=4096)
    git_branch: Optional[str] = Field(default=None, max_length=500)
    client_version: Optional[str] = Field(default=None, max_length=100)
    speed: Optional[str] = Field(default=None, max_length=50)
    input_tokens: int = Field(default=0, ge=0)
    output_tokens: int = Field(default=0, ge=0)
    cache_read_tokens: int = Field(default=0, ge=0)
    cache_write_5m_tokens: int = Field(default=0, ge=0)
    cache_write_1h_tokens: int = Field(default=0, ge=0)
    reasoning_tokens: int = Field(default=0, ge=0)
    web_search_requests: int = Field(default=0, ge=0)
    reported_cost_usd: Optional[float] = Field(default=None, ge=0)


class UsageSessionIn(BaseModel):
    session_id: str = Field(..., min_length=1, max_length=300)
    reported_cost_usd: Optional[float] = Field(default=None, ge=0)
    reported_model_usage: dict[str, Any] = Field(default_factory=dict)


class UsageMarkerIn(BaseModel):
    session_id: str = Field(..., min_length=1, max_length=300)
    ts: str = Field(..., min_length=10, max_length=40)
    todo_id: int = Field(..., ge=1)
    kind: str = Field(..., pattern=r"^(running|copy_block|manual)$")


class UsageBatchIn(BaseModel):
    format_version: int = Field(..., ge=1, le=1)
    source: str = Field(..., pattern=r"^[a-z][a-z0-9_.-]{0,63}$")
    machine_id: str = Field(..., min_length=1, max_length=100)
    machine_label: Optional[str] = Field(default=None, max_length=200)
    events: list[UsageEventIn] = Field(default_factory=list, max_length=usage_ledger.MAX_EVENTS_PER_BATCH)
    sessions: list[UsageSessionIn] = Field(default_factory=list, max_length=usage_ledger.MAX_EVENTS_PER_BATCH)
    markers: list[UsageMarkerIn] = Field(default_factory=list, max_length=usage_ledger.MAX_EVENTS_PER_BATCH)


@app.get("/api/usage/config")
async def get_usage_config():
    """Report whether local AI usage collection is enabled and the last scan."""
    return usage_ledger.get_config()


@app.patch("/api/usage/config")
async def patch_usage_config(payload: UsageConfigUpdate):
    result = usage_ledger.patch_config(payload.model_dump(exclude_none=True))
    if payload.enabled:
        asyncio.create_task(_run_usage_scan())
    return result


@app.post("/api/usage/scan")
async def scan_usage():
    """Scan this Mac's AI tool logs now (works even while disabled)."""
    return await _run_usage_scan(force=True)


@app.post("/api/usage/events")
async def ingest_usage_events(payload: UsageBatchIn):
    """Ingest one batch in Agenda's open usage-event format (idempotent)."""
    return await asyncio.to_thread(usage_ledger.ingest, payload.model_dump())


@app.get("/api/usage/summary")
async def usage_summary(
    group_by: str = Query(default="day", pattern=r"^(day|model|source|machine|session)$"),
    since: Optional[str] = Query(default=None, pattern=_ISO_DATE),
    until: Optional[str] = Query(default=None, pattern=_ISO_DATE),
    tz_offset_minutes: int = Query(default=0, ge=-900, le=900),
):
    """Token totals and API-equivalent estimates (not billed spend)."""
    return usage_ledger.summary(group_by, since, until, tz_offset_minutes)


@app.get("/api/usage/sessions")
async def usage_sessions(
    since: Optional[str] = Query(default=None, pattern=_ISO_DATE),
    tz_offset_minutes: int = Query(default=0, ge=-900, le=900),
):
    """Per-session totals, the tool's own reported cost, and todo markers."""
    return {"sessions": usage_ledger.sessions(since, tz_offset_minutes)}


class UsageAssignment(BaseModel):
    project_id: Optional[int] = Field(default=None, ge=1)
    todo_id: Optional[int] = Field(default=None, ge=1)


@app.get("/api/usage/by-project")
async def usage_by_project(
    since: Optional[str] = Query(default=None, pattern=_ISO_DATE),
    until: Optional[str] = Query(default=None, pattern=_ISO_DATE),
    tz_offset_minutes: int = Query(default=0, ge=-900, le=900),
):
    """API-equivalent usage per project and local day, with attribution shares."""
    return await asyncio.to_thread(usage_ledger.by_project, since, until, tz_offset_minutes)


@app.get("/api/usage/todos/{todo_id}")
async def usage_for_todo(todo_id: int):
    """All-time usage attributed to a todo and its subtasks."""
    return await asyncio.to_thread(usage_ledger.for_todo, todo_id)


@app.get("/api/usage/unattributed")
async def usage_unattributed(
    since: Optional[str] = Query(default=None, pattern=_ISO_DATE),
    until: Optional[str] = Query(default=None, pattern=_ISO_DATE),
    tz_offset_minutes: int = Query(default=0, ge=-900, le=900),
):
    """Sessions no rule could attribute, for manual assignment."""
    return {"sessions": await asyncio.to_thread(
        usage_ledger.unattributed_sessions, since, tz_offset_minutes, until=until)}


class UsageColor(BaseModel):
    color: str = Field(pattern=r"^#[0-9a-fA-F]{6}$")


@app.get("/api/usage/colors")
async def usage_colors():
    """Each project's chart color (#rrggbb); new projects get a free hue."""
    colors = await asyncio.to_thread(usage_ledger.project_colors)
    return {"colors": {str(pid): c for pid, c in colors.items()}}


@app.put("/api/usage/colors/{project_id}")
async def set_usage_color(project_id: int, payload: UsageColor):
    """Set a project's color. Only its hue is used; lightness follows the theme."""
    if db.get_conn().execute("SELECT 1 FROM projects WHERE id = ?", (project_id,)).fetchone() is None:
        raise HTTPException(404, "project not found")
    usage_ledger.set_project_color(project_id, payload.color)
    _notify_change()
    return {"project_id": project_id, "color": payload.color.lower()}


@app.delete("/api/usage/colors/{project_id}")
async def clear_usage_color(project_id: int):
    """Forget a project's color; the next read assigns a free hue."""
    usage_ledger.set_project_color(project_id, None)
    _notify_change()
    return {"project_id": project_id}


@app.put("/api/usage/sessions/{source}/{session_id}/assignment")
async def assign_usage_session(source: str, session_id: str, payload: UsageAssignment):
    """Manually attribute a session to a project or todo (overrides markers)."""
    conn = db.get_conn()
    if payload.todo_id is not None:
        if conn.execute("SELECT 1 FROM todos WHERE id = ?", (payload.todo_id,)).fetchone() is None:
            raise HTTPException(404, "todo not found")
    elif payload.project_id is not None:
        if conn.execute("SELECT 1 FROM projects WHERE id = ?", (payload.project_id,)).fetchone() is None:
            raise HTTPException(404, "project not found")
    else:
        raise HTTPException(422, "project_id or todo_id is required")
    usage_ledger.assign_session(source, session_id, payload.project_id, payload.todo_id)
    _notify_change()
    return {"ok": True}


@app.delete("/api/usage/sessions/{source}/{session_id}/assignment", status_code=204)
async def clear_usage_assignment(source: str, session_id: str):
    usage_ledger.assign_session(source, session_id, None, None)
    _notify_change()


class UsageBillingIn(BaseModel):
    source: str = Field(..., pattern=r"^[a-z][a-z0-9_.-]{0,63}$")
    label: str = Field(..., min_length=1, max_length=200)
    kind: str = Field(default="monthly", pattern=r"^(monthly|one_off)$")
    amount_usd: float = Field(..., ge=0, le=1_000_000)
    start_date: str = Field(..., pattern=_ISO_DATE)
    end_date: Optional[str] = Field(default=None, pattern=_ISO_DATE)

    def to_row(self) -> dict[str, Any]:
        if self.end_date and self.end_date < self.start_date:
            raise HTTPException(422, "end_date is before start_date")
        row = self.model_dump()
        row["amount_micros"] = usage_ledger._usd_to_micros(row.pop("amount_usd"))
        return row


@app.get("/api/usage/billing")
async def list_usage_billing():
    """What the user actually pays for each AI tool."""
    return {"charges": usage_ledger.list_billing()}


@app.post("/api/usage/billing", status_code=201)
async def add_usage_billing(payload: UsageBillingIn):
    result = usage_ledger.add_billing(payload.to_row())
    _notify_change()
    return result


@app.put("/api/usage/billing/{billing_id}")
async def replace_usage_billing(billing_id: int, payload: UsageBillingIn):
    result = usage_ledger.update_billing(billing_id, payload.to_row())
    if result is None:
        raise HTTPException(404, "charge not found")
    _notify_change()
    return result


@app.delete("/api/usage/billing/{billing_id}", status_code=204)
async def delete_usage_billing(billing_id: int):
    if not usage_ledger.delete_billing(billing_id):
        raise HTTPException(404, "charge not found")
    _notify_change()


class QuotaConfigUpdate(BaseModel):
    target_pct: Optional[float] = Field(default=None, gt=0, le=100)
    tolerance_pp: Optional[float] = Field(default=None, ge=0, le=50)


@app.get("/api/quota")
async def quota_state():
    """Usage-limit windows with pace (quota used vs. window time elapsed)."""
    def _read():
        usage_quota.ingest_spool()
        return usage_quota.state()
    return await asyncio.to_thread(_read)


@app.patch("/api/quota/config")
async def patch_quota_config(payload: QuotaConfigUpdate):
    return usage_quota.patch_config(payload.model_dump(exclude_none=True))


class ClaudeStatusLineAction(BaseModel):
    action: str = Field(..., pattern=r"^(connect|disconnect)$")


@app.get("/api/quota/claude-setup")
async def claude_setup_status():
    """Whether Claude Code's status line feeds Agenda's usage-limit dials."""
    return await asyncio.to_thread(claude_statusline_setup.status)


@app.post("/api/quota/claude-setup")
async def claude_setup_change(payload: ClaudeStatusLineAction):
    """Connect or disconnect Claude Code's status line (~/.claude/settings.json)."""
    fn = claude_statusline_setup.connect if payload.action == "connect" else claude_statusline_setup.disconnect
    try:
        return await asyncio.to_thread(fn)
    except claude_statusline_setup.SetupError as e:
        raise HTTPException(409, str(e)) from e


def _mcp_server_path() -> Optional[Path]:
    """The bundled agent-pack MCP server: Resources/agent-integration in the
    app (this file is in Resources/server), or the repo's own copy."""
    here = Path(__file__).resolve().parent
    for base in (here.parent, here):
        path = base / "agent-integration" / "mcp" / "agenda_mcp.py"
        if path.is_file():
            return path
    return None


@app.get("/api/agent-integration/mcp")
async def mcp_setup():
    """How an MCP client starts this install's Agenda MCP server.

    Uses the Python that runs this server (the app's bundled runtime), with
    -I -B so it never writes bytecode into the signed app bundle.
    """
    path = _mcp_server_path()
    if path is None:
        return {"available": False}
    args = ["-I", "-B", str(path)]
    env: dict[str, str] = {}
    port = os.environ.get("AGENDA_PORT", "8552")
    if port != "8552":
        env["AGENDA_URL"] = f"http://127.0.0.1:{port}"
    env_prefix = "".join(f"--env {k}={shlex.quote(v)} " for k, v in env.items())
    claude = (
        f"claude mcp add --scope user {env_prefix}agenda -- "
        + " ".join(shlex.quote(a) for a in [sys.executable, *args])
    )
    server: dict[str, Any] = {"command": sys.executable, "args": args}
    if env:
        server["env"] = env
    return {
        "available": True,
        "claude_code_command": claude,
        "client_config": {"mcpServers": {"agenda": server}},
    }


@app.get("/api/quota/history")
async def quota_history(
    provider: str = Query(..., pattern=r"^[a-z][a-z0-9_.-]{0,63}$"),
    window: str = Query(..., pattern=r"^[a-z][a-z0-9_]{0,63}$"),
    hours: int = Query(default=24, ge=1, le=24 * 60),
):
    import time as _time
    return {"observations": usage_quota.history(provider, window, _time.time() - hours * 3600)}


@app.get("/api/usage/pricing")
async def usage_pricing():
    """The price table in effect (bundled, or the user's editable copy)."""
    return {"path_kind": "user" if usage_ledger.pricing_path() != usage_ledger.BUNDLED_PRICING else "bundled",
            **usage_ledger.load_pricing()}


# ---------------------------------------------------------------------------
# API: lab-note append endpoints
# ---------------------------------------------------------------------------

class NoteAppend(BaseModel):
    text: str = Field(..., min_length=1)
    author: str = "human"  # "human" or "agent"


@app.post("/api/projects/{project_id}/notes", status_code=201)
async def append_project_note(project_id: int, payload: NoteAppend):
    """Prepend a single timestamped lab-note entry to a project's notes (newest-first)."""
    conn = db.get_conn()
    row = conn.execute("SELECT * FROM projects WHERE id = ?", (project_id,)).fetchone()
    if row is None:
        raise HTTPException(status_code=404, detail="project not found")
    now = _now()
    entry = note_entry(payload.text.strip(), payload.author, now)
    try:
        existing = json.loads(row["notes"] or "[]")
        if not isinstance(existing, list):
            existing = []
    except Exception:
        existing = []
    conn.execute(
        "UPDATE projects SET notes = ?, updated_at = ? WHERE id = ?",
        (json.dumps([entry] + existing), now, project_id),
    )
    _notify_change()
    return _project_with_todos(project_id)


@app.post("/api/todos/{todo_id}/notes", status_code=201)
async def append_todo_note(todo_id: int, payload: NoteAppend):
    """Prepend a single timestamped lab-note entry to a todo's notes (newest-first)."""
    conn = db.get_conn()
    row = conn.execute("SELECT * FROM todos WHERE id = ?", (todo_id,)).fetchone()
    if row is None:
        raise HTTPException(status_code=404, detail="todo not found")
    now = _now()
    entry = note_entry(payload.text.strip(), payload.author, now)
    try:
        existing = json.loads(row["notes"] or "[]")
        if not isinstance(existing, list):
            existing = []
    except Exception:
        existing = []
    conn.execute(
        "UPDATE todos SET notes = ?, updated_at = ? WHERE id = ?",
        (json.dumps([entry] + existing), now, todo_id),
    )
    _notify_change()
    row = conn.execute("SELECT * FROM todos WHERE id = ?", (todo_id,)).fetchone()
    return _todo_to_dict(row)


# ---------------------------------------------------------------------------
# API: meetings (stored in the database, tagged with projects)
# ---------------------------------------------------------------------------
#
# Every meeting, whether recorded on the iPhone or dropped as files on the
# board, becomes a row in `meetings` (see meeting_store.py). Its files go to
# one folder per meeting under the meetings folder (meetings.default_base(),
# ~/Documents/Agenda Meetings by default), whatever projects it concerns.
# Projects attach as tags; Agenda suggests the likeliest ones.

MEETING_SUMMARY_TIMEOUT_SECONDS = 150
_meeting_tasks: set[asyncio.Task] = set()


def _spawn_meeting_task(coro) -> None:
    task = asyncio.create_task(coro)
    _meeting_tasks.add(task)
    task.add_done_callback(_meeting_tasks.discard)


def _project_row(conn, project_id: int):
    row = conn.execute(
        "SELECT * FROM projects WHERE id = ? AND sync_deleted_at IS NULL", (project_id,)
    ).fetchone()
    if row is None:
        raise HTTPException(status_code=404, detail="project not found")
    return row


def _meeting_or_404(conn, meeting_id: int, *, full: bool = True) -> dict[str, Any]:
    meeting = meeting_store.get(conn, meeting_id, full=full)
    if meeting is None:
        raise HTTPException(status_code=404, detail="meeting not found")
    return meeting


def _prepend_project_note(conn, project_id: int, text: str) -> None:
    row = conn.execute("SELECT notes FROM projects WHERE id = ?", (project_id,)).fetchone()
    if row is None:
        return
    now = _now()
    try:
        existing = json.loads(row["notes"] or "[]")
        if not isinstance(existing, list):
            existing = []
    except Exception:
        existing = []
    conn.execute(
        "UPDATE projects SET notes = ?, updated_at = ? WHERE id = ?",
        (json.dumps([note_entry(text, "human", now)] + existing), now, project_id),
    )


def _drop_repeated_lines(summary: str) -> str:
    """The on-device model, decoding greedily, can loop on one bullet until
    it runs out of tokens: keep each line once, and drop the cut-off line
    such a loop ends on."""
    def key(line: str) -> str:
        return line.strip().lstrip("-*• ").strip().lower()

    seen: set[str] = set()
    out: list[str] = []
    for line in summary.splitlines():
        if key(line) and key(line) in seen:
            continue
        seen.add(key(line))
        out.append(line)
    if len(out) < len(summary.splitlines()) and out and key(out[-1]):
        last = key(out[-1])
        if any(k != last and k.startswith(last) for k in seen):
            out.pop()
    return "\n".join(out).strip()


_SUMMARY_HEADINGS = {"decisions": "Decisions:", "action items": "Action items:"}
_SENTENCE_END = re.compile(r"""[.!?…][)"'”’]*$""")


def _summary_heading(line: str) -> Optional[str]:
    """"Decisions:" / "Action items:" however the model dressed it up
    ("**Action Items:**", "## Decisions"), else None."""
    bare = line.strip().strip("#*_ ").rstrip(":").strip("*_ ").lower()
    return _SUMMARY_HEADINGS.get(bare)


def _is_bullet(line: str) -> bool:
    return bool(re.match(r"\s*(?:[-*•]|\d+[.)])\s+", line))


def _trim_cut_off_end(summary: str) -> str:
    """The on-device model stops at its token budget mid-sentence and says
    nothing about it. Drop a last bullet that doesn't end a sentence, cut a
    last paragraph back to its last full sentence, and drop a heading left
    with nothing under it."""
    lines = summary.rstrip().splitlines()
    while lines and not lines[-1].strip():
        lines.pop()
    if lines and not _SENTENCE_END.search(lines[-1].rstrip()) and _summary_heading(lines[-1]) is None:
        last = lines.pop()
        if not _is_bullet(last):
            ends = [m.end() for m in re.finditer(r"""[.!?…][)"'”’]*(?=\s)""", last)]
            if ends:
                lines.append(last[: ends[-1]])
    while lines and (not lines[-1].strip() or _summary_heading(lines[-1]) is not None):
        lines.pop()
    return "\n".join(lines).strip()


_SECTION_CAPS = {"Decisions:": 6, "Action items:": 8}
_TALK_VERB = re.compile(
    r"(discuss|emphasi[sz]|explain|mention|express|suggest|propos|highlight|stress|"
    r"want|consider|talk|agree)\w*$"
)


def _is_discussion_bullet(bullet: str) -> bool:
    """An "action item" that only reports talk ("Josh emphasized ...",
    "Will and Sam discuss the budget"): the on-device model files much of
    the conversation under action items. Talking *with* someone ("discuss
    the budget with Sam") and agreeing *to* do something are kept."""
    words = re.sub(r"^\s*[-*•]\s+", "", bullet).split()
    for i, word in enumerate(words[:5]):
        verb = _TALK_VERB.match(word.lower().strip(",.;:"))
        if not verb:
            continue
        stem, after = verb.group(1), (words[i + 1].lower() if i + 1 < len(words) else "")
        if stem == "agree" and after == "to":
            return False
        if stem == "talk" and after != "about":
            return False
        if stem in ("discuss", "talk") and " with " in bullet:
            return False
        return True
    return False


def _tidy_summary(summary: str, context: str = "") -> str:
    """Post-process an on-device summary before it's stored: plain section
    headings, "- " bullets, no loops, and no line cut off mid-sentence.
    ``context`` is the "Meeting: ..." line the model was given, which it
    sometimes echoes as its first line."""
    lines: list[str] = []
    section, count = "", 0
    echoes = {c.strip().lower() for c in (context, context.split(" — ")[0]) if c.strip()}
    for line in summary.splitlines():
        bare = line.replace("\\", "").strip().strip("#*_ ")
        if not any(l.strip() for l in lines) and (
            bare.lower() in echoes or bare.rstrip(":").strip("*_ ").lower() in ("overview", "summary")
        ):
            continue
        heading = _summary_heading(line)
        if heading is not None:
            if lines and lines[-1].strip():
                lines.append("")
            lines.append(heading)
            section, count = heading, 0
            continue
        if _is_bullet(line) and section:
            # Past its cap the model is listing the conversation, not
            # summarizing it; and a reported remark isn't an action item.
            if section == "Action items:" and _is_discussion_bullet(line):
                continue
            count += 1
            if count > _SECTION_CAPS[section]:
                continue
        if _is_bullet(line) and not re.match(r"\s*\d", line):
            lines.append("- " + re.sub(r"^\s*[-*•]\s+", "", line).strip())
        else:
            lines.append(line.rstrip())
    return _trim_cut_off_end(_drop_repeated_lines("\n".join(lines)))


def _clip_lines(text: str, limit: int) -> str:
    """At most ``limit`` characters, ending on a whole line."""
    if len(text) <= limit:
        return text
    clipped = text[:limit]
    return (clipped[: clipped.rfind("\n")] if "\n" in clipped else clipped).rstrip()


async def _summarize_text(material: str, context: str) -> tuple[Optional[str], Optional[str]]:
    """(summary, reason it's missing). Apple's on-device model only."""
    summary, reason = await _summarize_text_raw(material, context)
    if summary:
        summary = _tidy_summary(summary, context) or None
        if summary is None:
            reason = "the on-device model couldn't summarize this material"
    return summary, reason


async def _summarize_text_raw(material: str, context: str) -> tuple[Optional[str], Optional[str]]:
    if _local_ai_availability.get("status") != "available":
        return None, "Apple Intelligence isn't available on this Mac"
    if not material.strip():
        return None, "nothing readable to summarize (no transcript or notes)"
    pieces = meeting_drop.chunks(material)
    if len(pieces) == 1:
        # Short meeting: summarize the material itself, not bullets of it.
        result = await _invoke_local_ai(
            {"operation": "summarize", "mode": "combine", "text": pieces[0], "context": context},
            timeout_seconds=MEETING_SUMMARY_TIMEOUT_SECONDS,
        )
        if result.get("status") == "ok" and result.get("summary"):
            return str(result["summary"]).strip(), None
    partials: list[str] = []
    for piece in pieces:
        result = await _invoke_local_ai(
            {"operation": "summarize", "mode": "chunk", "text": piece, "context": context},
            timeout_seconds=MEETING_SUMMARY_TIMEOUT_SECONDS,
        )
        if result.get("status") == "ok" and result.get("summary"):
            partials.append(str(result["summary"]).strip())
    if not partials:
        return None, "the on-device model couldn't summarize this material"
    if len(partials) == 1:
        combined_input = partials[0]
    else:
        combined_input = "\n\n".join(
            f"Part {i + 1} of {len(partials)}:\n{p}" for i, p in enumerate(partials)
        )
    result = await _invoke_local_ai(
        {"operation": "summarize", "mode": "combine", "text": _clip_lines(combined_input, 9000), "context": context},
        timeout_seconds=MEETING_SUMMARY_TIMEOUT_SECONDS,
    )
    if result.get("status") == "ok" and result.get("summary"):
        return str(result["summary"]).strip(), None
    return "\n\n".join(partials), None


def _filed_note(meeting: dict[str, Any]) -> str:
    """The project note for a newly filed meeting. It names the meeting and doesn't
    quote the on-device summary: that is unreviewed and is shredded with the meeting,
    while project notes are kept."""
    when = (meeting.get("started_at") or "")[:10]
    people = ", ".join(
        p.get("name", "") for p in meeting.get("participants", [])[:6] if isinstance(p, dict)
    )
    bits = [b for b in (when, meeting_drop.meetings_duration(meeting.get("duration_seconds") or 0), people) if b]
    text = f"Meeting filed: {meeting['title']} ({'; '.join(bits)}). Agenda meeting M{meeting['id']}, not yet reviewed."
    return text


async def _summarize_meeting(meeting_id: int, *, note: bool, write_file: Optional[Path] = None,
                             analysis: Optional["meeting_drop.Analysis"] = None) -> None:
    """Background: on-device summary into the row (and summary.md); note tagged projects."""
    conn = db.get_conn()
    meeting = meeting_store.get(conn, meeting_id)
    if meeting is None:
        return
    people = [p.get("name") for p in meeting["participants"] if isinstance(p, dict) and p.get("name")]
    context = meeting["title"] + (" — participants: " + ", ".join(people) if people else "")
    try:
        summary, reason = await _summarize_text(meeting_store.material(meeting), context)
    except Exception as exc:  # the meeting is stored; only the summary is missing
        log.warning("meeting summary failed: %s", exc)
        summary, reason = None, f"summary failed: {exc}"
    meeting_store.set_auto_summary(conn, meeting_id, summary or "", "ok" if summary else (reason or "missing"))
    if write_file is not None and analysis is not None:
        try:
            markdown = meeting_drop.render_summary(analysis, write_file.parent, summary, reason)
            await asyncio.to_thread(write_file.write_text, markdown, "utf-8")
        except OSError as exc:
            log.warning("could not write %s: %s", write_file, exc)
    if note:
        meeting = meeting_store.get(conn, meeting_id)
        if meeting is not None:
            for tag in meeting["projects"]:
                _prepend_project_note(conn, tag["project_id"], _filed_note(meeting))
    _notify_change()


# --- Agenda for iPhone ------------------------------------------------------

class MeetingImport(BaseModel):
    meeting_id: str = Field(..., min_length=1, max_length=100)
    project_stable_id: Optional[str] = None
    revision: int = Field(1, ge=1)
    markdown: str
    transcript: dict[str, Any]
    audio_path: Optional[str] = None
    audio_ext: Optional[str] = None
    # Recorded on this Mac rather than sent from the iPhone. The Mac knows
    # the local project id; the phone only knows the stable id.
    source: Literal["iphone", "mac"] = "iphone"
    project_id: Optional[int] = None


def _meeting_more_projects(conn: Any, transcript: dict[str, Any]) -> list[int]:
    """Local ids of the further projects a device chose for a meeting
    (``moreProjectStableIDs``, after the first), skipping unknown ones."""
    stable_ids = transcript.get("moreProjectStableIDs")
    if not isinstance(stable_ids, list):
        return []
    out: list[int] = []
    for stable in stable_ids[:50]:
        if not isinstance(stable, str):
            continue
        row = conn.execute(
            "SELECT id FROM projects WHERE stable_uuid = ? AND sync_deleted_at IS NULL", (stable,)
        ).fetchone()
        if row is not None:
            out.append(int(row["id"]))
    return out


@app.post("/api/meetings/import")
async def import_meeting(payload: MeetingImport):
    """Store a recorded meeting: one the iPhone sent (through iCloud, via the
    Mac app's inbox) or one recorded and transcribed on this Mac.

    Files go to the meeting's folder; the transcript goes into the database,
    tagged with the project chosen when recording (and Agenda's guesses as
    suggestions). Re-sending an edited meeting updates the same row.
    """
    conn = db.get_conn()
    project = None
    if payload.project_id is not None:
        project = conn.execute(
            "SELECT * FROM projects WHERE id = ? AND sync_deleted_at IS NULL",
            (payload.project_id,),
        ).fetchone()
        if project is not None and not payload.transcript.get("projectStableID"):
            # meeting.json carries the stable id, so a later backfill can
            # find the project again.
            payload.transcript["projectStableID"] = project["stable_uuid"]
            payload.transcript.setdefault("projectName", project["name"])
    elif payload.project_stable_id:
        project = conn.execute(
            "SELECT * FROM projects WHERE stable_uuid = ? AND sync_deleted_at IS NULL",
            (payload.project_stable_id,),
        ).fetchone()
    shredded = meeting_shred.is_shredded_external(conn, payload.meeting_id)
    if shredded is not None:
        # Its raw content was shredded here: never write it again (an old
        # device sending it again, or an iCloud record seen again). The Mac
        # app strips the iCloud copy again.
        meeting_shred.cloud_restrip(conn, payload.meeting_id)
        return {"folder": "", "files": [], "created": False, "skipped": True, "shredded": True,
                "meeting_id": shredded, "project_id": None}
    root = meetings.default_base()
    try:
        result = meetings.file_meeting(
            root,
            meeting_id=payload.meeting_id,
            revision=payload.revision,
            markdown=payload.markdown,
            transcript=payload.transcript,
            audio_path=payload.audio_path,
            audio_ext=payload.audio_ext,
        )
    except ValueError as exc:
        raise HTTPException(status_code=422, detail=str(exc))
    except OSError as exc:
        raise HTTPException(status_code=507, detail=f"could not write meeting files to {root}: {exc}")
    previous_sensitive = result.pop("previous_sensitive", None)
    if result.get("skipped"):
        existing = meeting_store.find_external(conn, payload.meeting_id)
        return {**result, "meeting_id": existing, "project_id": project["id"] if project else None}

    fields = meetings.store_fields(payload.transcript, result["folder"], result["files"])
    # Sending a meeting again from the phone brings back one removed here.
    meeting_store.forget_removal(conn, payload.meeting_id)
    meeting_id = meeting_store.find_external(conn, payload.meeting_id)
    created = meeting_id is None
    if created:
        meeting_id = meeting_store.create(conn, source=payload.source, external_id=payload.meeting_id, **fields)
    else:
        meeting_store.update_content(conn, meeting_id, **fields)
    # Marked or unmarked on the device (iPhone: Sensitive meetings),
    # applied as if done here.
    change = meetings.sensitive_change(previous_sensitive, meetings.device_sensitive(payload.transcript))
    if change is not None:
        meeting_store.set_sensitive(conn, meeting_id, change)
    if meetings.shared_sensitive(payload.transcript):
        meeting_store.set_sensitive(conn, meeting_id, True)
    tag_source = "phone" if payload.source == "iphone" else "recorder"
    if project is not None and created:
        meeting_store.set_tag(conn, meeting_id, int(project["id"]), "tagged", source=tag_source)
    chosen = _meeting_more_projects(conn, payload.transcript)
    if project is not None and not created:
        chosen.insert(0, int(project["id"]))
    if chosen:
        # Projects chosen on the device beyond the first, and on a re-send
        # any project added there since. A tag already set or removed on
        # the Mac stays as it is.
        settled = {
            int(r["project_id"])
            for r in conn.execute(
                "SELECT project_id FROM meeting_projects WHERE meeting_id = ? AND status != 'suggested'",
                (meeting_id,),
            )
        }
        for project_id in dict.fromkeys(chosen):
            if project_id not in settled:
                meeting_store.set_tag(conn, meeting_id, project_id, "tagged", source=tag_source)
    meeting_store.refresh_suggestions(
        conn, meeting_id, auto_tag=created and project is None and not chosen
    )
    if created:
        _spawn_meeting_task(_summarize_meeting(meeting_id, note=True))
    _notify_change()
    return {
        **result,
        "chosen_by": "meetings folder",
        "meeting_id": meeting_id,
        "project_id": project["id"] if project is not None else None,
    }


# --- Files dropped on the board ---------------------------------------------

# Drops in progress: id -> folder, title, date, project hint. A drop lives
# only while its files upload; the meeting row is made when it finishes.
_meeting_drops: dict[str, dict[str, Any]] = {}


class MeetingDropStart(BaseModel):
    names: list[str] = Field(default_factory=list, max_length=500)
    last_modified: Optional[float] = None
    project_id: Optional[int] = None


def _meeting_drop(drop_id: str) -> dict[str, Any]:
    drop = _meeting_drops.get(drop_id)
    if drop is None:
        raise HTTPException(status_code=404, detail="unknown drop")
    return drop


@app.post("/api/meeting-drop", status_code=201)
async def start_meeting_drop(payload: MeetingDropStart):
    """Start filing dropped files; ``project_id`` is the card they landed on."""
    if payload.project_id is not None:
        _project_row(db.get_conn(), payload.project_id)
    root = meetings.default_base()
    title, when = meeting_drop.guess_title_and_date(payload.names, payload.last_modified)
    try:
        folder = meeting_drop.create_folder(root, title, when)
    except OSError as exc:
        raise HTTPException(status_code=507, detail=f"could not create a folder in {root}: {exc}")
    drop_id = uuid.uuid4().hex
    _meeting_drops[drop_id] = {
        "project_id": payload.project_id,
        "folder": folder,
        "title": title,
        "date": when,
    }
    return {"drop_id": drop_id, "folder": str(folder), "title": title}


@app.put("/api/meeting-drop/{drop_id}/files")
async def upload_meeting_drop_file(drop_id: str, request: Request, path: str = Query(...)):
    """Write one dropped file (the raw request body) into the drop folder."""
    drop = _meeting_drop(drop_id)
    try:
        rel = meeting_drop.safe_relative(path)
    except ValueError as exc:
        raise HTTPException(status_code=422, detail=str(exc))
    folder: Path = drop["folder"]
    target = folder.joinpath(*rel.parts)
    partial = target.with_name(target.name + ".part")
    size = 0
    try:
        target.parent.mkdir(parents=True, exist_ok=True)
        if target.exists():
            raise HTTPException(status_code=409, detail="file already uploaded")
        with partial.open("wb") as handle:
            async for chunk in request.stream():
                handle.write(chunk)
                size += len(chunk)
        os.replace(partial, target)
    except OSError as exc:
        partial.unlink(missing_ok=True)
        raise HTTPException(status_code=507, detail=f"could not write {rel}: {exc}")
    return {"path": rel.as_posix(), "size": size}


@app.post("/api/meeting-drop/{drop_id}/finish", status_code=201)
async def finish_meeting_drop(drop_id: str):
    """All files are in: store the meeting, tag it, start the summary.

    Returns the meeting with its tags and ranked suggestions right away; the
    on-device summary, ``summary.md`` and the project notes follow.
    """
    drop = _meeting_drop(drop_id)
    _meeting_drops.pop(drop_id, None)
    folder: Path = drop["folder"]
    files = [p for p in folder.rglob("*") if p.is_file() and not p.name.endswith(".part")]
    if not files:
        try:
            folder.rmdir()
        except OSError:
            pass
        raise HTTPException(status_code=422, detail="no files were uploaded")
    analysis = await asyncio.to_thread(meeting_drop.analyze, folder, drop["title"], drop["date"])
    conn = db.get_conn()
    meeting_id = meeting_store.create(conn, source="files", **meeting_drop.store_fields(analysis, folder))
    if drop["project_id"] is not None:
        meeting_store.set_tag(conn, meeting_id, drop["project_id"], "tagged", source="drop")
    meeting_store.refresh_suggestions(conn, meeting_id, auto_tag=drop["project_id"] is None)
    videos = [
        f.path for f in analysis.files
        if Path(f.path).suffix.lower() in meeting_store.VIDEO_EXTS
    ]
    if videos:
        # The biggest video is the recording; screens are read from it.
        video = max(videos, key=lambda rel: (folder / rel).stat().st_size)
        keep_until = (datetime.now(timezone.utc) + timedelta(days=meeting_store.VIDEO_KEEP_DAYS)).replace(microsecond=0)
        meeting_store.set_video(
            conn, meeting_id, file=video, status="kept", keep_until=keep_until.isoformat(),
            frames_status="pending",
        )
    _spawn_meeting_task(
        _summarize_meeting(
            meeting_id, note=True, write_file=folder / meeting_drop.SUMMARY_FILE, analysis=analysis
        )
    )
    if videos:
        _spawn_meeting_task(_extract_meeting_frames(meeting_id))
    _notify_change()
    return {**meeting_store.get(conn, meeting_id, full=False), "files": len(files)}


# --- Video: screen frames, then the video goes ------------------------------
# To the macOS Trash; deleted for good instead while meeting shredding is on.

MEETING_FRAMES_TIMEOUT_SECONDS = 20 * 60
VIDEO_CHECK_INTERVAL_SECONDS = 24 * 3600


def _trash_dir() -> Path:
    override = os.environ.get("AGENDA_TRASH_DIR")
    return Path(override).expanduser() if override else Path.home() / ".Trash"


def _move_to_trash(path: Path) -> Path:
    """Move a file or folder to the macOS Trash (a free name there)."""
    trash = _trash_dir()
    trash.mkdir(parents=True, exist_ok=True)
    target = trash / path.name
    n = 2
    while target.exists():
        target = trash / (f"{path.stem} {n}{path.suffix}" if path.is_file() else f"{path.name} {n}")
        n += 1
    shutil.move(str(path), str(target))
    return target


def _shredding_on(conn: Any = None) -> bool:
    return meeting_shred.settings(conn or db.get_conn())["enabled"]


async def _extract_meeting_frames(meeting_id: int) -> None:
    """Background: still frames of shared screens from the meeting's video."""
    conn = db.get_conn()
    meeting = meeting_store.get(conn, meeting_id, full=False)
    if meeting is None:
        return
    video = meeting.get("video") or {}
    folder = Path(meeting["folder"] or "")
    path = folder / str(video.get("file") or "")
    if not video.get("file") or not path.is_file():
        meeting_store.set_video(conn, meeting_id, frames_status="error: video not found")
        return
    log.info("meeting M%s: reading screens from %s", meeting_id, path.name)
    result = await _invoke_local_ai(
        {"operation": "keyframes", "path": str(path), "out_dir": str(folder)},
        timeout_seconds=MEETING_FRAMES_TIMEOUT_SECONDS,
    )
    if result.get("status") != "ok":
        reason = str(result.get("reason") or "unknown")
        log.warning("meeting M%s: keyframes failed: %s", meeting_id, reason)
        # Without frames the video is all there is: keep it until the user decides.
        meeting_store.set_video(
            conn, meeting_id, frames_status=f"error: {reason}", status="kept_by_user",
        )
        _notify_change()
        return
    frames = [
        {"time_seconds": float(f.get("time") or 0), "file": f.get("file"), "text": f.get("text") or ""}
        for f in result.get("frames") or []
        if isinstance(f, dict) and f.get("file")
    ]
    meeting_store.set_frames(conn, meeting_id, frames)
    meeting_store.set_video(conn, meeting_id, frames_status="ok", frames=len(frames))
    log.info("meeting M%s: kept %d screen frames", meeting_id, len(frames))
    _notify_change()


def _trash_video(meeting: dict[str, Any], now: datetime, *, for_good: bool = False) -> dict[str, Any]:
    """Move the meeting's video to the Trash, or with ``for_good`` (meeting
    shredding on) delete it; returns the new video state."""
    video = meeting.get("video") or {}
    path = Path(meeting["folder"] or "") / str(video.get("file") or "")
    stamp = now.replace(microsecond=0).isoformat()
    if not video.get("file") or not path.is_file():
        return {"status": "missing", "deleted_at": None} if for_good else {"status": "missing", "trashed_at": None}
    if for_good:
        path.unlink()
        return {"status": "deleted", "deleted_at": stamp}
    _move_to_trash(path)
    return {"status": "trashed", "trashed_at": stamp}


def expire_meeting_videos(now: Optional[datetime] = None) -> int:
    """Videos past their keep-until date go to the Trash (deleted for good
    while meeting shredding is on). Returns how many."""
    now = now or datetime.now(timezone.utc)
    conn = db.get_conn()
    for_good = _shredding_on(conn)
    moved = 0
    for item in meeting_store.videos_due(conn, now):
        meeting = meeting_store.get(conn, item["id"], full=False)
        if meeting is None:
            continue
        try:
            state = _trash_video(meeting, now, for_good=for_good)
        except OSError as exc:
            log.warning("meeting M%s: could not trash video: %s", item["id"], exc)
            continue
        meeting_store.set_video(conn, item["id"], **state)
        moved += state["status"] in ("deleted", "trashed")
    if moved:
        _notify_change()
    return moved


async def _run_video_expiry_loop() -> None:
    while True:
        try:
            await asyncio.to_thread(expire_meeting_videos)
            await asyncio.to_thread(purge_trashed_meetings)
        except Exception:
            log.exception("meeting video check failed")
        await asyncio.sleep(VIDEO_CHECK_INTERVAL_SECONDS)


class MeetingVideoAction(BaseModel):
    action: Literal["keep", "remove"]


@app.post("/api/meetings/{meeting_id}/video")
async def meeting_video(meeting_id: int, payload: MeetingVideoAction):
    """Keep a meeting's video for good, or remove it now (to the Trash;
    deleted for good while meeting shredding is on)."""
    conn = db.get_conn()
    meeting = _meeting_or_404(conn, meeting_id, full=False)
    if not meeting.get("video"):
        raise HTTPException(status_code=404, detail="this meeting has no video")
    if payload.action == "keep":
        meeting_store.set_video(conn, meeting_id, status="kept_by_user", keep_until=None)
    else:
        try:
            state = await asyncio.to_thread(
                _trash_video, meeting, datetime.now(timezone.utc), for_good=_shredding_on(conn)
            )
        except OSError as exc:
            raise HTTPException(status_code=507, detail=f"could not remove the video: {exc}")
        meeting_store.set_video(conn, meeting_id, **state)
    _notify_change()
    return meeting_store.get(conn, meeting_id, full=False)


_MEETING_IMAGE_TYPES = {".jpg": "image/jpeg", ".jpeg": "image/jpeg", ".png": "image/png", ".gif": "image/gif", ".webp": "image/webp"}


@app.get("/api/meetings/{meeting_id}/files")
async def meeting_file(meeting_id: int, path: str = Query(...)):
    """An image from the meeting's folder (screen frames). Nothing else is served."""
    meeting = _meeting_or_404(db.get_conn(), meeting_id, full=False)
    folder = Path(meeting["folder"] or "")
    if not meeting["folder"] or not folder.is_dir():
        raise HTTPException(status_code=404, detail="the meeting's folder is gone")
    try:
        rel = meeting_drop.safe_relative(path)
    except ValueError as exc:
        raise HTTPException(status_code=422, detail=str(exc))
    target = folder.joinpath(*rel.parts).resolve()
    if folder.resolve() not in target.parents:
        raise HTTPException(status_code=422, detail="path outside the meeting folder")
    kind = _MEETING_IMAGE_TYPES.get(target.suffix.lower())
    if kind is None:
        raise HTTPException(status_code=415, detail="only images are served")
    if not target.is_file():
        raise HTTPException(status_code=404, detail="no such file")
    return FileResponse(target, media_type=kind)


# --- Transcript corrections -------------------------------------------------

class MeetingReplacement(BaseModel):
    from_: str = Field(..., alias="from", min_length=1, max_length=200)
    to: str = Field(..., max_length=200)
    whole_word: bool = True
    case_sensitive: bool = False


class MeetingCorrections(BaseModel):
    replacements: list[MeetingReplacement] = Field(..., min_length=1, max_length=200)


@app.post("/api/meetings/{meeting_id}/corrections")
async def correct_meeting(meeting_id: int, payload: MeetingCorrections):
    """Fix mis-transcribed words in the transcript, notes and chat.

    The text as first stored is kept (GET …/original), and each applied fix
    is listed on the meeting as "from → to (n×)".
    """
    conn = db.get_conn()
    _meeting_or_404(conn, meeting_id, full=False)
    results = meeting_store.apply_corrections(
        conn,
        meeting_id,
        [
            {"from": r.from_, "to": r.to, "whole_word": r.whole_word, "case_sensitive": r.case_sensitive}
            for r in payload.replacements
        ],
    )
    meeting = meeting_store.get(conn, meeting_id, full=False)
    if any(r["count"] for r in results) and meeting and meeting["auto_summary"] and not meeting["summary"]:
        # The on-device summary was made from the uncorrected text: redo it.
        _spawn_meeting_task(_summarize_meeting(meeting_id, note=False))
    _notify_change()
    return {"results": results, "meeting": meeting}


@app.get("/api/meeting-glossary")
async def meeting_glossary():
    """Every correction meeting reviews have made (wrong, right, count,
    source meeting). Kept apart from the transcripts, so it survives them."""
    return {"corrections": meeting_store.glossary(db.get_conn())}


@app.get("/api/meetings/{meeting_id}/original")
async def meeting_original(meeting_id: int):
    """The transcript, notes and chat as first stored, before corrections."""
    texts = meeting_store.originals(db.get_conn(), meeting_id)
    if texts is None:
        raise HTTPException(status_code=404, detail="meeting not found")
    return texts


# --- Meetings filed before they were stored in Agenda -----------------------

def backfill_meetings(base: Optional[Path] = None) -> dict[str, int]:
    """Store iPhone meetings that have a folder but no row (idempotent).

    Looks for meeting.json up to three levels under the meetings folder,
    imports missing ones where their files already are, and tags the
    project chosen on the phone. No project notes: those were added when
    the meetings were filed.
    """
    base = base or meetings.default_base()
    conn = db.get_conn()
    counts = {"found": 0, "imported": 0, "skipped": 0, "failed": 0}
    new_ids: list[int] = []
    for folder in meetings.filed_folders(base):
        counts["found"] += 1
        try:
            data = json.loads((folder / meetings.MEETING_FILE).read_text(encoding="utf-8"))
            external = str(data.get("meetingID") or "")
            if (
                not external
                or meeting_store.find_external(conn, external) is not None
                or meeting_store.was_removed(conn, external)
            ):
                counts["skipped"] += 1
                continue
            files = sorted(
                p.relative_to(folder).as_posix() for p in folder.rglob("*")
                if p.is_file() and not p.name.startswith(".")
            )
            fields = meetings.store_fields(data, str(folder), files)
            meeting_id = meeting_store.create(conn, source="iphone", external_id=external, **fields)
            if meetings.shared_sensitive(data) or meetings.device_sensitive(data) is True:
                meeting_store.set_sensitive(conn, meeting_id, True)
            stable = data.get("projectStableID")
            if stable:
                project = conn.execute(
                    "SELECT id FROM projects WHERE stable_uuid = ? AND sync_deleted_at IS NULL", (stable,)
                ).fetchone()
                if project is not None:
                    meeting_store.set_tag(conn, meeting_id, int(project["id"]), "tagged", source="phone")
            meeting_store.refresh_suggestions(conn, meeting_id, auto_tag=False)
            new_ids.append(meeting_id)
            counts["imported"] += 1
        except Exception as exc:  # one bad folder mustn't stop the rest
            log.warning("meeting backfill skipped %s: %s", folder, exc)
            counts["failed"] += 1
    counts["new_ids"] = new_ids  # type: ignore[assignment]
    return counts


async def _backfill_and_summarize() -> dict[str, Any]:
    counts = await asyncio.to_thread(backfill_meetings)
    for meeting_id in counts.get("new_ids", []):
        _spawn_meeting_task(_summarize_meeting(meeting_id, note=False))
    if counts["imported"]:
        _notify_change()
    return counts


@app.post("/api/meetings/backfill")
async def backfill_meetings_endpoint():
    """Store meetings filed on disk before Agenda kept them in its database."""
    counts = await _backfill_and_summarize()
    counts.pop("new_ids", None)
    return counts


# --- Reading and tagging ----------------------------------------------------

# --- Combined recordings ------------------------------------------------------
# A meeting recorded on several devices (joined, or just overlapping) is
# combined on the Mac by its meeting helper: the app asks which groups need
# it, runs the helper, and stores the result here.


@app.get("/api/meeting-combines/pending")
async def pending_meeting_combines():
    """Groups of recordings of one meeting with no up-to-date combined transcript."""
    return {"groups": meeting_store.pending_combines(db.get_conn())}


class MeetingCombineResult(BaseModel):
    stamp: str = Field(..., max_length=100)
    combined: dict[str, Any]
    markdown: str = Field(..., max_length=5_000_000)


@app.put("/api/meeting-combines/{key}")
async def save_meeting_combine(key: str, payload: MeetingCombineResult):
    """Store the combined transcript for a group (``key`` from pending)."""
    if not meeting_store.save_combined(db.get_conn(), key, payload.stamp, payload.combined, payload.markdown):
        raise HTTPException(status_code=409, detail="those recordings are no longer one group")
    _notify_change()
    return {"ok": True}


# A dropped recording with no transcript (a Zoom local recording is audio
# and video, no captions) is transcribed on the Mac like its own recordings:
# the app asks which, runs its meeting helper, and stores the result here.
# Filed with a meeting.json, it then combines with the iPhone's or Mac's
# recording of the same meeting.


@app.get("/api/meeting-transcriptions/pending")
async def pending_meeting_transcriptions():
    """Dropped meetings with audio but no transcript."""
    return {"meetings": meeting_store.pending_transcriptions(db.get_conn())}


class MeetingTranscriptionResult(BaseModel):
    transcript: dict[str, Any]
    markdown: str = Field("", max_length=5_000_000)


@app.put("/api/meeting-transcriptions/{meeting_id}")
async def save_meeting_transcription(meeting_id: int, payload: MeetingTranscriptionResult):
    """Store the Mac's transcript of a dropped recording."""
    conn = db.get_conn()
    meeting = meeting_store.save_transcription(conn, meeting_id, payload.transcript, payload.markdown)
    if meeting is None:
        raise HTTPException(status_code=409, detail="that meeting no longer needs a transcript")
    meeting_store.refresh_suggestions(conn, meeting_id, auto_tag=False)
    # The summary made at drop time had no transcript to read.
    _spawn_meeting_task(_summarize_meeting(meeting_id, note=False))
    _notify_change()
    return meeting


@app.get("/api/meeting-reviews/pending")
async def pending_meeting_reviews(limit: int = 20):
    """Meetings waiting for their post-meeting review, each once (several
    recordings of one meeting are one entry), with the prompt that starts
    the review in an agent."""
    return {"meetings": meeting_store.pending_reviews(db.get_conn(), limit=max(1, min(limit, 100)))}


@app.get("/api/meetings")
async def list_meetings(
    project_id: Optional[int] = None,
    q: Optional[str] = None,
    review_status: Optional[str] = None,
    include_suggested: bool = False,
    limit: int = 50,
):
    """Meetings newest first, without transcripts. Filter by project tag or words."""
    conn = db.get_conn()
    return {
        "meetings": meeting_store.list_meetings(
            conn,
            project_id=project_id,
            query=q,
            review_status=review_status,
            include_suggested=include_suggested,
            limit=limit,
        )
    }


@app.get("/api/meetings/{meeting_id}")
async def get_meeting(meeting_id: int):
    """One meeting with its transcript, notes, chat, files, tags and review,
    the moments bookmarked while recording, plus the combined transcript
    when it was recorded on several devices."""
    conn = db.get_conn()
    meeting = _meeting_or_404(conn, meeting_id)
    meeting["bookmarks"] = meetings.bookmarks(meeting.get("folder"))
    combined = meeting_store.combined_for(conn, meeting_id)
    if combined is not None:
        meeting["combined"] = combined
    return meeting


class MeetingReview(BaseModel):
    title: Optional[str] = Field(None, max_length=200)
    summary: Optional[str] = Field(None, max_length=20000)
    discussed: Optional[list[str]] = None
    decisions: Optional[list[str]] = None
    ideas: Optional[list[str]] = None
    action_items: Optional[list[str]] = None
    open_questions: Optional[list[str]] = None
    review_status: Optional[str] = None


@app.patch("/api/meetings/{meeting_id}")
async def update_meeting(meeting_id: int, payload: MeetingReview):
    """Rename a meeting or record its review (lists given replace stored ones)."""
    conn = db.get_conn()
    _meeting_or_404(conn, meeting_id, full=False)
    if payload.review_status is not None and payload.review_status not in meeting_store.REVIEW_STATUSES:
        raise HTTPException(status_code=422, detail="review_status must be 'new' or 'reviewed'")
    data = payload.model_dump(exclude_unset=True)
    for key in meeting_store.LIST_FIELDS:
        if data.get(key) is not None:
            data[key] = [str(x).strip() for x in data[key] if str(x).strip()][:100]
    meeting_store.record_review(conn, meeting_id, data)
    _notify_change()
    return meeting_store.get(conn, meeting_id, full=False)


@app.delete("/api/meetings/{meeting_id}", status_code=204)
async def delete_meeting(meeting_id: int):
    """Remove a meeting from Agenda. Its files on disk are left as they are."""
    conn = db.get_conn()
    if not meeting_store.delete(conn, meeting_id):
        raise HTTPException(status_code=404, detail="meeting not found")
    _notify_change()


@app.post("/api/meetings/{meeting_id}/trash")
async def trash_meeting(meeting_id: int):
    """Move a meeting to Agenda's trash: hidden everywhere, restorable for
    30 days, then removed and its folder moved to the Trash (deleted for good
    instead while meeting shredding is on)."""
    conn = db.get_conn()
    if not meeting_store.trash(conn, meeting_id):
        raise HTTPException(status_code=404, detail="meeting not found")
    _notify_change()
    return {"ok": True, "keep_days": meeting_store.TRASH_KEEP_DAYS}


@app.post("/api/meetings/{meeting_id}/restore")
async def restore_meeting(meeting_id: int):
    """Take a meeting back out of Agenda's trash."""
    conn = db.get_conn()
    if not meeting_store.restore(conn, meeting_id):
        raise HTTPException(status_code=404, detail="meeting not found")
    _notify_change()
    return {"ok": True}


class MeetingSensitive(BaseModel):
    sensitive: bool


@app.put("/api/meetings/{meeting_id}/sensitive")
async def set_meeting_sensitive(meeting_id: int, payload: MeetingSensitive):
    """Mark a meeting sensitive, or unmark it (docs/sensitive_meetings.md).
    Applies to every recording of the same meeting. Only the mark changes;
    nothing is deleted."""
    conn = db.get_conn()
    _meeting_or_404(conn, meeting_id, full=False)
    meeting_store.set_sensitive(conn, meeting_id, payload.sensitive)
    _notify_change()
    return meeting_store.get(conn, meeting_id, full=False)


@app.get("/api/meeting-trash")
async def meeting_trash():
    """Meetings in Agenda's trash, with when each is removed for good."""
    purge_trashed_meetings()
    return {"meetings": meeting_store.trashed(db.get_conn()), "keep_days": meeting_store.TRASH_KEEP_DAYS}


def purge_trashed_meetings(now: Optional[datetime] = None) -> int:
    """Meetings trashed more than 30 days ago. Returns how many.

    Shredding off: move the folder (only one inside Agenda's meetings
    folder) to the macOS Trash, then remove the meeting from Agenda so it
    isn't imported again (as before shredding existed).

    Shredding on: delete its files for good (not to the Trash) and its
    content and review, through the shredder. A hidden tombstone row stays,
    so neither the folder backfill nor an iPhone sending the meeting again
    brings it back, and its iCloud copy gets stripped."""
    conn = db.get_conn()
    for_good = _shredding_on(conn)
    base = meetings.default_base().resolve()
    removed = 0
    for item in meeting_store.trash_due(conn, now):
        if for_good:
            try:
                meeting_shred.shred(
                    conn, item["id"], reason="trash", forget_review=True, **_shred_paths(),
                    now=now.astimezone(timezone.utc) if now else None,
                )
            except meeting_shred.ShredError as exc:
                log.warning("meeting M%s: could not delete its files: %s", item["id"], exc)
                continue
            removed += 1
            continue
        folder = Path(item["folder"] or "")
        try:
            inside = folder.is_dir() and folder.resolve().is_relative_to(base) and folder.resolve() != base
            if inside:
                _move_to_trash(folder)
        except OSError as exc:
            log.warning("meeting M%s: could not move its folder to the Trash: %s", item["id"], exc)
            continue
        meeting_store.delete(conn, item["id"])
        removed += 1
    if removed:
        _notify_change()
    return removed


# --- Shredding raw meeting content after review ----------------------------
# See meeting_shred.py. Off until the user turns it on (after a preview).

MEETING_SHRED_INTERVAL_SECONDS = 3600


def _shred_paths() -> dict[str, Path]:
    return {
        "meetings_base": meetings.default_base(),
        "recordings_dir": meeting_shred.default_recordings_dir(db.DB_PATH),
    }


def _apply_backup_exclusions(enabled: bool) -> list[str]:
    paths = _shred_paths()
    return meeting_shred.set_time_machine_exclusions(
        meeting_shred.backup_exclusions(paths["meetings_base"], paths["recordings_dir"], db.DB_PATH),
        exclude=enabled,
    )


def shred_due_meetings(now: Optional[datetime] = None) -> list[int]:
    conn = db.get_conn()
    done = meeting_shred.run_due(conn, now=now, log=log, **_shred_paths())
    if done:
        log.info("shredded the raw content of %d meeting(s): %s", len(done), done)
        _notify_change()
    return done


async def _run_meeting_shred_loop() -> None:
    while True:
        try:
            # Every pass while shredding is on: Time Machine's sticky
            # exclusion belongs to the file, and SQLite recreates the -wal
            # (and the app new folders), so they are applied again.
            if meeting_shred.settings(db.get_conn())["enabled"]:
                await asyncio.to_thread(_apply_backup_exclusions, True)
        except Exception:
            log.exception("meeting backup exclusions failed")
        try:
            await asyncio.to_thread(shred_due_meetings)
        except Exception:
            log.exception("meeting shred check failed")
        await asyncio.sleep(MEETING_SHRED_INTERVAL_SECONDS)


class MeetingShredSettings(BaseModel):
    enabled: Optional[bool] = None
    days_after_review: Optional[int] = Field(None, ge=0, le=meeting_shred.MAX_DAYS)


@app.get("/api/meeting-shred/settings")
async def meeting_shred_settings():
    """Whether raw meeting content is shredded, and after how many days."""
    return {
        **meeting_shred.settings(db.get_conn()),
        "unreviewed_min_days": meeting_shred.UNREVIEWED_MIN_DAYS,
        "grace_hours": meeting_shred.ARMING_GRACE_HOURS,
    }


@app.patch("/api/meeting-shred/settings")
async def update_meeting_shred_settings(payload: MeetingShredSettings):
    """Change shredding. Turning it on, or shortening the days, starts a
    grace period (nothing goes for ARMING_GRACE_HOURS)."""
    conn = db.get_conn()
    before = meeting_shred.settings(conn)["enabled"]
    try:
        out = meeting_shred.update_settings(conn, payload.model_dump(exclude_unset=True))
    except ValueError as exc:
        raise HTTPException(status_code=422, detail=str(exc))
    if out["enabled"] != before:
        await asyncio.to_thread(_apply_backup_exclusions, out["enabled"])
    _notify_change()
    return {**out, "unreviewed_min_days": meeting_shred.UNREVIEWED_MIN_DAYS,
            "grace_hours": meeting_shred.ARMING_GRACE_HOURS}


@app.get("/api/meeting-shred/preview")
async def meeting_shred_preview(enabled: Optional[bool] = None, days_after_review: Optional[int] = None):
    """The dry run: every meeting with the date its raw content would be
    shredded under the current settings, or under the ones given (nothing
    is changed)."""
    conn = db.get_conn()
    current = meeting_shred.settings(conn)
    try:
        policy = meeting_shred.proposed(current, {"enabled": enabled, "days_after_review": days_after_review})
    except ValueError as exc:
        raise HTTPException(status_code=422, detail=str(exc))
    items = [i for i in meeting_shred.plan(conn, policy=policy) if not (i["trashed"] and i["status"] == "shredded")]
    return {"settings": policy, "meetings": items}


class MeetingShredNow(BaseModel):
    confirm: bool = False


@app.post("/api/meetings/{meeting_id}/shred")
async def shred_meeting_now(meeting_id: int, payload: MeetingShredNow):
    """Shred one meeting's raw content now (asks for confirm: true)."""
    conn = db.get_conn()
    _meeting_or_404(conn, meeting_id, full=False)
    if not payload.confirm:
        raise HTTPException(status_code=422, detail="shredding can't be undone: send confirm: true")
    try:
        await asyncio.to_thread(meeting_shred.shred, conn, meeting_id, reason="manual", **_shred_paths())
    except meeting_shred.ShredError as exc:
        raise HTTPException(status_code=507, detail=str(exc))
    _notify_change()
    return meeting_store.get(conn, meeting_id, full=False)


@app.get("/api/meeting-shred/cloud-pending")
async def meeting_shred_cloud_pending():
    """Shredded iPhone meetings whose iCloud copy still has to be stripped
    (the Mac app's meeting inbox does it)."""
    return {"meetings": meeting_shred.cloud_pending(db.get_conn())}


class MeetingCloudStripped(BaseModel):
    record_meeting_ids: list[str] = Field(..., max_length=500)


@app.post("/api/meeting-shred/cloud-done")
async def meeting_shred_cloud_done(payload: MeetingCloudStripped):
    return {"updated": meeting_shred.cloud_done(db.get_conn(), payload.record_meeting_ids)}


# --- Crypto-shredding trial (meeting_crypto_trial.py) -------------------------
# Shadow copies of raw meeting content under per-meeting keys, which the
# native apps hold; plaintext stays authoritative. These endpoints are the
# Mac app's shadow worker's: a work list, the plaintext of database
# members to seal, and results to file. The summary is for people and agents.


class MeetingTrialSwitch(BaseModel):
    enabled: bool


@app.get("/api/meeting-shred/trial")
async def meeting_shred_trial():
    """The trial's settings and summary: devices, meetings covered, checks,
    would-be losses, coverage gaps, open problems."""
    return meeting_crypto_trial.summary(db.get_conn())


@app.patch("/api/meeting-shred/trial")
async def update_meeting_shred_trial(payload: MeetingTrialSwitch):
    """Switch the trial on (starts the clock; existing meetings get shadows)
    or off (every shadow and key is destroyed on the next pass)."""
    conn = db.get_conn()
    meeting_crypto_trial.set_enabled(conn, payload.enabled)
    return meeting_crypto_trial.summary(conn)


@app.get("/api/meeting-shred/trial/work")
async def meeting_shred_trial_work(
    device: str = Query(..., min_length=1, max_length=80),
    platform: str = Query("mac", pattern="^(mac|iphone)$"),
):
    conn = db.get_conn()
    return await asyncio.to_thread(
        meeting_crypto_trial.work, conn, device=device, platform=platform, **_shred_paths()
    )


@app.get("/api/meeting-shred/trial/member")
async def meeting_shred_trial_member(meeting_id: int, name: str = Query(..., max_length=400)):
    """The plaintext of one database member (a raw field or a combined
    transcript) of a live meeting, for the worker to seal."""
    conn = db.get_conn()
    data = meeting_crypto_trial.member_bytes(conn, meeting_id, name)
    if data is None:
        raise HTTPException(status_code=404, detail="no such member")
    return Response(content=data, media_type="application/octet-stream",
                    headers={"Cache-Control": "no-store"})


class MeetingTrialReport(BaseModel):
    event: Literal["capability", "sealed", "seal_failed", "check", "final", "destroyed", "import_check"]
    device: str = Field(..., min_length=1, max_length=80)
    platform: Literal["mac", "iphone"] = "mac"
    meeting_id: Optional[int] = None
    external_id: Optional[str] = Field(None, max_length=128)
    key_name: Optional[str] = Field(None, max_length=128)
    phase: Optional[str] = Field(None, max_length=20)
    result: Optional[str] = Field(None, max_length=40)
    digest: Optional[str] = Field(None, max_length=128)
    capability: Optional[str] = Field(None, max_length=40)
    detail: Optional[str] = Field(None, max_length=500)
    reason: Optional[str] = Field(None, max_length=80)
    sent_at: Optional[str] = Field(None, max_length=40)
    key_created: Optional[bool] = None


class MeetingTrialReports(BaseModel):
    reports: list[MeetingTrialReport] = Field(..., max_length=500)


@app.post("/api/meeting-shred/trial/report")
async def meeting_shred_trial_report(payload: MeetingTrialReports):
    conn = db.get_conn()
    return {"filed": [meeting_crypto_trial.report(conn, r.model_dump()) for r in payload.reports]}


class MeetingTag(BaseModel):
    status: str = "tagged"


@app.put("/api/meetings/{meeting_id}/projects/{project_id}")
async def tag_meeting(meeting_id: int, project_id: int, payload: MeetingTag):
    """Tag a meeting with a project (status 'tagged'), or dismiss a suggestion."""
    conn = db.get_conn()
    _meeting_or_404(conn, meeting_id, full=False)
    _project_row(conn, project_id)
    if payload.status not in ("tagged", "dismissed"):
        raise HTTPException(status_code=422, detail="status must be 'tagged' or 'dismissed'")
    meeting_store.set_tag(conn, meeting_id, project_id, payload.status, source="user")
    _notify_change()
    return meeting_store.get(conn, meeting_id, full=False)


@app.delete("/api/meetings/{meeting_id}/projects/{project_id}")
async def untag_meeting(meeting_id: int, project_id: int):
    """Remove a project tag; it won't be suggested for this meeting again."""
    conn = db.get_conn()
    _meeting_or_404(conn, meeting_id, full=False)
    meeting_store.set_tag(conn, meeting_id, project_id, "dismissed", source="user")
    _notify_change()
    return meeting_store.get(conn, meeting_id, full=False)


@app.post("/api/meetings/{meeting_id}/suggestions")
async def refresh_meeting_suggestions(meeting_id: int):
    """Recompute the ranked project guesses for a meeting."""
    conn = db.get_conn()
    _meeting_or_404(conn, meeting_id, full=False)
    meeting_store.refresh_suggestions(conn, meeting_id)
    _notify_change()
    return meeting_store.get(conn, meeting_id, full=False)


@app.post("/api/meetings/{meeting_id}/reveal", status_code=204)
async def reveal_meeting(meeting_id: int):
    """Show the meeting's folder in Finder."""
    meeting = _meeting_or_404(db.get_conn(), meeting_id, full=False)
    folder = Path(meeting["folder"] or "")
    if not meeting["folder"] or not folder.is_dir():
        raise HTTPException(status_code=404, detail="the meeting's folder is gone")
    if sys.platform != "darwin":
        raise HTTPException(status_code=501, detail="only on macOS")
    await asyncio.to_thread(subprocess.run, ["open", str(folder)], check=False)


# ---------------------------------------------------------------------------
# Start with agent (Labs switch start_with_agent; agent_start.py)
# ---------------------------------------------------------------------------

class AgentStart(BaseModel):
    mode: str = Field("plan", pattern="^(plan|go)$")
    folder: Optional[str] = Field(None, max_length=4096)
    instructions: str = Field("", max_length=agent_start.MAX_INSTRUCTIONS)


class AgentStartOpen(AgentStart):
    agent: str = Field(..., max_length=40)
    step: str = Field("chat", pattern="^(folder|chat)$")


def _agent_start_conn():
    conn = db.get_conn()
    if features.effective_value(conn, "start_with_agent") is not True:
        raise HTTPException(404, "Start with Claude or Codex is off. Turn it on in Settings, under Labs.")
    return conn


def _agent_start_context(todo_id: int) -> tuple[dict[str, Any], dict[str, Any]]:
    conn = _agent_start_conn()
    todo = conn.execute("SELECT * FROM todos WHERE id = ?", (todo_id,)).fetchone()
    if todo is None:
        raise HTTPException(404, "todo not found")
    project = conn.execute("SELECT * FROM projects WHERE id = ?", (todo["project_id"],)).fetchone()
    return _todo_to_dict(todo), _project_to_dict(project)


def _agent_start_prompt(todo_id: int, payload: AgentStart) -> tuple[str, Optional[str]]:
    todo, project = _agent_start_context(todo_id)
    folder = None
    if (payload.folder or "").strip():
        found = agent_start.resolve_folder(payload.folder)
        if found is None:
            raise HTTPException(400, "That folder doesn't exist on this Mac. Use a full path, such as ~/Projects/example.")
        if len(str(found)) > agent_start.MAX_FOLDER:
            raise HTTPException(400, f"That folder's path is longer than {agent_start.MAX_FOLDER} characters. "
                                     "Choose a folder with a shorter path.")
        folder = str(found)
    prompt = agent_start.build_prompt(
        todo, project, folder=folder, mode=payload.mode, instructions=payload.instructions,
        api=f"http://127.0.0.1:{os.environ.get('AGENDA_PORT', '8552')}")
    return prompt, folder


@app.get("/api/agent-start/agents")
async def agent_start_agents():
    """The agents installed on this Mac: one button each on every todo."""
    _agent_start_conn()
    agents = await asyncio.to_thread(agent_start.installed_agents)
    return {"agents": [{"key": a.key, "label": a.label, "two_steps": a.two_steps} for a in agents]}


@app.get("/api/agent-start/icons/{key}")
async def agent_start_icon(key: str):
    _agent_start_conn()
    agent = agent_start.get_agent(key)
    png = await asyncio.to_thread(agent_start.icon, agent) if agent else None
    if png is None:
        raise HTTPException(404, "no icon")
    return Response(png, media_type="image/png", headers={"Cache-Control": "max-age=3600"})


@app.get("/api/todos/{todo_id}/agent-start")
async def agent_start_choices(todo_id: int):
    """What the Start with agent panel offers: the todo's folders and warnings."""
    todo, project = _agent_start_context(todo_id)
    folders = await asyncio.to_thread(agent_start.folder_choices, todo, project)
    own = await asyncio.to_thread(agent_start.folder_choices, todo, {})
    return {
        "folders": folders,
        "todo_folder": own[0] if own else None,
        "project_id": project["id"],
        "running": todo["running"],
        "owner": todo["owner"],
        "has_details": bool(todo["notes"] or todo["brief"]),
    }


@app.post("/api/todos/{todo_id}/agent-start/prompt")
async def agent_start_prompt(todo_id: int, payload: AgentStart):
    """The exact prompt Start would fill in. Opens nothing."""
    prompt, folder = _agent_start_prompt(todo_id, payload)
    return {"prompt": prompt, "folder": folder}


@app.post("/api/todos/{todo_id}/agent-start")
async def start_agent(todo_id: int, payload: AgentStartOpen):
    """Open the agent's app with the folder and prompt filled in. The user sends it."""
    prompt, folder = _agent_start_prompt(todo_id, payload)
    agent = agent_start.get_agent(payload.agent)
    if agent is None:
        raise HTTPException(400, "unknown agent")
    if sys.platform != "darwin":
        raise HTTPException(501, "only on macOS")
    command = agent_start.open_commands(agent, prompt, folder).get(payload.step)
    if command is None:
        raise HTTPException(400, "this agent has no separate folder step")
    done = await asyncio.to_thread(subprocess.run, command, capture_output=True, text=True, check=False)
    if done.returncode != 0:
        raise HTTPException(502, f"macOS couldn't open {agent.label}. Copy the prompt instead.")
    return {"opened": payload.step, "agent": agent.key}


# Suggested instructions (Labs switch suggest_instructions; suggest.py)

class AgentStartSuggest(BaseModel):
    model: str = Field("", max_length=200)
    folder: Optional[str] = Field(None, max_length=4096)
    typed: str = Field("", max_length=suggest.MAX_TYPED)


def _require_suggestions() -> None:
    if features.effective_value(db.get_conn(), "suggest_instructions") is not True:
        raise HTTPException(404, "Suggest instructions is off. Turn it on in Settings, under Labs.")


@app.get("/api/suggest/models")
async def suggest_models():
    """Models installed in Ollama that run on this Mac, and the one used by default."""
    _require_suggestions()
    installed = await asyncio.to_thread(suggest.models)
    return {"models": installed, "default": suggest.default_model(installed)}


@app.post("/api/todos/{todo_id}/agent-start/suggest")
async def agent_start_suggest(todo_id: int, payload: AgentStartSuggest):
    """One draft instruction from a local model. Empty when there's none to offer."""
    _require_suggestions()
    todo, project = _agent_start_context(todo_id)
    installed = await asyncio.to_thread(suggest.models)
    model = payload.model if payload.model in installed else suggest.default_model(installed)
    if model is None:
        return {"text": ""}
    def titles(where: str, *values: Any) -> list[str]:
        return [row["text"] for row in db.get_conn().execute(
            f"SELECT text FROM todos WHERE project_id = ? AND {where} LIMIT 8", (project["id"], *values))]
    parent = todo["parent_id"] or 0
    around = {
        "parent": titles("id = ?", parent),
        "steps": titles("parent_id = ? AND completed = 0 ORDER BY display_order, id", todo_id),
        "nearby": titles("id NOT IN (?, ?) AND COALESCE(parent_id, 0) != ? AND completed = 0 "
                         "ORDER BY display_order, id", todo_id, parent, todo_id),
        "done": titles("completed = 1 ORDER BY completed_at DESC"),
    }
    try:
        text = await asyncio.to_thread(
            suggest.suggest, model, todo, project, around, agent_start.resolve_folder(payload.folder), payload.typed)
    except suggest.Unavailable:
        text = ""
    return {"text": text}


# ---------------------------------------------------------------------------
# Local AI capabilities and Native Insights
# ---------------------------------------------------------------------------

@app.get("/api/capabilities")
async def capabilities():
    """Report Apple-local and deterministic capabilities."""
    title_provider = (
        "apple-foundation-models"
        if _local_ai_availability.get("status") == "available"
        else "deterministic"
    )
    return {
        "llm_titles": _title_provider_configured(),
        "title_provider": title_provider,
        "local_ai_titles": _local_ai_availability,
        "native_insights": {
            "status": _local_ai_availability.get("status", "unavailable"),
            "provider": _local_ai_availability.get(
                "provider", "deterministic"
            ),
            "fallback": "deterministic",
        },
    }


class InsightRefreshRequest(BaseModel):
    mode: str

    @field_validator("mode")
    @classmethod
    def _check_mode(cls, value):
        if value not in native_insights.MODES:
            raise ValueError(f"mode must be one of {native_insights.MODES}")
        return value


class InsightStateRequest(BaseModel):
    action: str
    hours: int = Field(default=24, ge=1, le=720)

    @field_validator("action")
    @classmethod
    def _check_action(cls, value):
        if value not in {"dismiss", "snooze", "clear"}:
            raise ValueError("action must be dismiss, snooze, or clear")
        return value


def _cached_insights(mode: str, source_hash: str) -> tuple[list[dict], str] | None:
    row = db.get_conn().execute(
        "SELECT * FROM insight_cache WHERE mode = ?",
        (mode,),
    ).fetchone()
    if not row or row["source_hash"] != source_hash:
        return None
    try:
        items = json.loads(row["insights_json"])
        if not isinstance(items, list):
            return None
        now = datetime.now(timezone.utc)
        for item in items:
            expires_at = datetime.fromisoformat(
                str(item["expires_at"]).replace("Z", "+00:00")
            )
            if expires_at <= now:
                return None
    except (KeyError, TypeError, ValueError, json.JSONDecodeError):
        return None
    return items, row["provider"]


def _visible_insights(items: list[dict]) -> list[dict]:
    if not items:
        return []
    conn = db.get_conn()
    placeholders = ",".join("?" for _ in items)
    rows = conn.execute(
        f"SELECT * FROM insight_states WHERE insight_id IN ({placeholders})",
        [item["id"] for item in items],
    ).fetchall()
    states = {row["insight_id"]: dict(row) for row in rows}
    now = datetime.now(timezone.utc)
    visible = []
    for item in items:
        state = states.get(item["id"])
        if state and state.get("dismissed_at"):
            continue
        if state and state.get("snoozed_until"):
            try:
                until = datetime.fromisoformat(
                    state["snoozed_until"].replace("Z", "+00:00")
                )
                if until > now:
                    continue
            except ValueError:
                pass
        visible.append(item)
    return visible


def _insight_response(
    mode: str,
    context: dict,
    items: list[dict],
    provider: str,
    *,
    needs_refresh: bool,
) -> dict:
    return {
        "mode": mode,
        "insights": _visible_insights(items),
        "provider": provider,
        "needs_refresh": needs_refresh,
        "source_hash": context["source_hash"],
        "candidate_count": len(context["candidates"]),
    }


@app.get("/api/insights")
async def get_native_insights(
    mode: str = Query(default="plan_today"),
):
    if mode not in native_insights.MODES:
        raise HTTPException(status_code=422, detail="Unknown insight mode")
    context = native_insights.build_context(mode, db.get_conn())
    cached = _cached_insights(mode, context["source_hash"])
    if cached:
        items, provider = cached
        return _insight_response(
            mode, context, items, provider, needs_refresh=False
        )
    items = native_insights.materialize_insights(
        context,
        None,
        provider="deterministic",
    )
    return _insight_response(
        mode, context, items, "deterministic", needs_refresh=True
    )


@app.post("/api/insights/refresh")
async def refresh_native_insights(payload: InsightRefreshRequest):
    context = native_insights.build_context(payload.mode, db.get_conn())
    provider = "deterministic"
    items: list[dict]
    if (
        context["candidates"]
        and _local_ai_availability.get("status") == "available"
    ):
        model_context = {
            "mode": context["mode"],
            "generated_for": context["generated_for"],
            "candidates": context["candidates"],
        }
        result = await _invoke_local_ai(
            {
                "operation": "insights",
                "mode": payload.mode,
                "context": json.dumps(
                    model_context,
                    separators=(",", ":"),
                ),
            }
        )
        if result.get("status") == "ok":
            try:
                drafts = result.get("insights")
                if not isinstance(drafts, list):
                    raise ValueError("local helper omitted insight drafts")
                items = native_insights.materialize_insights(
                    context,
                    drafts,
                    provider="apple-foundation-models",
                )
                provider = "apple-foundation-models"
            except ValueError as exc:
                log.warning("local insight output rejected: %s", exc)
                items = native_insights.materialize_insights(
                    context, None, provider="deterministic"
                )
        else:
            log.warning(
                "local insight generation unavailable: %s",
                result.get("reason") or result.get("status"),
            )
            items = native_insights.materialize_insights(
                context, None, provider="deterministic"
            )
    else:
        items = native_insights.materialize_insights(
            context, None, provider="deterministic"
        )

    now = _now()
    db.get_conn().execute(
        """INSERT INTO insight_cache
           (mode, source_hash, provider, insights_json, generated_at)
           VALUES (?, ?, ?, ?, ?)
           ON CONFLICT(mode) DO UPDATE SET
             source_hash=excluded.source_hash,
             provider=excluded.provider,
             insights_json=excluded.insights_json,
             generated_at=excluded.generated_at""",
        (
            payload.mode,
            context["source_hash"],
            provider,
            json.dumps(items),
            now,
        ),
    )
    _notify_change()
    return _insight_response(
        payload.mode, context, items, provider, needs_refresh=False
    )


@app.patch("/api/insights/{insight_id}")
async def update_native_insight_state(
    insight_id: str,
    payload: InsightStateRequest,
):
    now = datetime.now(timezone.utc).replace(microsecond=0)
    if payload.action == "clear":
        db.get_conn().execute(
            "DELETE FROM insight_states WHERE insight_id = ?",
            (insight_id,),
        )
    else:
        dismissed_at = now.isoformat() if payload.action == "dismiss" else None
        snoozed_until = (
            (now + timedelta(hours=payload.hours)).isoformat()
            if payload.action == "snooze"
            else None
        )
        db.get_conn().execute(
            """INSERT INTO insight_states
               (insight_id, dismissed_at, snoozed_until, updated_at)
               VALUES (?, ?, ?, ?)
               ON CONFLICT(insight_id) DO UPDATE SET
                 dismissed_at=excluded.dismissed_at,
                 snoozed_until=excluded.snoozed_until,
                 updated_at=excluded.updated_at""",
            (insight_id, dismissed_at, snoozed_until, now.isoformat()),
        )
    _notify_change()
    return {"ok": True, "insight_id": insight_id, "action": payload.action}
