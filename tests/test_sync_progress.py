"""The iPhone's progress dots and running status ride on the board-order
snapshot, and a phone can set a day's workday/holiday override."""

import asyncio
import json
import tempfile
import unittest
from datetime import datetime, timezone
from pathlib import Path

from fastapi import HTTPException

import db
import main


def day_mutation(mutation_id, date, overridden, operation="scalar_edit"):
    return main.SyncMutationApply(
        schema_version=2,
        mutation_id=mutation_id,
        device_id="phone",
        entity_kind="day",
        entity_id=date,
        operation=operation,
        base_revision=0,
        proposed_payload=json.dumps({"overridden": overridden}),
    )


class SyncProgressTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.path = Path(self.tmp.name) / "agenda.db"
        self.old_path, self.old_conn = db.DB_PATH, db._conn
        db.DB_PATH = self.path
        db._conn = db._connect(self.path)
        db.init_schema()
        self.conn = db.get_conn()
        stamp = datetime.now(timezone.utc).isoformat()
        pid = self.conn.execute(
            "INSERT INTO projects (name, category, created_at, updated_at, stable_uuid) "
            "VALUES ('P', 'in_development', ?, ?, 'uuid-p')", (stamp, stamp)).lastrowid
        for uuid, running, completed in (
            ("uuid-run", 1, 0), ("uuid-idle", 0, 0), ("uuid-done", 1, 1)
        ):
            self.conn.execute(
                "INSERT INTO todos (project_id, text, running, completed, created_at, "
                "updated_at, stable_uuid) VALUES (?, 't', ?, ?, ?, ?, ?)",
                (pid, running, completed, stamp, stamp, uuid))

    def tearDown(self):
        db._conn.close()
        db._conn, db.DB_PATH = self.old_conn, self.old_path
        self.tmp.cleanup()

    def overrides(self):
        return sorted(r[0] for r in self.conn.execute("SELECT date FROM day_overrides"))

    def test_board_order_carries_goal_overrides_and_running(self):
        db.patch_settings({"daily_goal": 7})
        self.conn.execute("INSERT INTO day_overrides (date) VALUES ('2026-12-25')")
        payload = asyncio.run(main.sync_board_order())
        self.assertEqual(payload["daily_goal"], 7)
        self.assertEqual(payload["day_overrides"], ["2026-12-25"])
        # Completed todos never show as running.
        self.assertEqual(payload["running_todo_ids"], ["uuid-run"])
        # The phone checks this before chaining edits to an unconfirmed todo.
        self.assertIs(payload["chained_scalar_edits"], True)
        self.assertIs(payload["note_edits"], True)

    def test_board_order_carries_touched_todos(self):
        long_ago = "2026-01-01T00:00:00+00:00"
        just_now = datetime.now(timezone.utc).isoformat()
        pid = self.conn.execute("SELECT id FROM projects").fetchone()[0]
        for uuid, touched_at, active_since, in_progress, running, completed in (
            ("uuid-touched", long_ago, None, 0, 0, 0),
            ("uuid-touched-done", long_ago, None, 0, 0, 1),
            ("uuid-touched-running", long_ago, long_ago, 0, 1, 0),
            # In progress for a while: touched, and the phone hides it while
            # the todo stays in progress.
            ("uuid-working", None, long_ago, 1, 0, 0),
            # Only just started: not touched yet.
            ("uuid-new", None, just_now, 1, 0, 0),
        ):
            self.conn.execute(
                "INSERT INTO todos (project_id, text, touched_at, active_since, in_progress, "
                "running, completed, created_at, updated_at, stable_uuid) "
                "VALUES (?, 't', ?, ?, ?, ?, ?, ?, ?, ?)",
                (pid, touched_at, active_since, in_progress, running, completed,
                 just_now, just_now, uuid))
        payload = asyncio.run(main.sync_board_order())
        self.assertEqual(payload["touched_todo_ids"], ["uuid-touched", "uuid-working"])

    def test_phone_sets_and_clears_a_day_override(self):
        result = asyncio.run(main.apply_sync_mutation(day_mutation("m1", "2026-12-24", True)))
        self.assertEqual(result["outcome"], "accept")
        self.assertEqual(self.overrides(), ["2026-12-24"])
        # Desired state, not a toggle: setting it again keeps it set.
        asyncio.run(main.apply_sync_mutation(day_mutation("m2", "2026-12-24", True)))
        self.assertEqual(self.overrides(), ["2026-12-24"])
        asyncio.run(main.apply_sync_mutation(day_mutation("m3", "2026-12-24", False)))
        self.assertEqual(self.overrides(), [])

    def test_replayed_day_mutation_returns_its_first_result(self):
        first = asyncio.run(main.apply_sync_mutation(day_mutation("m1", "2026-12-24", True)))
        asyncio.run(main.apply_sync_mutation(day_mutation("m2", "2026-12-24", False)))
        again = asyncio.run(main.apply_sync_mutation(day_mutation("m1", "2026-12-24", True)))
        self.assertEqual(again, first)
        # The replay doesn't re-apply: the later clear stands.
        self.assertEqual(self.overrides(), [])
        results = asyncio.run(main.sync_results())["results"]
        self.assertIn("m1", {r["mutation_id"] for r in results})

    def test_bad_day_mutations_are_rejected(self):
        for mutation in (
            day_mutation("m1", "not-a-date", True),
            day_mutation("m2", "2026-12-24", True, operation="delete"),
        ):
            with self.assertRaises(HTTPException):
                asyncio.run(main.apply_sync_mutation(mutation))
        bad_payload = day_mutation("m3", "2026-12-24", True)
        bad_payload.proposed_payload = json.dumps({"overridden": "yes"})
        with self.assertRaises(HTTPException):
            asyncio.run(main.apply_sync_mutation(bad_payload))
        self.assertEqual(self.overrides(), [])


if __name__ == "__main__":
    unittest.main()
