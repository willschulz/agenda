"""Parking a todo in Later on the Mac must not be undone by a phone reorder
the phone made before it heard about the parking."""

import asyncio
import json
import tempfile
import unittest
from pathlib import Path

import db
import main


def run(coro):
    return asyncio.run(coro)


class LaterParkingSyncTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.path = Path(self.tmp.name) / "agenda.db"
        self.old_path, self.old_conn = db.DB_PATH, db._conn
        db.DB_PATH = self.path
        db._conn = db._connect(self.path)
        db.init_schema()
        project = run(main.create_project(
            main.ProjectCreate(name="Parking", category="side_project")))
        self.project_id = project["id"]
        self.first = run(main.create_todo(
            main.TodoCreate(project_id=self.project_id, text="First")))
        self.second = run(main.create_todo(
            main.TodoCreate(project_id=self.project_id, text="Second")))

    def tearDown(self):
        db._conn.close()
        db._conn, db.DB_PATH = self.old_conn, self.old_path
        self.tmp.cleanup()

    def project_state(self):
        return db.get_conn().execute(
            "SELECT stable_uuid, sync_revision, sync_structure_revision "
            "FROM projects WHERE id = ?", (self.project_id,)).fetchone()

    def todo_row(self, todo):
        return db.get_conn().execute(
            "SELECT stable_uuid, for_later FROM todos WHERE id = ?",
            (todo["id"],)).fetchone()

    def test_phone_reorder_from_before_parking_cannot_unpark(self):
        seen = self.project_state()
        first, second = self.todo_row(self.first), self.todo_row(self.second)

        run(main.update_todo(self.second["id"], main.TodoUpdate(for_later=True)))
        self.assertEqual(self.todo_row(self.second)["for_later"], 1)

        # The phone, still showing both todos as active, swaps their order.
        mutation = main.SyncMutationApply(
            schema_version=2,
            mutation_id="stale-reorder",
            device_id="phone",
            entity_kind="project",
            entity_id=seen["stable_uuid"],
            operation="structure_edit",
            base_revision=seen["sync_revision"],
            base_structure_revision=seen["sync_structure_revision"],
            proposed_payload=json.dumps({"updates": [
                {"stable_id": second["stable_uuid"], "parent_stable_id": None,
                 "display_order": 0, "for_later": False},
                {"stable_id": first["stable_uuid"], "parent_stable_id": None,
                 "display_order": 10, "for_later": False},
            ]}, sort_keys=True),
        )
        result = run(main.apply_sync_mutation(mutation))

        self.assertEqual(self.todo_row(self.second)["for_later"], 1)
        self.assertEqual(result["outcome"], "conflict")


if __name__ == "__main__":
    unittest.main()
