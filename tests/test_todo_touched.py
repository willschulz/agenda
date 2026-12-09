"""Todos that were worked on and left unfinished ("touched")."""

import sqlite3
import unittest
from datetime import datetime, timedelta, timezone

import db
import main


NOW = "2026-12-09T20:00:00+00:00"


def _conn(with_usage=False):
    conn = sqlite3.connect(":memory:", isolation_level=None)
    conn.row_factory = sqlite3.Row
    conn.executescript(db.SCHEMA_SQL)
    db._migrate_add_todo_flagged(conn)
    db._migrate_add_todo_process_statuses(conn)
    if with_usage:
        db._migrate_add_usage_tables(conn)
    return conn


def _add_todo(conn, text="T", **flags):
    cols = ["project_id", "text", "created_at", "updated_at"] + list(flags)
    vals = [1, text, NOW, NOW] + [int(v) for v in flags.values()]
    cur = conn.execute(
        f"INSERT INTO todos ({', '.join(cols)}) VALUES ({', '.join('?' * len(cols))})",
        vals,
    )
    return cur.lastrowid


def _row(conn, tid):
    return dict(conn.execute("SELECT * FROM todos WHERE id = ?", (tid,)).fetchone())


def _ago(seconds):
    t = datetime.now(timezone.utc).replace(microsecond=0) - timedelta(seconds=seconds)
    return t.isoformat()


class TouchedTriggerTests(unittest.TestCase):
    def setUp(self):
        self.conn = _conn()
        self.conn.execute(
            "INSERT INTO projects (name, category, created_at, updated_at) "
            "VALUES ('P', 'side_project', ?, ?)", (NOW, NOW))
        db._migrate_add_todo_touched(self.conn)
        db._migrate_add_todo_touched(self.conn)  # idempotent

    def test_starting_work_records_active_since(self):
        tid = _add_todo(self.conn)
        self.assertIsNone(_row(self.conn, tid)["active_since"])
        self.conn.execute("UPDATE todos SET in_progress = 1 WHERE id = ?", (tid,))
        self.assertIsNotNone(_row(self.conn, tid)["active_since"])

    def test_created_running_records_active_since(self):
        tid = _add_todo(self.conn, running=True)
        self.assertIsNotNone(_row(self.conn, tid)["active_since"])

    def test_mis_tap_does_not_touch(self):
        tid = _add_todo(self.conn)
        self.conn.execute("UPDATE todos SET in_progress = 1 WHERE id = ?", (tid,))
        self.conn.execute("UPDATE todos SET in_progress = 0 WHERE id = ?", (tid,))
        row = _row(self.conn, tid)
        self.assertIsNone(row["touched_at"])
        self.assertIsNone(row["active_since"])
        self.assertFalse(db.todo_is_touched(row))

    def test_spell_of_twenty_seconds_touches(self):
        tid = _add_todo(self.conn)
        self.conn.execute("UPDATE todos SET running = 1 WHERE id = ?", (tid,))
        self.conn.execute(
            "UPDATE todos SET active_since = ? WHERE id = ?", (_ago(25), tid))
        self.conn.execute("UPDATE todos SET running = 0 WHERE id = ?", (tid,))
        row = _row(self.conn, tid)
        self.assertIsNotNone(row["touched_at"])
        self.assertIsNone(row["active_since"])
        self.assertTrue(db.todo_is_touched(row))

    def test_switching_running_to_in_progress_keeps_the_clock(self):
        tid = _add_todo(self.conn, running=True)
        started = _ago(60)
        self.conn.execute(
            "UPDATE todos SET active_since = ? WHERE id = ?", (started, tid))
        self.conn.execute(
            "UPDATE todos SET running = 0, in_progress = 1 WHERE id = ?", (tid,))
        row = _row(self.conn, tid)
        self.assertEqual(row["active_since"], started)
        self.assertIsNone(row["touched_at"])
        self.assertTrue(db.todo_is_touched(row))

    def test_touched_survives_reopen_and_short_spells(self):
        tid = _add_todo(self.conn)
        self.conn.execute(
            "UPDATE todos SET touched_at = ? WHERE id = ?", (NOW, tid))
        self.conn.execute("UPDATE todos SET in_progress = 1 WHERE id = ?", (tid,))
        self.conn.execute("UPDATE todos SET in_progress = 0 WHERE id = ?", (tid,))
        self.assertEqual(_row(self.conn, tid)["touched_at"], NOW)

    def test_touch_does_not_bump_sync_revision(self):
        conn = sqlite3.connect(":memory:", isolation_level=None)
        conn.row_factory = sqlite3.Row
        conn.executescript(db.SCHEMA_SQL)
        for step in (
            db._migrate_add_sync_identity,
            db._migrate_add_sync_tombstones,
            db._migrate_add_sync_structure_revision,
            db._migrate_add_sync_recovery,
            db._migrate_add_project_northstars,
            db._migrate_add_todo_flagged,
            db._migrate_add_todo_process_statuses,
            db._migrate_add_todo_deadline,
            db._migrate_add_todo_effort,
            db._migrate_add_sync_revision_triggers,
            db._migrate_add_todo_owner,
            db._migrate_add_todo_touched,
        ):
            step(conn)
        conn.execute(
            "INSERT INTO projects (name, category, created_at, updated_at, stable_uuid) "
            "VALUES ('P', 'side_project', ?, ?, 'p-1')", (NOW, NOW))
        conn.execute(
            "INSERT INTO todos (project_id, text, created_at, updated_at, stable_uuid) "
            "VALUES (1, 'T', ?, ?, 't-1')", (NOW, NOW))
        conn.execute("UPDATE todos SET running = 1 WHERE id = 1")
        conn.execute("UPDATE todos SET active_since = ? WHERE id = 1", (_ago(30),))
        conn.execute("UPDATE todos SET running = 0 WHERE id = 1")
        row = _row(conn, 1)
        self.assertIsNotNone(row["touched_at"])
        # running is Mac-local and touched/active_since aren't sync fields,
        # so none of this changes the synced record's revision.
        self.assertEqual(row["sync_revision"], 0)


