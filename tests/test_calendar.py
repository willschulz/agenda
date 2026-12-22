"""Calendar (Labs switch calendar): plan todos for a day (todos.scheduled_date).

Runs the API in-process on a temporary database (never the real board)."""

import asyncio
import copy
import sqlite3
import tempfile
import unittest
from pathlib import Path

from fastapi import HTTPException
from pydantic import ValidationError

import db
import features
import main


def _run(coro):
    return asyncio.run(coro)


class CalendarMigrationTests(unittest.TestCase):
    def _conn(self, *, with_column=False):
        conn = sqlite3.connect(":memory:", isolation_level=None)
        conn.row_factory = sqlite3.Row
        conn.executescript(db.SCHEMA_SQL)
        for step in (
            db._migrate_add_sync_identity,
            db._migrate_add_todo_flagged,
            db._migrate_add_todo_process_statuses,
            db._migrate_add_todo_deadline,
            db._migrate_add_todo_effort,
        ):
            step(conn)
        if with_column:
            conn.execute("ALTER TABLE todos ADD COLUMN scheduled_date TEXT")
        now = "2026-12-21T20:00:00+00:00"
        conn.execute(
            "INSERT INTO projects (name, category, created_at, updated_at, stable_uuid) "
            "VALUES ('P', 'side_project', ?, ?, 'p-1')", (now, now))
        conn.execute(
            "INSERT INTO todos (project_id, text, created_at, updated_at, stable_uuid) "
            "VALUES (1, 'T', ?, ?, 't-1')", (now, now))
        return conn

    def test_adds_the_column_once(self):
        conn = self._conn()
        db._migrate_add_todo_scheduled_date(conn)
        db._migrate_add_todo_scheduled_date(conn)  # idempotent
        cols = [r[1] for r in conn.execute("PRAGMA table_info(todos)")]
        self.assertEqual(cols.count("scheduled_date"), 1)
        self.assertIsNone(conn.execute("SELECT scheduled_date FROM todos").fetchone()[0])

    def test_keeps_days_already_on_the_board(self):
        """A board from an earlier personal build already has the column
        and its days: the migration leaves them exactly as they were."""
        conn = self._conn(with_column=True)
        conn.execute("UPDATE todos SET scheduled_date = '2026-10-16'")
        db._migrate_add_todo_scheduled_date(conn)
        self.assertEqual(conn.execute("SELECT scheduled_date FROM todos").fetchone()[0], "2026-10-16")

    def test_init_schema_adds_it(self):
        with tempfile.TemporaryDirectory() as tmp:
            old_path, old_conn = db.DB_PATH, db._conn
            try:
                db.DB_PATH = Path(tmp) / "agenda.db"
                db._conn = db._connect(db.DB_PATH)
                db.init_schema()
                cols = [r[1] for r in db.get_conn().execute("PRAGMA table_info(todos)")]
                self.assertIn("scheduled_date", cols)
            finally:
                db._conn.close()
                db.DB_PATH, db._conn = old_path, old_conn

    def test_a_sync_field(self):
        """The planned day reaches the iPhone (docs/features/calendar.md),
        so changing it advances the todo's sync revision."""
        self.assertIn("scheduled_date", db.SYNC_TRACKED_TODO_FIELDS)


class CalendarApiTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.temp = tempfile.TemporaryDirectory()
        cls.old_path, cls.old_conn = db.DB_PATH, db._conn
        db.DB_PATH = Path(cls.temp.name) / "agenda.db"
        db._conn = db._connect(db.DB_PATH)
        db.init_schema()

    @classmethod
    def tearDownClass(cls):
        db._conn.close()
        db.DB_PATH, db._conn = cls.old_path, cls.old_conn
        cls.temp.cleanup()

    def setUp(self):
        self.conn = db.get_conn()
        with self.conn:
            self.conn.execute("DELETE FROM feature_flags")
        project = _run(main.create_project(main.ProjectCreate(name=f"P{self.id()[-12:]}", category="side_project")))
        self.pid = project["id"]
        self.todo = _run(main.create_todo(main.TodoCreate(project_id=self.pid, text="Draft the outline")))

    def _switch(self, on: bool):
        features.set_features(self.conn, {"calendar": on})

    def _plan(self, tid, day):
        return _run(main.update_todo(tid, main.TodoUpdate(scheduled_date=day, scheduled_date_set=True)))

    def _stored(self, tid):
        return self.conn.execute("SELECT scheduled_date FROM todos WHERE id = ?", (tid,)).fetchone()[0]

    def _todos_everywhere(self, tid):
        """Every way the API hands out this todo."""
        listed = _run(main.list_projects(include_archived=False, todo_notes="full"))
        in_list = [t for ps in listed["projects"].values() for p in ps for t in p["todos"] if t["id"] == tid]
        one = main._project_with_todos(self.pid)
        in_project = [t for t in one["todos"] if t["id"] == tid]
        found = _run(main.search_todos(q="outline", include_completed=True))
        in_search = [r["todo"] for r in found["results"] if r.get("todo", {}).get("id") == tid]
        return in_list + in_project + in_search

    def _snapshot(self, tid):
        listed = _run(main.list_projects(include_archived=False, todo_notes="full"))
        proj = main._project_with_todos(self.pid)
        snap = copy.deepcopy({"list": listed, "project": proj})
        for p in [proj, *[p for ps in snap["list"]["projects"].values() for p in ps]]:
            p.pop("activity", None)
        return snap

    # -- off -----------------------------------------------------------------

    def test_calendar_off_unchanged(self):
        """Switch off: no scheduled_date anywhere in the API, and no day can
        be set, so nothing changes from before the feature."""
        tid = self.todo["id"]
        self.assertNotIn("scheduled_date", self.todo)
        todos = self._todos_everywhere(tid)
        self.assertGreaterEqual(len(todos), 2)
        for t in todos:
            self.assertNotIn("scheduled_date", t)
        before = self._snapshot(tid)
        revision = self.conn.execute("SELECT sync_revision FROM todos WHERE id = ?", (tid,)).fetchone()[0]

        with self.assertRaises(HTTPException) as err:
            self._plan(tid, "2026-12-22")
        self.assertEqual(err.exception.status_code, 409)
        with self.assertRaises(HTTPException) as err:
            _run(main.create_todo(main.TodoCreate(project_id=self.pid, text="Later", scheduled_date="2026-12-22")))
        self.assertEqual(err.exception.status_code, 409)

        self.assertIsNone(self._stored(tid))
        self.assertEqual(self._snapshot(tid), before)
        self.assertEqual(
            self.conn.execute("SELECT sync_revision FROM todos WHERE id = ?", (tid,)).fetchone()[0], revision)
        self.assertFalse(features.effective_value(self.conn, "calendar"))

    def test_off_keeps_planned_days_and_clearing_still_works(self):
        tid = self.todo["id"]
        self._switch(True)
        self._plan(tid, "2026-12-22")
        self._switch(False)
        self.assertEqual(self._stored(tid), "2026-12-22")       # kept
        for t in self._todos_everywhere(tid):
            self.assertNotIn("scheduled_date", t)               # but hidden
        self._plan(tid, None)                                    # clearing works while off
        self.assertIsNone(self._stored(tid))

    # -- on ------------------------------------------------------------------

    def test_plan_change_and_clear_a_day(self):
        self._switch(True)
        tid = self.todo["id"]
        self.assertIsNone(main._project_with_todos(self.pid)["todos"][0]["scheduled_date"])
        self.assertEqual(self._plan(tid, "2026-12-22")["scheduled_date"], "2026-12-22")
        for t in self._todos_everywhere(tid):
            self.assertEqual(t["scheduled_date"], "2026-12-22")
        self.assertEqual(self._plan(tid, "2027-01-04")["scheduled_date"], "2027-01-04")
        self.assertIsNone(self._plan(tid, None)["scheduled_date"])
        # Without scheduled_date_set the day is left alone.
        self._plan(tid, "2026-12-23")
        _run(main.update_todo(tid, main.TodoUpdate(text="Draft the outline, v2")))
        self.assertEqual(self._stored(tid), "2026-12-23")

    def test_create_with_a_day(self):
        self._switch(True)
        todo = _run(main.create_todo(main.TodoCreate(project_id=self.pid, text="Call", scheduled_date="2026-12-24")))
        self.assertEqual(todo["scheduled_date"], "2026-12-24")
        self.assertEqual(self._stored(todo["id"]), "2026-12-24")

    def test_only_real_days(self):
        for bad in ("2026-02-30", "2026-13-01", "Dec 24", "2026-1-5", "2026-12-24T10:00"):
            with self.assertRaises(ValidationError, msg=bad):
                main.TodoUpdate(scheduled_date=bad, scheduled_date_set=True)
            with self.assertRaises(ValidationError, msg=bad):
                main.TodoCreate(project_id=1, text="x", scheduled_date=bad)
        self.assertEqual(main.TodoUpdate(scheduled_date=" 2028-02-29 ").scheduled_date, "2028-02-29")

    def test_planning_is_a_sync_edit_of_the_day_only(self):
        """Planning a day advances the todo's sync revision by one, so the
        iPhone gets it, records that only the day changed (a phone edit to
        another field made meanwhile still applies), and touches no other
        field."""
        self._switch(True)
        tid = self.todo["id"]
        cols = "sync_revision, text, completed, effort, deadline, display_order, updated_at"
        before = dict(self.conn.execute(f"SELECT {cols} FROM todos WHERE id = ?", (tid,)).fetchone())
        self._plan(tid, "2026-12-22")
        after = dict(self.conn.execute(f"SELECT {cols} FROM todos WHERE id = ?", (tid,)).fetchone())
        after.pop("updated_at"), before.pop("updated_at")
        self.assertEqual(after.pop("sync_revision"), before.pop("sync_revision") + 1)
        self.assertEqual(after, before)
        stable = self.conn.execute("SELECT stable_uuid, sync_revision FROM todos WHERE id = ?", (tid,)).fetchone()
        fields = self.conn.execute(
            "SELECT fields FROM sync_revision_fields WHERE entity_uuid = ? AND revision = ?",
            (stable["stable_uuid"], stable["sync_revision"])).fetchone()["fields"]
        self.assertEqual(fields, "scheduled_date")

    def test_finished_todos_keep_their_day(self):
        self._switch(True)
        tid = self.todo["id"]
        self._plan(tid, "2026-12-22")
        _run(main.complete_todo(tid))
        self.assertEqual(self._stored(tid), "2026-12-22")


if __name__ == "__main__":
    unittest.main()
