"""A todo's brief: short markdown pinned atop its dialog."""

import asyncio
import sqlite3
import tempfile
import unittest
from pathlib import Path

import db
import main


class BriefMigrationTests(unittest.TestCase):
    def test_migration_adds_column_and_bumps_revision_on_brief_edit(self):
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
            db._migrate_add_todo_brief,
            db._migrate_add_todo_brief,  # idempotent
        ):
            step(conn)
        now = "2026-12-09T20:00:00+00:00"
        conn.execute(
            "INSERT INTO projects (name, category, created_at, updated_at, stable_uuid) "
            "VALUES ('P', 'side_project', ?, ?, 'p-1')", (now, now))
        conn.execute(
            "INSERT INTO todos (project_id, text, created_at, updated_at, stable_uuid) "
            "VALUES (1, 'T', ?, ?, 't-1')", (now, now))
        self.assertEqual(conn.execute("SELECT brief FROM todos").fetchone()[0], "")
        conn.execute("UPDATE todos SET brief = 'Open the draft' WHERE id = 1")
        self.assertEqual(conn.execute("SELECT sync_revision FROM todos").fetchone()[0], 1)
        # Owner edits still advance the revision with the widened trigger.
        conn.execute("UPDATE todos SET owner = 'Alex' WHERE id = 1")
        self.assertEqual(conn.execute("SELECT sync_revision FROM todos").fetchone()[0], 2)
        conn.close()


class BriefApiTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.old_path, self.old_conn = db.DB_PATH, db._conn
        db.DB_PATH = Path(self.temp.name) / "agenda.db"
        db._conn = db._connect(db.DB_PATH)
        db.init_schema()
        self.pid = asyncio.run(main.create_project(
            main.ProjectCreate(name="Paper", category="side_project")))["id"]

    def tearDown(self):
        db._conn.close()
        db.DB_PATH, db._conn = self.old_path, self.old_conn
        self.temp.cleanup()

    def test_create_update_clear_and_snapshot(self):
        plain = asyncio.run(main.create_todo(main.TodoCreate(project_id=self.pid, text="Plain")))
        review = asyncio.run(main.create_todo(main.TodoCreate(
            project_id=self.pid, text="Review draft",
            brief="  Check section 3.\n\n- [Open the draft](https://example.com/d)\n")))
        self.assertEqual(plain["brief"], "")
        self.assertEqual(review["brief"], "Check section 3.\n\n- [Open the draft](https://example.com/d)")

        updated = asyncio.run(main.update_todo(plain["id"], main.TodoUpdate(brief="Decide A or B")))
        self.assertEqual(updated["brief"], "Decide A or B")
        # Other edits leave the brief alone.
        kept = asyncio.run(main.update_todo(plain["id"], main.TodoUpdate(owner="Sam")))
        self.assertEqual(kept["brief"], "Decide A or B")
        cleared = asyncio.run(main.update_todo(plain["id"], main.TodoUpdate(brief="")))
        self.assertEqual(cleared["brief"], "")
        with self.assertRaises(ValueError):
            main.TodoUpdate(brief="x" * (main.MAX_BRIEF_LENGTH + 1))

        snapshot = main._sync_snapshot(db.get_conn())
        briefs = {t["text"]: t["brief"] for t in snapshot["todos"]}
        self.assertEqual(briefs["Plain"], "")
        self.assertTrue(briefs["Review draft"].startswith("Check section 3."))


if __name__ == "__main__":
    unittest.main()
