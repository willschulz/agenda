"""Todos other people are responsible for (the board's Others section)."""

import asyncio
import json
import sqlite3
import tempfile
import unittest
from pathlib import Path

import db
import insights
import main
import sync_recovery
from sync_contract import MutationOperation, MutationProposal


class OwnerMigrationTests(unittest.TestCase):
    def test_migration_adds_column_and_bumps_revision_on_owner_edit(self):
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
            db._migrate_add_todo_owner,  # idempotent
        ):
            step(conn)
        now = "2026-12-08T20:00:00+00:00"
        conn.execute(
            "INSERT INTO projects (name, category, created_at, updated_at, stable_uuid) "
            "VALUES ('P', 'side_project', ?, ?, 'p-1')", (now, now))
        conn.execute(
            "INSERT INTO todos (project_id, text, created_at, updated_at, stable_uuid) "
            "VALUES (1, 'T', ?, ?, 't-1')", (now, now))
        self.assertEqual(conn.execute("SELECT owner FROM todos").fetchone()[0], "")
        conn.execute("UPDATE todos SET owner = 'Alex' WHERE id = 1")
        self.assertEqual(conn.execute("SELECT sync_revision FROM todos").fetchone()[0], 1)

        # The phone can assign or clear an owner through a scalar edit.
        def edit(mutation_id, base, payload):
            conn.execute("BEGIN")
            result = sync_recovery.apply_mutation(
                conn, entity_kind="todo",
                mutation=MutationProposal(
                    schema_version=2, mutation_id=mutation_id, device_id="phone",
                    entity_id="t-1", operation=MutationOperation.SCALAR_EDIT,
                    base_revision=base, proposed_payload=json.dumps(payload)))
            conn.execute("COMMIT")
            return result

        edit("m-1", 1, {"owner": " Sam "})
        self.assertEqual(conn.execute("SELECT owner FROM todos").fetchone()[0], "Sam")
        rev = conn.execute("SELECT sync_revision FROM todos").fetchone()[0]
        edit("m-2", rev, {"owner": "x" * 61})
        self.assertEqual(conn.execute("SELECT owner FROM todos").fetchone()[0], "Sam")
        conn.close()


class OwnerApiTests(unittest.TestCase):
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

    def test_create_update_snapshot_and_insights(self):
        mine = asyncio.run(main.create_todo(main.TodoCreate(project_id=self.pid, text="Mine")))
        theirs = asyncio.run(main.create_todo(main.TodoCreate(
            project_id=self.pid, text="Send tables", owner="  Alex   Rivera ")))
        self.assertEqual(mine["owner"], "")
        self.assertEqual(theirs["owner"], "Alex Rivera")

        updated = asyncio.run(main.update_todo(mine["id"], main.TodoUpdate(owner="Sam")))
        self.assertEqual(updated["owner"], "Sam")
        cleared = asyncio.run(main.update_todo(mine["id"], main.TodoUpdate(owner="")))
        self.assertEqual(cleared["owner"], "")
        with self.assertRaises(ValueError):
            main.TodoUpdate(owner="x" * 61)

        snapshot = main._sync_snapshot(db.get_conn())
        owners = {t["text"]: t["owner"] for t in snapshot["todos"]}
        self.assertEqual(owners, {"Mine": "", "Send tables": "Alex Rivera"})

        # Someone else's task is never suggested as the user's next step.
        projects, todos = insights._load_rows(db.get_conn())
        planned = {c["target_id"] for c in insights._plan_candidates(
            projects, todos, insights.datetime.now(insights.timezone.utc))}
        self.assertNotIn(theirs["id"], planned)
        self.assertIn(mine["id"], planned)


if __name__ == "__main__":
    unittest.main()
