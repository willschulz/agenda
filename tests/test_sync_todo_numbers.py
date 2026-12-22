"""The todo number (#1234) the Mac sends the iPhone, for display only.

It rides in each todo's canonical payload as an additive "number" field, and
in the board order's "todo_numbers" map for open todos, so the phone can show
numbers for todos whose canonical in iCloud predates the field. Neither may
change a todo's sync revision: a revision bump publishes a new canonical, and
bumping every todo at once would republish the whole board.
"""

import json
import tempfile
import unittest
from pathlib import Path

import db
import main


class SyncTodoNumberTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.path = Path(self.temp.name) / "agenda.db"
        self.old_path = db.DB_PATH
        self.old_conn = db._conn
        db.DB_PATH = self.path
        db._conn = db._connect(self.path)
        db.init_schema()
        self.conn = db.get_conn()
        self.project = await main.create_project(
            main.ProjectCreate(name="Numbers", category="side_project")
        )

    async def asyncTearDown(self):
        self.conn.close()
        db._conn = self.old_conn
        db.DB_PATH = self.old_path
        self.temp.cleanup()

    async def _todo(self, text):
        return await main.create_todo(
            main.TodoCreate(project_id=self.project["id"], text=text)
        )

    def _revisions(self):
        return {
            row["stable_uuid"]: row["sync_revision"]
            for row in self.conn.execute("SELECT stable_uuid, sync_revision FROM todos")
        }

    async def test_canonical_payload_carries_number_as_display_field(self):
        todo = await self._todo("Numbered")

        snapshot = await main.sync_snapshot()
        exported = snapshot["todos"][0]
        self.assertEqual(exported["number"], todo["id"])
        # Identity stays the stable id; projects carry no number.
        self.assertEqual(exported["stable_id"], todo["stable_uuid"])
        self.assertNotIn("id", exported)
        self.assertNotIn("number", snapshot["projects"][0])

        canonical = await main.sync_canonical_v2()
        record = next(r for r in canonical["records"] if r["entity_kind"] == "todo")
        self.assertEqual(json.loads(record["payload_json"])["number"], todo["id"])
        project = next(r for r in canonical["records"] if r["entity_kind"] == "project")
        payload = json.loads(project["payload_json"])
        self.assertNotIn("number", payload)
        self.assertNotIn("number", payload["structure"][0])

    async def test_exporting_number_bumps_no_revision(self):
        await self._todo("First")
        await self._todo("Second")
        before = self._revisions()

        await main.sync_canonical_v2()
        await main.sync_board_order()
        await main.sync_snapshot()

        self.assertEqual(self._revisions(), before)

    async def test_canonical_payload_is_otherwise_unchanged(self):
        """Old phones see the same payload plus keys they ignore (number, and
        scheduled_date from tests/test_sync_scheduled_date.py)."""
        await self._todo("Same as before")
        canonical = await main.sync_canonical_v2()
        record = next(r for r in canonical["records"] if r["entity_kind"] == "todo")
        payload = json.loads(record["payload_json"])
        self.assertEqual(
            set(payload),
            {
                "stable_id", "number", "project_stable_id", "parent_stable_id",
                "text", "is_blocker", "for_later", "is_followup", "in_progress",
                "flagged", "awaiting_review", "owner", "brief", "display_order",
                "completed", "completed_at", "notes", "effort", "deadline",
                "scheduled_date", "created_at", "updated_at",
            },
        )

    async def test_board_order_maps_open_todos_to_numbers(self):
        open_todo = await self._todo("Still open")
        done = await self._todo("Finished")
        await main.complete_todo(done["id"])
        gone = await self._todo("Deleted")
        await main.delete_todo(gone["id"])

        numbers = (await main.sync_board_order())["todo_numbers"]

        self.assertEqual(numbers, {open_todo["stable_uuid"]: open_todo["id"]})

    async def test_board_order_numbers_empty_on_empty_board(self):
        self.assertEqual((await main.sync_board_order())["todo_numbers"], {})


if __name__ == "__main__":
    unittest.main()
