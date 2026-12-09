"""Agents' running flags clear themselves once the agent has gone quiet."""

import json
import sqlite3
import unittest
from datetime import datetime, timezone

import db

NOW = datetime(2026, 12, 9, 22, 0, tzinfo=timezone.utc)
OLD = "2026-12-08T08:00:00+00:00"     # 38 h before NOW
RECENT = "2026-12-09T20:00:00+00:00"  # 2 h before NOW


def _conn():
    conn = sqlite3.connect(":memory:", isolation_level=None)
    conn.row_factory = sqlite3.Row
    conn.executescript(db.SCHEMA_SQL)
    db._migrate_add_todo_flagged(conn)
    db._migrate_add_todo_process_statuses(conn)
    db._migrate_add_sync_identity(conn)
    db._migrate_add_sync_tombstones(conn)
    db._migrate_add_usage_tables(conn)
    db._migrate_add_todo_touched(conn)
    conn.execute(
        "INSERT INTO projects (name, category, created_at, updated_at) "
        "VALUES ('P', 'side_project', ?, ?)", (OLD, OLD))
    return conn


def _todo(conn, updated_at=OLD, running=True, notes=None, completed=False):
    cur = conn.execute(
        "INSERT INTO todos (project_id, text, running, completed, notes, "
        "created_at, updated_at) VALUES (1, 'T', ?, ?, ?, ?, ?)",
        (int(running), int(completed), json.dumps(notes or []), OLD, updated_at))
    tid = cur.lastrowid
    # Pretend the running spell started long ago, as for a real agent.
    conn.execute("UPDATE todos SET active_since = ?, updated_at = ? WHERE id = ?",
                 (OLD, updated_at, tid))
    return tid


def _mark(conn, tid, session, event_ts):
    conn.execute(
        "INSERT INTO usage_markers (source, session_id, ts, todo_id, kind) "
        "VALUES ('claude', ?, '2026-12-08T08:00:00.000Z', ?, 'running')",
        (session, tid))
    conn.execute(
        "INSERT INTO usage_events (source, event_key, machine_id, ts, session_id, "
        "provider, model, ingested_at) VALUES ('claude', ?, 'm', ?, ?, 'anthropic', 'x', ?)",
        (f"{session}-{event_ts}", event_ts, session, event_ts))


class StaleRunningTests(unittest.TestCase):
    def setUp(self):
        self.conn = _conn()

    def row(self, tid):
        return self.conn.execute("SELECT * FROM todos WHERE id = ?", (tid,)).fetchone()

    def test_quiet_todo_is_cleared_noted_and_touched(self):
        tid = _todo(self.conn)
        self.assertEqual(db.clear_stale_running(self.conn, now=NOW), [tid])
        row = self.row(tid)
        self.assertEqual(row["running"], 0)
        self.assertIsNotNone(row["touched_at"])
        note = json.loads(row["notes"])[0]
        self.assertIn("cleared running", note["text"])

    def test_recent_edit_or_note_keeps_running(self):
        edited = _todo(self.conn, updated_at=RECENT)
        noted = _todo(self.conn, notes=[{"ts": RECENT, "author": "agent", "text": "x"}])
        self.assertEqual(db.clear_stale_running(self.conn, now=NOW), [])
        self.assertEqual(self.row(edited)["running"], 1)
        self.assertEqual(self.row(noted)["running"], 1)

    def test_busy_session_keeps_running(self):
        busy = _todo(self.conn)
        quiet = _todo(self.conn)
        _mark(self.conn, busy, "s-busy", "2026-12-09T21:30:00.000Z")
        _mark(self.conn, quiet, "s-quiet", "2026-12-08T09:00:00.000Z")
        self.assertEqual(db.clear_stale_running(self.conn, now=NOW), [quiet])
        self.assertEqual(self.row(busy)["running"], 1)

    def test_leaves_completed_and_idle_todos_alone(self):
        _todo(self.conn, running=False)
        _todo(self.conn, completed=True)
        self.assertEqual(db.clear_stale_running(self.conn, now=NOW), [])


if __name__ == "__main__":
    unittest.main()
