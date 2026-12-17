"""Shredding a meeting's raw content after review (meeting_shred.py)."""

import asyncio
import json
import os
import sqlite3
import tempfile
import unittest
from datetime import datetime, timedelta, timezone
from pathlib import Path
from unittest import mock

from fastapi import HTTPException

import db
import main
import meeting_shred
import meeting_store
import meetings

SECRET = "the zebra password is marmalade"


def _transcript(title="Weekly sync", started="2026-03-04T15:30:00Z", bookmarks=None):
    return {
        "title": title,
        "startedAt": started,
        "durationSeconds": 600,
        "speakers": [{"key": "S1", "label": "Alex", "speakingSeconds": 300}],
        "turns": [{"speakerKey": "S1", "start": 3, "end": 9, "text": f"Remember {SECRET}."}],
        "notes": "typed during the call",
        "bookmarks": bookmarks or [{"time": 125.0, "label": "Budget slide"}],
    }


def _at(text: str) -> datetime:
    return datetime.fromisoformat(text)


class MeetingShredTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.root = Path(self.temp.name)
        self.old_path, self.old_conn = db.DB_PATH, db._conn
        db.DB_PATH = self.root / "agenda.db"
        db._conn = db._connect(db.DB_PATH)
        db.init_schema()
        self.conn = db.get_conn()
        self.env = mock.patch.dict(os.environ, {
            "AGENDA_MEETINGS_DIR": str(self.root / "meetings"),
            "AGENDA_TRASH_DIR": str(self.root / "Trash"),
            "AGENDA_SKIP_TMUTIL": "1",
        })
        self.env.start()
        self.ai = mock.patch.dict(main._local_ai_availability, {"status": "unavailable"})
        self.ai.start()
        self.paths = main._shred_paths()

    async def asyncTearDown(self):
        self.ai.stop()
        self.env.stop()
        while main._meeting_tasks:
            await asyncio.gather(*list(main._meeting_tasks), return_exceptions=True)
        self.conn.close()
        db._conn, db.DB_PATH = self.old_conn, self.old_path
        self.temp.cleanup()

    async def _import(self, external="p-1", source="iphone", **kw):
        result = await main.import_meeting(main.MeetingImport(
            meeting_id=external, source=source, revision=1, markdown=f"# {SECRET}",
            transcript=_transcript(**kw), audio_path=None,
        ))
        while main._meeting_tasks:
            await asyncio.gather(*list(main._meeting_tasks), return_exceptions=True)
        return result["meeting_id"]

    def _review(self, mid, when):
        meeting_store.record_review(self.conn, mid, {
            "summary": "Agreed the budget [0:02:05]. Alex owns the draft (0:04:10).",
            "decisions": ["[0:02:05] Budget approved", "Ship in May"],
            "review_status": "reviewed",
        })
        self.conn.execute("UPDATE meetings SET reviewed_at = ? WHERE id = ?", (when, mid))
        # These meetings were filed when they took place (the late-arrival
        # rule then never applies; see test_a_recording_added_late...).
        self.conn.execute("UPDATE meetings SET created_at = started_at WHERE created_at > ?", (when,))

    # -- settings and the plan ---------------------------------------------

    def test_existing_database_starts_off_and_plan_shows_dates(self):
        self.assertFalse(meeting_shred.settings(self.conn)["enabled"])
        self.assertEqual(meeting_shred.settings(self.conn)["days_after_review"], meeting_shred.DEFAULT_DAYS_AFTER_REVIEW)
        mid = meeting_store.create(self.conn, title="A", started_at="2026-03-01T10:00:00+00:00", transcript="x")
        self._review(mid, "2026-03-02T10:00:00+00:00")
        item = meeting_shred.plan(self.conn, _at("2026-06-01T00:00:00+00:00"))[0]
        self.assertEqual(item["status"], "off")
        self.assertEqual(item["shred_on"], "2026-03-09T10:00:00+00:00")

    def test_clock_starts_at_review_and_unreviewed_waits_at_least_30_days(self):
        reviewed = meeting_store.create(self.conn, title="R", started_at="2026-03-01T10:00:00+00:00", transcript="x")
        self._review(reviewed, "2026-03-05T10:00:00+00:00")
        unreviewed = meeting_store.create(self.conn, title="U", started_at="2026-04-01T10:00:00+00:00", transcript="y")
        policy = {"enabled": True, "days_after_review": 7, "armed_at": None}
        plan = {i["meeting_id"]: i for i in meeting_shred.plan(self.conn, _at("2026-03-13T00:00:00+00:00"), policy)}
        self.assertEqual(plan[reviewed]["shred_on"], "2026-03-12T10:00:00+00:00")
        self.assertEqual(plan[reviewed]["status"], "due")
        self.assertEqual(plan[unreviewed]["shred_on"], "2026-05-01T10:00:00+00:00")  # 30 > 7
        self.assertEqual(plan[unreviewed]["reason"], "unreviewed")
        policy["days_after_review"] = 60
        plan = {i["meeting_id"]: i for i in meeting_shred.plan(self.conn, _at("2026-03-13T00:00:00+00:00"), policy)}
        self.assertEqual(plan[unreviewed]["shred_on"], "2026-05-31T10:00:00+00:00")  # 60 > 30
        self.assertEqual(plan[reviewed]["status"], "scheduled")

    def test_zero_days_and_the_grace_after_turning_on(self):
        mid = meeting_store.create(self.conn, title="A", started_at="2026-01-01T10:00:00+00:00", transcript="x")
        self._review(mid, "2026-01-02T10:00:00+00:00")
        now = _at("2026-03-01T12:00:00+00:00")
        out = meeting_shred.update_settings(self.conn, {"enabled": True, "days_after_review": 0}, now)
        self.assertEqual(out["armed_at"], "2026-03-01T12:00:00+00:00")
        item = meeting_shred.plan(self.conn, now)[0]
        self.assertEqual((item["status"], item["shred_on"]), ("scheduled", "2026-03-02T12:00:00+00:00"))
        self.assertEqual(meeting_shred.plan(self.conn, now + timedelta(hours=25))[0]["status"], "due")
        # Lengthening doesn't re-arm; shortening does.
        later = now + timedelta(days=3)
        self.assertEqual(meeting_shred.update_settings(self.conn, {"days_after_review": 30}, later)["armed_at"], out["armed_at"])
        self.assertEqual(meeting_shred.update_settings(self.conn, {"days_after_review": 5}, later)["armed_at"], later.isoformat())

    async def test_recordings_of_one_meeting_share_the_review_clock(self):
        phone = await self._import("p-1", "iphone")
        mac = await self._import("m-1", "mac", started="2026-03-04T15:30:05Z")
        self._review(phone, "2026-03-05T10:00:00+00:00")
        self.conn.execute("UPDATE meetings SET review_status = 'new', reviewed_at = NULL WHERE id = ?", (mac,))
        policy = {"enabled": True, "days_after_review": 10, "armed_at": None}
        plan = {i["meeting_id"]: i for i in meeting_shred.plan(self.conn, _at("2026-04-01T00:00:00+00:00"), policy)}
        self.assertEqual(plan[mac]["shred_on"], plan[phone]["shred_on"])
        self.assertEqual(plan[mac]["reason"], "reviewed")

    def test_review_clock_follows_the_groups_the_board_shows(self):
        # A overlaps B, B overlaps C, A and C don't overlap: the board shows
        # one meeting, reviewed through A, so C is on A's clock too.
        a = meeting_store.create(self.conn, title="A", started_at="2026-03-04T10:00:00+00:00",
                                 duration_seconds=3600, transcript="a")
        b = meeting_store.create(self.conn, title="B", started_at="2026-03-04T10:20:00+00:00",
                                 duration_seconds=3600, transcript="b")
        c = meeting_store.create(self.conn, title="C", started_at="2026-03-04T10:45:00+00:00",
                                 duration_seconds=3600, transcript="c")
        self._review(a, "2026-03-05T10:00:00+00:00")
        self.assertEqual(meeting_store.get(self.conn, c)["review_status"], "reviewed")
        policy = {"enabled": True, "days_after_review": 10, "armed_at": None}
        plan = {i["meeting_id"]: i for i in meeting_shred.plan(self.conn, _at("2026-04-01T00:00:00+00:00"), policy)}
        for mid in (b, c):
            self.assertEqual(plan[mid]["reason"], "reviewed")
            self.assertEqual(plan[mid]["shred_on"], plan[a]["shred_on"])

    def test_a_recording_added_after_the_review_gets_its_full_days(self):
        phone = meeting_store.create(self.conn, title="P", started_at="2026-03-04T10:00:00+00:00",
                                     duration_seconds=3600, transcript="p")
        self._review(phone, "2026-03-05T10:00:00+00:00")
        # A Zoom recording of the same meeting dropped three weeks later.
        late = meeting_store.create(self.conn, title="Z", started_at="2026-03-04T10:00:00+00:00",
                                    duration_seconds=3600, transcript="z")
        self.conn.execute("UPDATE meetings SET created_at = ? WHERE id = ?", ("2026-03-26T09:00:00+00:00", late))
        self.assertEqual(meeting_store.get(self.conn, late)["review_status"], "reviewed")
        policy = {"enabled": True, "days_after_review": 10, "armed_at": None}
        plan = {i["meeting_id"]: i for i in meeting_shred.plan(self.conn, _at("2026-03-27T00:00:00+00:00"), policy)}
        self.assertEqual((plan[phone]["shred_on"], plan[phone]["status"]), ("2026-03-15T10:00:00+00:00", "due"))
        self.assertEqual((plan[late]["shred_on"], plan[late]["status"]), ("2026-04-05T09:00:00+00:00", "scheduled"))
        self.assertEqual(plan[late]["reason"], "reviewed")

    # -- trash purge and video expiry: as before while off, for good while on --

    def _trashed_with_recorder(self, external="m-9"):
        base = Path(os.environ["AGENDA_MEETINGS_DIR"])
        folder = base / "2026-03-04_old"
        folder.mkdir(parents=True)
        (folder / "audio.m4a").write_bytes(b"a")
        recording = meeting_shred.default_recordings_dir(db.DB_PATH) / external
        recording.mkdir(parents=True)
        (recording / "payload.json").write_text(SECRET)
        mid = meeting_store.create(self.conn, title="Old", started_at="2026-03-04T10:00:00+00:00",
                                   folder=str(folder), transcript=SECRET, external_id=external, source="iphone")
        meeting_store.trash(self.conn, mid)
        return mid, folder, recording

    def test_trash_purge_while_off_moves_to_the_trash_and_forgets(self):
        mid, folder, recording = self._trashed_with_recorder()
        later = datetime.now(timezone.utc) + timedelta(days=31)
        self.assertEqual(main.purge_trashed_meetings(now=later), 1)
        self.assertFalse(folder.exists())
        self.assertTrue((self.root / "Trash" / folder.name / "audio.m4a").exists())
        # The recorder's working folder goes to the Trash with it, so nothing
        # of the meeting stays behind in Agenda without a row.
        self.assertFalse(recording.exists())
        self.assertTrue((self.root / "Trash" / recording.name).is_dir())
        self.assertIsNone(meeting_store.get(self.conn, mid))  # removed, no tombstone
        self.assertEqual(meeting_shred.cloud_pending(self.conn), [])  # iCloud copy untouched

    def test_trash_purge_while_on_deletes_for_good_and_keeps_a_tombstone(self):
        meeting_shred.update_settings(self.conn, {"enabled": True, "days_after_review": 60})
        mid, folder, recording = self._trashed_with_recorder()
        later = datetime.now(timezone.utc) + timedelta(days=31)
        self.assertEqual(main.purge_trashed_meetings(now=later), 1)
        self.assertFalse(folder.exists())
        self.assertFalse(recording.exists())
        self.assertFalse((self.root / "Trash").exists())
        row = self.conn.execute("SELECT transcript, shredded_at FROM meetings WHERE id = ?", (mid,)).fetchone()
        self.assertEqual(row["transcript"], "")
        self.assertIsNotNone(row["shredded_at"])
        self.assertEqual([p["record_meeting_id"] for p in meeting_shred.cloud_pending(self.conn)], ["m-9"])

    def _video_meeting(self):
        folder = self.root / "v"
        folder.mkdir()
        (folder / "a.mov").write_bytes(b"v")
        mid = meeting_store.create(self.conn, title="V", started_at="2026-03-04T10:00:00Z", folder=str(folder))
        meeting_store.set_video(self.conn, mid, file="a.mov", status="kept", keep_until="2026-01-01T00:00:00+00:00")
        return mid, folder

    def test_video_expiry_while_off_moves_to_the_trash(self):
        mid, folder = self._video_meeting()
        self.assertEqual(main.expire_meeting_videos(), 1)
        self.assertEqual(meeting_store.get(self.conn, mid)["video"]["status"], "trashed")
        self.assertTrue((self.root / "Trash" / "a.mov").exists())

    def test_video_expiry_while_on_deletes_for_good(self):
        meeting_shred.update_settings(self.conn, {"enabled": True})
        mid, folder = self._video_meeting()
        self.assertEqual(main.expire_meeting_videos(), 1)
        self.assertEqual(meeting_store.get(self.conn, mid)["video"]["status"], "deleted")
        self.assertFalse((folder / "a.mov").exists())
        self.assertFalse((self.root / "Trash").exists())

    # -- shredding -----------------------------------------------------------

    async def test_shred_removes_raw_content_and_keeps_the_review(self):
        mid = await self._import()
        folder = Path(meeting_store.get(self.conn, mid)["folder"])
        self.assertTrue((folder / "meeting.json").exists())
        recording = meeting_shred.default_recordings_dir(db.DB_PATH) / "p-1"
        recording.mkdir(parents=True)
        (recording / "payload.json").write_text(SECRET)
        meeting_store.apply_corrections(self.conn, mid, [{"from": "zebra", "to": "Zebra"}])
        meeting_store.set_auto_summary(self.conn, mid, f"Gist: {SECRET}", "ok")
        self._review(mid, "2026-03-05T10:00:00+00:00")
        self.conn.execute(
            "INSERT INTO meeting_combined VALUES (?, ?, 's', ?, ?, 'now')",
            (f"{mid},99", json.dumps([mid, 99]), json.dumps({"x": SECRET}), SECRET),
        )

        tomb = meeting_shred.shred(self.conn, mid, reason="manual", **self.paths)
        self.assertFalse(folder.exists())
        self.assertFalse(recording.exists())
        self.assertEqual(tomb["bookmark_labels"], ["Budget slide"])
        self.assertIn("meeting.json", tomb["removed"]["files"])
        self.assertEqual(tomb["removed"]["cloud"], "pending")
        m = meeting_store.get(self.conn, mid)
        for key in ("transcript", "notes_text", "chat_text", "auto_summary"):
            self.assertEqual(m.get(key) or "", "", key)
        self.assertEqual(meeting_store.originals(self.conn, mid)["transcript"], "")
        self.assertEqual(m["summary"], "Agreed the budget. Alex owns the draft.")
        self.assertEqual(m["decisions"], ["Budget approved", "Ship in May"])
        self.assertEqual(m["corrections_applied"], ["zebra → Zebra (1×)"])
        self.assertEqual([p["name"] for p in m["participants"]], ["Alex"])
        self.assertEqual(m["shredded_at"], tomb["shredded_at"])
        self.assertIsNone(self.conn.execute("SELECT 1 FROM meeting_combined").fetchone())
        # The text isn't left in the database file's free pages or WAL.
        data = db.DB_PATH.read_bytes()
        wal = db.DB_PATH.with_name(db.DB_PATH.name + "-wal")
        if wal.exists():
            data += wal.read_bytes()
        self.assertNotIn(b"marmalade", data)
        # A second call is a no-op returning the same tombstone.
        self.assertEqual(meeting_shred.shred(self.conn, mid, **self.paths), tomb)

    async def test_folder_outside_the_meetings_folder_is_left_and_reported(self):
        outside = self.root / "elsewhere"
        outside.mkdir()
        (outside / "transcript.md").write_text(SECRET)
        mid = meeting_store.create(self.conn, title="X", started_at="2026-03-01T10:00:00+00:00",
                                   folder=str(outside), transcript=SECRET)
        tomb = meeting_shred.shred(self.conn, mid, **self.paths)
        self.assertTrue(outside.exists())
        self.assertEqual(tomb["not_removed"], [str(outside)])
        self.assertEqual(meeting_store.get(self.conn, mid)["transcript"], "")

    async def test_file_errors_leave_the_database_untouched(self):
        mid = await self._import()
        with mock.patch.object(meeting_shred.shutil, "rmtree", side_effect=OSError("busy")):
            with self.assertRaises(meeting_shred.ShredError):
                meeting_shred.shred(self.conn, mid, **self.paths)
        self.assertIn(SECRET, meeting_store.get(self.conn, mid)["transcript"])
        self.assertIsNone(meeting_store.get(self.conn, mid)["shredded_at"])

    async def test_run_due_shreds_exactly_what_the_plan_lists(self):
        old = await self._import("p-1")
        new = await self._import("p-2", started="2026-03-20T10:00:00Z")
        self._review(old, "2026-03-05T10:00:00+00:00")
        self._review(new, "2026-03-25T10:00:00+00:00")
        meeting_shred.update_settings(self.conn, {"enabled": True, "days_after_review": 7}, _at("2026-03-01T00:00:00+00:00"))
        now = _at("2026-03-20T00:00:00+00:00")
        due = [i["meeting_id"] for i in meeting_shred.plan(self.conn, now) if i["status"] == "due"]
        self.assertEqual(due, [old])
        self.assertEqual(main.shred_due_meetings(now), [old])
        self.assertEqual(main.shred_due_meetings(now), [])
        self.assertIsNone(meeting_store.get(self.conn, new)["shredded_at"])

    # -- coming back ------------------------------------------------------------

    async def test_shredded_meetings_cannot_come_back(self):
        mid = await self._import("p-1")
        meeting_shred.shred(self.conn, mid, **self.paths)
        meeting_shred.cloud_done(self.conn, ["p-1"])
        # The phone sends it again: nothing is written, the iCloud copy is
        # queued to be stripped again.
        out = await main.import_meeting(main.MeetingImport(
            meeting_id="p-1", revision=5, markdown=SECRET, transcript=_transcript(),
        ))
        self.assertTrue(out["shredded"])
        self.assertEqual(out["meeting_id"], mid)
        self.assertFalse((self.root / "meetings").exists() and any((self.root / "meetings").iterdir()))
        self.assertEqual([p["record_meeting_id"] for p in meeting_shred.cloud_pending(self.conn)], ["p-1"])
        # A folder for it reappearing on disk isn't imported either.
        meetings.file_meeting(self.root / "meetings", meeting_id="p-1", revision=1, markdown="# x",
                              transcript=_transcript())
        self.assertEqual(main.backfill_meetings()["imported"], 0)
        self.assertEqual(meeting_store.get(self.conn, mid)["transcript"], "")

    async def test_cloud_queue(self):
        phone = await self._import("p-1", "iphone")
        mac = await self._import("m-1", "mac", started="2026-05-04T15:30:05Z")
        for mid in (phone, mac):
            meeting_shred.shred(self.conn, mid, **self.paths)
        # Only the iPhone's recording went through iCloud.
        self.assertEqual(meeting_shred.cloud_pending(self.conn),
                         [{"meeting_id": phone, "record_meeting_id": "p-1",
                           "shredded_at": meeting_store.get(self.conn, phone)["shredded_at"]}])
        await main.meeting_shred_cloud_done(main.MeetingCloudStripped(record_meeting_ids=["p-1"]))
        self.assertEqual((await main.meeting_shred_cloud_pending())["meetings"], [])
        self.assertEqual(meeting_store.get(self.conn, phone)["shred"]["removed"]["cloud"], "stripped")

    # -- API -------------------------------------------------------------------

    async def test_api_settings_preview_and_shred_now(self):
        mid = await self._import()
        self._review(mid, "2026-03-05T10:00:00+00:00")
        preview = await main.meeting_shred_preview(enabled=True, days_after_review=60)
        self.assertEqual(preview["settings"]["days_after_review"], 60)
        self.assertEqual(preview["meetings"][0]["status"], "scheduled")  # grace after turning on
        self.assertFalse((await main.meeting_shred_settings())["enabled"])  # preview changed nothing
        out = await main.update_meeting_shred_settings(main.MeetingShredSettings(enabled=True, days_after_review=60))
        self.assertTrue(out["enabled"])
        self.assertEqual(out["unreviewed_min_days"], 30)
        with self.assertRaises(HTTPException):
            await main.shred_meeting_now(mid, main.MeetingShredNow())
        m = await main.shred_meeting_now(mid, main.MeetingShredNow(confirm=True))
        self.assertIsNotNone(m["shredded_at"])
        self.assertEqual((await main.pending_meeting_reviews())["meetings"], [])

    # -- backups -----------------------------------------------------------------

    async def test_backups_are_scrubbed_only_while_shredding_is_on(self):
        await self._import()
        backups = self.root / "backups"
        plain = db.create_backup(backup_dir=backups, prefix="plain")
        self.assertIn(b"marmalade", plain.read_bytes())
        meeting_shred.update_settings(self.conn, {"enabled": True})
        scrubbed = db.create_backup(backup_dir=backups, prefix="scrubbed")
        self.assertNotIn(b"marmalade", scrubbed.read_bytes())
        copy = sqlite3.connect(scrubbed)
        self.assertEqual(copy.execute("SELECT count(*), max(title) FROM meetings").fetchone(), (1, "Weekly sync"))
        copy.close()
        # The live database still has it.
        self.assertEqual(len(meeting_store.list_meetings(self.conn, query="marmalade")), 1)

    async def test_time_machine_exclusions_are_applied_again_every_pass_while_on(self):
        passes, sleeps = [], []

        async def stop_after_two(_seconds):
            sleeps.append(1)
            if len(sleeps) % 2 == 0:
                raise asyncio.CancelledError
        with mock.patch.object(main, "_apply_backup_exclusions", side_effect=lambda on: passes.append(on)), \
                mock.patch.object(main.asyncio, "sleep", stop_after_two):
            with self.assertRaises(asyncio.CancelledError):
                await main._run_meeting_shred_loop()
            self.assertEqual(passes, [])  # off: never
        meeting_shred.update_settings(self.conn, {"enabled": True})
        with mock.patch.object(main, "_apply_backup_exclusions", side_effect=lambda on: passes.append(on)), \
                mock.patch.object(main.asyncio, "sleep", stop_after_two):
            with self.assertRaises(asyncio.CancelledError):
                await main._run_meeting_shred_loop()
        self.assertEqual(passes, [True, True])

    def test_time_machine_exclusions_cover_folders_and_live_database(self):
        paths = meeting_shred.backup_exclusions(Path("/m"), Path("/r"), Path("/d/agenda.db"))
        self.assertEqual([str(p) for p in paths], ["/m", "/r", "/d/agenda.db", "/d/agenda.db-wal", "/d/agenda.db-shm"])
        self.assertEqual(meeting_shred.set_time_machine_exclusions(paths, True), [])  # skipped in tests

    def test_strip_timestamps(self):
        cases = {
            "[0:12:34] Alex agreed": "Alex agreed",
            "Budget (0:02:05) approved [12:34-13:00].": "Budget approved.",
            "Meet at 10:30 on Friday": "Meet at 10:30 on Friday",
            "Ratio 3:2 holds": "Ratio 3:2 holds",
            "Decided (at 1:02:03), see notes": "Decided, see notes",
        }
        for text, want in cases.items():
            self.assertEqual(meeting_shred.strip_timestamps(text), want)


if __name__ == "__main__":
    unittest.main()
