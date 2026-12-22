"""Sensitive meetings marked on the iPhone (its Labs switch): the mark
travels in the meeting payload's ``transcript.sensitive`` and the Mac applies
it as if it had been made here. Temporary database and meetings folder only."""

import asyncio
import json
import os
import tempfile
import unittest
from pathlib import Path
from unittest import mock

import db
import features
import main
import meeting_store
import meetings


def _transcript(title="Hiring", started="2026-03-04T15:30:00Z", **extra):
    t = {
        "title": title,
        "startedAt": started,
        "durationSeconds": 1830,
        "speakers": [{"key": "S1", "label": "Me", "speakingSeconds": 900}],
        "turns": [{"speakerKey": "S1", "start": 1, "end": 3, "text": "We hire in March."}],
    }
    t.update(extra)
    return t


class DeviceMarkRulesTests(unittest.TestCase):
    def test_reads_only_a_boolean(self):
        self.assertIsNone(meetings.device_sensitive(_transcript()))
        self.assertIs(meetings.device_sensitive(_transcript(sensitive=True)), True)
        self.assertIs(meetings.device_sensitive(_transcript(sensitive=False)), False)
        for odd in ("yes", 1, None, {"x": 1}):
            self.assertIsNone(meetings.device_sensitive(_transcript(sensitive=odd)), odd)
        self.assertIsNone(meetings.device_sensitive("not a dict"))

    def test_only_a_change_on_the_device_counts(self):
        change = meetings.sensitive_change
        self.assertIs(change(None, True), True)
        self.assertIs(change(False, True), True)
        self.assertIsNone(change(True, True))      # sent again: a Mac unmark since stays
        self.assertIs(change(True, False), False)
        self.assertIsNone(change(None, False))     # never filed marked: nothing to undo
        self.assertIsNone(change(False, False))
        self.assertIsNone(change(None, None))
        self.assertIsNone(change(True, None))      # an older device build: leaves it


class IphoneMarkImportTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.old_path, self.old_conn = db.DB_PATH, db._conn
        db.DB_PATH = Path(self.temp.name) / "agenda.db"
        db._conn = db._connect(db.DB_PATH)
        db.init_schema()
        self.conn = db.get_conn()
        self.old_env = os.environ.get("AGENDA_MEETINGS_DIR")
        os.environ["AGENDA_MEETINGS_DIR"] = str(Path(self.temp.name) / "meetings")
        self.revision = 0

    async def asyncTearDown(self):
        while main._meeting_tasks:
            await asyncio.gather(*list(main._meeting_tasks))
        self.conn.close()
        db.DB_PATH, db._conn = self.old_path, self.old_conn
        if self.old_env is None:
            os.environ.pop("AGENDA_MEETINGS_DIR", None)
        else:
            os.environ["AGENDA_MEETINGS_DIR"] = self.old_env
        self.temp.cleanup()

    async def _send(self, external="p-1", **extra):
        self.revision += 1
        with mock.patch.dict(main._local_ai_availability, {"status": "unavailable"}):
            result = await main.import_meeting(main.MeetingImport(
                meeting_id=external, source="iphone", revision=self.revision, markdown="# x",
                transcript=_transcript(**extra),
            ))
            while main._meeting_tasks:
                await asyncio.gather(*list(main._meeting_tasks))
        return result

    def _marked(self, mid) -> bool:
        row = self.conn.execute("SELECT sensitive_at FROM meetings WHERE id = ?", (mid,)).fetchone()
        return row["sensitive_at"] is not None

    async def test_payload_without_the_field_files_as_before(self):
        # The current TestFlight iPhone build sends no field.
        result = await self._send()
        mid = result["meeting_id"]
        self.assertFalse(self._marked(mid))
        self.assertNotIn("previous_sensitive", result)
        self.assertNotIn("sensitive", await main.get_meeting(mid))
        meta = json.loads((Path(result["folder"]) / meetings.MEETING_FILE).read_text())
        self.assertNotIn("sensitive", meta)
        self.assertNotIn("sensitive", meta["filing"])

    async def test_marked_on_iphone_is_marked_here_even_with_the_mac_switch_off(self):
        self.assertFalse(meeting_store.sensitive_enabled(self.conn))
        mid = (await self._send(sensitive=True))["meeting_id"]
        self.assertTrue(self._marked(mid))
        # A mark holds whatever the switch says, so the meeting reads as
        # sensitive and its review stays on the board.
        self.assertIs((await main.get_meeting(mid))["sensitive"], True)
        pending = (await main.pending_meeting_reviews())["meetings"]
        self.assertIn("marked sensitive", next(p for p in pending if p["meeting_id"] == mid)["prompt"])

    async def test_marked_on_iphone_with_the_mac_switch_on(self):
        features.set_features(self.conn, {"sensitive_meetings": True})
        mid = (await self._send(sensitive=True))["meeting_id"]
        self.assertIs((await main.get_meeting(mid))["sensitive"], True)

    async def test_marked_after_it_was_sent(self):
        mid = (await self._send())["meeting_id"]
        self.assertFalse(self._marked(mid))
        await self._send(sensitive=True)
        self.assertTrue(self._marked(mid))

    async def test_unmarked_on_iphone_unmarks_here(self):
        mid = (await self._send(sensitive=True))["meeting_id"]
        await self._send(sensitive=False)
        self.assertFalse(self._marked(mid))

    async def test_sending_again_keeps_changes_made_on_the_mac(self):
        mid = (await self._send(sensitive=True))["meeting_id"]
        meeting_store.set_sensitive(self.conn, mid, False)  # unmarked on the Mac
        await self._send(sensitive=True, title="Hiring (renamed)")
        self.assertFalse(self._marked(mid), "a re-send must not undo the Mac's unmark")

        other = (await self._send(external="p-2", sensitive=False))["meeting_id"]
        meeting_store.set_sensitive(self.conn, other, True)  # marked on the Mac
        await self._send(external="p-2", sensitive=False, title="Renamed")
        self.assertTrue(self._marked(other), "the iPhone's false only undoes its own mark")

    async def test_late_older_copy_changes_nothing(self):
        await self._send(sensitive=True)
        mid = (await self._send(sensitive=True))["meeting_id"]  # revision 2
        with mock.patch.dict(main._local_ai_availability, {"status": "unavailable"}):
            late = await main.import_meeting(main.MeetingImport(
                meeting_id="p-1", source="iphone", revision=1, markdown="# x",
                transcript=_transcript(sensitive=False),
            ))
        self.assertTrue(late["skipped"])
        self.assertTrue(self._marked(mid))

    async def test_a_copy_filed_by_an_older_mac_is_marked_when_sent_again(self):
        # A 0.11.0 Mac filed it with the field but couldn't apply it: its
        # meeting.json has the device's `sensitive` and no filing.sensitive.
        mid = (await self._send(sensitive=True))["meeting_id"]
        folder = Path((await main.get_meeting(mid))["folder"])
        meta = json.loads((folder / meetings.MEETING_FILE).read_text())
        self.assertIs(meta["filing"]["sensitive"], True)
        del meta["filing"]["sensitive"]
        (folder / meetings.MEETING_FILE).write_text(json.dumps(meta))
        meeting_store.set_sensitive(self.conn, mid, False)
        await self._send(sensitive=True)
        self.assertTrue(self._marked(mid))

    async def test_shared_sensitivity_still_marks(self):
        mid = (await self._send(sharedSensitivity="sensitive", sensitive=False))["meeting_id"]
        self.assertTrue(self._marked(mid))

    async def test_backfill_reads_the_mark(self):
        folder = Path(os.environ["AGENDA_MEETINGS_DIR"]) / "2026-03-04_hiring"
        folder.mkdir(parents=True)
        (folder / meetings.MEETING_FILE).write_text(json.dumps({**_transcript(sensitive=True), "meetingID": "b-1"}))
        plain = Path(os.environ["AGENDA_MEETINGS_DIR"]) / "2026-03-05_standup"
        plain.mkdir(parents=True)
        (plain / meetings.MEETING_FILE).write_text(json.dumps({
            **_transcript(title="Standup", started="2026-03-05T15:30:00Z"), "meetingID": "b-2"}))
        main.backfill_meetings()
        marked = {r["external_id"]: r["sensitive_at"] is not None
                  for r in self.conn.execute("SELECT external_id, sensitive_at FROM meetings")}
        self.assertEqual(marked, {"b-1": True, "b-2": False})


if __name__ == "__main__":
    unittest.main()
