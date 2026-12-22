"""A todo's planned day (todos.scheduled_date, the Labs calendar) syncs both ways.

Mac to iPhone: each todo's canonical payload carries "scheduled_date" (an
additive key, like "number"), and the board order's "scheduled_dates" map
covers todos whose canonical in iCloud predates the key. The map's presence
also tells the phone this Mac accepts the field in its edits.

iPhone to Mac: a scalar edit may carry "scheduled_date" ("YYYY-MM-DD" or
null). Scalar edits carry only the fields they change, so an older phone,
which never sends the key, can't clear a planned day.

Runs the API in-process on a temporary database (never the real board).
"""

import json
import tempfile
import unittest
import uuid
from pathlib import Path

import db
import features
import main


class SyncScheduledDateTests(unittest.IsolatedAsyncioTestCase):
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
            main.ProjectCreate(name="Planning", category="side_project")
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

    def _calendar(self, on):
        features.set_features(self.conn, {"calendar": on})

    async def _plan(self, todo, day):
        """Plan a day the way the Mac board does (switch on)."""
        await main.update_todo(
            todo["id"], main.TodoUpdate(scheduled_date=day, scheduled_date_set=True)
        )

    def _row(self, todo):
        return self.conn.execute(
            "SELECT * FROM todos WHERE id = ?", (todo["id"],)
        ).fetchone()

    async def _phone_edit(self, todo, payload, *, base=None, sequence=None):
        row = self._row(todo)
        return await main.apply_sync_mutation(main.SyncMutationApply(
            schema_version=2,
            mutation_id=str(uuid.uuid4()),
            device_id="phone-1",
            entity_kind="todo",
            entity_id=row["stable_uuid"],
            operation="scalar_edit",
            base_revision=row["sync_revision"] if base is None else base,
            proposed_payload=json.dumps(payload, sort_keys=True),
            device_sequence=sequence,
        ))

    async def _canonical_payload(self, todo):
        stable = self._row(todo)["stable_uuid"]
        canonical = await main.sync_canonical_v2()
        record = next(r for r in canonical["records"] if r["stable_id"] == stable)
        return record, json.loads(record["payload_json"])

    # -- Mac to iPhone -------------------------------------------------------

    async def test_canonical_carries_the_planned_day(self):
        self._calendar(True)
        todo = await self._todo("Planned")
        _, payload = await self._canonical_payload(todo)
        self.assertIn("scheduled_date", payload)
        self.assertIsNone(payload["scheduled_date"])

        await self._plan(todo, "2026-12-22")
        record, payload = await self._canonical_payload(todo)
        self.assertEqual(payload["scheduled_date"], "2026-12-22")
        self.assertEqual(record["revision"], self._row(todo)["sync_revision"])
        snapshot = await main.sync_snapshot()
        self.assertEqual(snapshot["todos"][0]["scheduled_date"], "2026-12-22")

    async def test_planning_publishes_a_new_revision(self):
        self._calendar(True)
        todo = await self._todo("Planned")
        before, _ = await self._canonical_payload(todo)
        await self._plan(todo, "2026-12-22")
        after, _ = await self._canonical_payload(todo)
        self.assertEqual(after["revision"], before["revision"] + 1)
        # Planning the same day again changes nothing.
        await self._plan(todo, "2026-12-22")
        again, _ = await self._canonical_payload(todo)
        self.assertEqual(again["revision"], after["revision"])

    async def test_exported_while_the_mac_switch_is_off(self):
        """The switch is per device: a day planned while the Mac's is on
        still reaches a phone whose own switch is on after the Mac's goes
        off, and hiding it on the Mac never clears it."""
        self._calendar(True)
        todo = await self._todo("Planned")
        await self._plan(todo, "2026-12-22")
        self._calendar(False)
        _, payload = await self._canonical_payload(todo)
        self.assertEqual(payload["scheduled_date"], "2026-12-22")
        order = await main.sync_board_order()
        self.assertEqual(order["scheduled_dates"], {todo["stable_uuid"]: "2026-12-22"})

    async def test_board_order_maps_planned_days(self):
        self._calendar(True)
        open_todo = await self._todo("Open, planned")
        await self._plan(open_todo, "2026-12-22")
        await self._todo("Open, not planned")
        recent = await self._todo("Done, planned lately")
        recent_day = (main.datetime.now().date() - main.timedelta(days=3)).isoformat()
        await self._plan(recent, recent_day)
        await main.complete_todo(recent["id"])
        old = await self._todo("Done, planned long ago")
        await self._plan(old, "2020-01-06")
        await main.complete_todo(old["id"])
        gone = await self._todo("Deleted")
        await self._plan(gone, "2026-12-23")
        await main.delete_todo(gone["id"])

        days = (await main.sync_board_order())["scheduled_dates"]

        self.assertEqual(days, {
            open_todo["stable_uuid"]: "2026-12-22",
            recent["stable_uuid"]: recent_day,
        })

    async def test_board_order_map_present_on_an_empty_board(self):
        """Present, even empty: the phone reads it as "this Mac accepts
        scheduled_date in my edits"."""
        self.assertEqual((await main.sync_board_order())["scheduled_dates"], {})

    async def test_exporting_bumps_no_revision(self):
        self._calendar(True)
        todo = await self._todo("Planned")
        await self._plan(todo, "2026-12-22")
        before = self._row(todo)["sync_revision"]
        await main.sync_canonical_v2()
        await main.sync_board_order()
        await main.sync_snapshot()
        self.assertEqual(self._row(todo)["sync_revision"], before)

    # -- iPhone to Mac -------------------------------------------------------

    async def test_phone_plans_changes_and_clears_a_day(self):
        todo = await self._todo("From the phone")
        result = await self._phone_edit(todo, {"scheduled_date": "2026-12-22"})
        self.assertEqual(result["outcome"], "accept")
        row = self._row(todo)
        self.assertEqual(row["scheduled_date"], "2026-12-22")
        self.assertEqual(row["sync_revision"], result["canonical_revision"])
        self.assertEqual(row["text"], "From the phone")

        await self._phone_edit(todo, {"scheduled_date": "2027-01-04"})
        self.assertEqual(self._row(todo)["scheduled_date"], "2027-01-04")
        result = await self._phone_edit(todo, {"scheduled_date": None})
        self.assertEqual(result["outcome"], "accept")
        self.assertIsNone(self._row(todo)["scheduled_date"])

    async def test_phone_day_with_other_fields(self):
        todo = await self._todo("Both dates")
        result = await self._phone_edit(
            todo, {"scheduled_date": "2026-12-22", "deadline": "2026-12-24"}
        )
        self.assertEqual(result["outcome"], "accept")
        row = self._row(todo)
        self.assertEqual((row["scheduled_date"], row["deadline"]), ("2026-12-22", "2026-12-24"))

    async def test_phone_day_is_kept_while_the_mac_switch_is_off(self):
        """Each device has its own switch. The Mac keeps a day the phone
        planned (hidden on its board until its switch is on) and exports it."""
        self._calendar(False)
        todo = await self._todo("Planned on the phone")
        result = await self._phone_edit(todo, {"scheduled_date": "2026-12-22"})
        self.assertEqual(result["outcome"], "accept")
        self.assertEqual(self._row(todo)["scheduled_date"], "2026-12-22")
        self.assertNotIn("scheduled_date", main._project_with_todos(self.project["id"])["todos"][0])
        self._calendar(True)
        self.assertEqual(
            main._project_with_todos(self.project["id"])["todos"][0]["scheduled_date"], "2026-12-22"
        )

    async def test_only_real_days_from_the_phone(self):
        todo = await self._todo("Bad days")
        for bad in ("2026-02-30", "12/22/2026", "2026-1-5", "20261222", "", 20261222, True, ["2026-12-22"]):
            result = await self._phone_edit(todo, {"scheduled_date": bad})
            self.assertEqual(result["outcome"], "conflict", msg=repr(bad))
            self.assertEqual(result["reason"], "invalid_payload", msg=repr(bad))
        self.assertIsNone(self._row(todo)["scheduled_date"])

    async def test_older_phone_edit_keeps_the_day(self):
        """An older phone never sends scheduled_date: its edits, including
        the details sheet's every-field save, leave the day as it is."""
        self._calendar(True)
        todo = await self._todo("Planned on the Mac")
        await self._plan(todo, "2026-12-22")
        every_field = {
            "text": "Renamed on an old phone", "is_blocker": False, "for_later": False,
            "in_progress": True, "flagged": False, "awaiting_review": False,
            "completed": False, "effort": 3, "deadline": None, "owner": "",
        }
        result = await self._phone_edit(todo, every_field)
        self.assertEqual(result["outcome"], "accept")
        await self._phone_edit(todo, {"completed": True})
        row = self._row(todo)
        self.assertEqual(row["text"], "Renamed on an old phone")
        self.assertEqual(row["scheduled_date"], "2026-12-22")

    async def test_phone_edit_across_a_mac_day_change_still_applies(self):
        """The Mac planned the day after the phone last saw the todo: a phone
        edit to another field still applies (only the day changed)."""
        self._calendar(True)
        todo = await self._todo("Seen by the phone")
        base = self._row(todo)["sync_revision"]
        await self._plan(todo, "2026-12-22")
        result = await self._phone_edit(todo, {"text": "Phone words"}, base=base)
        self.assertEqual(result["outcome"], "accept")
        row = self._row(todo)
        self.assertEqual((row["text"], row["scheduled_date"]), ("Phone words", "2026-12-22"))

    async def test_phone_day_across_a_mac_day_change_is_a_conflict(self):
        """Both sides planned a different day: the Mac keeps its own and the
        phone hears it was a conflict, as for any field both changed."""
        self._calendar(True)
        todo = await self._todo("Planned twice")
        base = self._row(todo)["sync_revision"]
        await self._plan(todo, "2026-12-22")
        result = await self._phone_edit(todo, {"scheduled_date": "2026-12-23"}, base=base)
        self.assertEqual(result["outcome"], "conflict")
        self.assertEqual(result["reason"], "stale_revision")
        self.assertEqual(self._row(todo)["scheduled_date"], "2026-12-22")
        # The same day on both sides is fine.
        same = await self._phone_edit(todo, {"scheduled_date": "2026-12-22"}, base=base)
        self.assertEqual(same["outcome"], "accept")


if __name__ == "__main__":
    unittest.main()