class TouchedHelperTests(unittest.TestCase):
    def test_active_todo_counts_after_twenty_seconds(self):
        now = datetime(2026, 12, 9, 20, 0, 30, tzinfo=timezone.utc)
        base = {"running": True, "active_since": NOW, "touched_at": None}
        self.assertTrue(db.todo_is_touched(base, now=now))
        self.assertFalse(db.todo_is_touched(
            base, now=now - timedelta(seconds=15)))
        self.assertFalse(db.todo_is_touched(
            {**base, "running": False}, now=now))

    def test_api_dict_carries_touched(self):
        conn = _conn()
        conn.execute(
            "INSERT INTO projects (name, category, created_at, updated_at) "
            "VALUES ('P', 'side_project', ?, ?)", (NOW, NOW))
        db._migrate_add_todo_touched(conn)
        tid = _add_todo(conn)
        conn.execute("UPDATE todos SET touched_at = ? WHERE id = ?", (NOW, tid))
        row = conn.execute("SELECT * FROM todos WHERE id = ?", (tid,)).fetchone()
        self.assertTrue(main._todo_to_dict(row)["touched"])


class TouchedBackfillTests(unittest.TestCase):
    def test_backfill_from_running_markers(self):
        conn = _conn(with_usage=True)
        conn.execute(
            "INSERT INTO projects (name, category, created_at, updated_at) "
            "VALUES ('P', 'side_project', ?, ?)", (NOW, NOW))
        past = _add_todo(conn, "worked by an agent")
        never = _add_todo(conn, "never started")
        active = _add_todo(conn, "running now", running=True)
        for ts in ("2026-10-02T10:00:05.123Z", "2026-11-01T09:00:00.000Z"):
            for tid in (past, active):
                conn.execute(
                    "INSERT INTO usage_markers (source, session_id, ts, todo_id, kind) "
                    "VALUES ('claude', 's', ?, ?, 'running')", (ts, tid))
        db._migrate_add_todo_touched(conn)
        self.assertEqual(_row(conn, past)["touched_at"], "2026-10-02T10:00:05+00:00")
        self.assertIsNone(_row(conn, never)["touched_at"])
        self.assertIsNone(_row(conn, active)["touched_at"])
        self.assertIsNotNone(_row(conn, active)["active_since"])


if __name__ == "__main__":
    unittest.main()
