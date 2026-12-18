"""Filing iPhone meeting transcripts: folders on disk, rows in the database."""

import asyncio
import json
import os
from datetime import datetime, timedelta, timezone
import tempfile
import unittest
from pathlib import Path
from unittest import mock

import db
import main
import meetings


def _transcript(title="Weekly sync", started="2026-03-04T15:30:00Z"):
    return {
        "title": title,
        "startedAt": started,
        "durationSeconds": 1830,
        "speakers": [
            {"key": "S1", "label": "Me", "speakingSeconds": 900},
            {"key": "S2", "label": "Alex", "speakingSeconds": 700},
            {"key": "S3", "label": "Speaker 3", "speakingSeconds": 0},
        ],
        "turns": [],
    }


class FileMeetingTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.root = Path(self.temp.name) / "meetings"

    def tearDown(self):
        self.temp.cleanup()

    def test_writes_files_and_refiles_in_place(self):
        audio = Path(self.temp.name) / "a.m4a"
        audio.write_bytes(b"audio")
        first = meetings.file_meeting(
            self.root, meeting_id="m-1", revision=1, markdown="# v1",
            transcript=_transcript(), audio_path=str(audio), audio_ext="m4a",
        )
        folder = Path(first["folder"])
        self.assertTrue(first["created"])
        self.assertTrue(folder.name.endswith("_weekly-sync"))
        self.assertEqual((folder / "transcript.md").read_text(), "# v1")
        self.assertEqual((folder / "audio.m4a").read_bytes(), b"audio")
        meta = json.loads((folder / "meeting.json").read_text())
        self.assertEqual(meta["meetingID"], "m-1")
        self.assertEqual(meta["filing"]["revision"], 1)

        second = meetings.file_meeting(
            self.root, meeting_id="m-1", revision=2, markdown="# v2",
            transcript=_transcript(title="Renamed"),
        )
        self.assertFalse(second["created"])
        self.assertEqual(second["folder"], first["folder"])
        self.assertEqual((folder / "transcript.md").read_text(), "# v2")
        self.assertTrue((folder / "audio.m4a").exists())

        stale = meetings.file_meeting(
            self.root, meeting_id="m-1", revision=1, markdown="# old",
            transcript=_transcript(),
        )
        self.assertTrue(stale["skipped"])
        self.assertEqual((folder / "transcript.md").read_text(), "# v2")

    def test_same_title_same_day_gets_suffix(self):
        a = meetings.file_meeting(self.root, meeting_id="a", revision=1, markdown="a", transcript=_transcript())
        b = meetings.file_meeting(self.root, meeting_id="b", revision=1, markdown="b", transcript=_transcript())
        self.assertNotEqual(a["folder"], b["folder"])
        self.assertTrue(b["folder"].endswith("-2"))

    def test_rejects_path_like_ids_and_odd_extensions(self):
        with self.assertRaises(ValueError):
            meetings.file_meeting(self.root, meeting_id="../x", revision=1, markdown="", transcript={})
        audio = Path(self.temp.name) / "a.bin"
        audio.write_bytes(b"x")
        result = meetings.file_meeting(
            self.root, meeting_id="c", revision=1, markdown="", transcript=_transcript(),
            audio_path=str(audio), audio_ext="../../evil",
        )
        self.assertIn("audio.m4a", result["files"])

    def test_store_fields_formats_turns_and_people(self):
        t = _transcript()
        t["turns"] = [
            {"speakerKey": "S1", "start": 0, "end": 4, "text": "Shall we start?"},
            {"speakerKey": "S2", "start": 65, "end": 70, "text": "Yes, the survey first."},
        ]
        t["attendees"] = ["Alex", "Sam"]
        fields = meetings.store_fields(t, "/x/2026-03-04_weekly-sync", ["transcript.md"])
        self.assertEqual(fields["title"], "Weekly sync")
        self.assertEqual(
            fields["transcript"],
            "[0:00:00] Me: Shall we start?\n[0:01:05] Alex: Yes, the survey first.",
        )
        names = [p["name"] for p in fields["participants"]]
        self.assertEqual(names, ["Me", "Alex", "Speaker 3", "Sam"])
        self.assertEqual(fields["participants"][1]["words"], 4)


class MeetingImportEndpointTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.path = Path(self.temp.name) / "agenda.db"
        self.old_path = db.DB_PATH
        self.old_conn = db._conn
        db.DB_PATH = self.path
        db._conn = db._connect(self.path)
        db.init_schema()
        self.conn = db.get_conn()
        self.old_env = os.environ.get("AGENDA_MEETINGS_DIR")
        os.environ["AGENDA_MEETINGS_DIR"] = str(Path(self.temp.name) / "default")

    async def asyncTearDown(self):
        self.conn.close()
        db._conn = self.old_conn
        db.DB_PATH = self.old_path
        if self.old_env is None:
            os.environ.pop("AGENDA_MEETINGS_DIR", None)
        else:
            os.environ["AGENDA_MEETINGS_DIR"] = self.old_env
        self.temp.cleanup()

    async def _drain(self):
        while main._meeting_tasks:
            await asyncio.gather(*list(main._meeting_tasks))

    async def test_import_stores_meeting_tags_project_and_notes_once(self):
        project = await main.create_project(main.ProjectCreate(name="Survey", category="side_project"))
        stable = self.conn.execute(
            "SELECT stable_uuid FROM projects WHERE id = ?", (project["id"],)
        ).fetchone()["stable_uuid"]
        transcript = _transcript()
        transcript["turns"] = [{"speakerKey": "S2", "start": 1, "end": 3, "text": "Survey wave two."}]
        body = main.MeetingImport(
            meeting_id="m-42", project_stable_id=stable, revision=1,
            markdown="# Weekly sync", transcript=transcript,
        )
        with mock.patch.dict(main._local_ai_availability, {"status": "unavailable"}):
            result = await main.import_meeting(body)
            await self._drain()
        self.assertTrue(result["created"])
        self.assertEqual(result["project_id"], project["id"])
        self.assertTrue(result["folder"].startswith(str(Path(self.temp.name) / "default" / "2026-03-04_weekly-sync")))
        meeting = await main.get_meeting(result["meeting_id"])
        self.assertEqual(meeting["source"], "iphone")
        self.assertIn("Alex: Survey wave two.", meeting["transcript"])
        self.assertEqual([p["project_id"] for p in meeting["projects"]], [project["id"]])
        notes = json.loads(self.conn.execute(
            "SELECT notes FROM projects WHERE id = ?", (project["id"],)
        ).fetchone()["notes"])
        self.assertEqual(len(notes), 1)
        self.assertIn("Meeting filed: Weekly sync", notes[0]["text"])
        self.assertIn(f"M{result['meeting_id']}", notes[0]["text"])

        body.revision = 2
        body.transcript["title"] = "Weekly sync (edited)"
        with mock.patch.dict(main._local_ai_availability, {"status": "unavailable"}):
            again = await main.import_meeting(body)
            await self._drain()
        self.assertFalse(again["created"])
        self.assertEqual(again["meeting_id"], result["meeting_id"])
        self.assertEqual((await main.get_meeting(result["meeting_id"]))["title"], "Weekly sync (edited)")
        notes = json.loads(self.conn.execute(
            "SELECT notes FROM projects WHERE id = ?", (project["id"],)
        ).fetchone()["notes"])
        self.assertEqual(len(notes), 1)

    async def test_import_tags_every_project_chosen_on_the_phone(self):
        ids, stables = [], []
        for name in ("Survey", "Panel", "Archive"):
            project = await main.create_project(main.ProjectCreate(name=name, category="side_project"))
            ids.append(project["id"])
            stables.append(self.conn.execute(
                "SELECT stable_uuid FROM projects WHERE id = ?", (project["id"],)
            ).fetchone()["stable_uuid"])
        transcript = _transcript()
        transcript["projectStableID"] = stables[0]
        transcript["moreProjectStableIDs"] = [stables[1], "unknown-project"]
        body = main.MeetingImport(
            meeting_id="m-several", project_stable_id=stables[0], revision=1,
            markdown="# Weekly sync", transcript=transcript,
        )
        with mock.patch.dict(main._local_ai_availability, {"status": "unavailable"}):
            result = await main.import_meeting(body)
            await self._drain()
        meeting = await main.get_meeting(result["meeting_id"])
        tagged = {p["project_id"] for p in meeting["projects"] if p["status"] == "tagged"}
        self.assertEqual(tagged, {ids[0], ids[1]})
        # Each tagged project gets the filed note.
        for project_id in ids[:2]:
            notes = json.loads(self.conn.execute(
                "SELECT notes FROM projects WHERE id = ?", (project_id,)
            ).fetchone()["notes"])
            self.assertIn("Meeting filed: Weekly sync", notes[0]["text"])

        # Removed on the Mac, then a third project added on the phone and
        # the meeting sent again: the new one is tagged, the removal stays.
        main.meeting_store.set_tag(self.conn, result["meeting_id"], ids[1], "dismissed")
        body.revision = 2
        body.transcript["moreProjectStableIDs"] = [stables[1], stables[2]]
        with mock.patch.dict(main._local_ai_availability, {"status": "unavailable"}):
            await main.import_meeting(body)
            await self._drain()
        statuses = {
            r["project_id"]: r["status"]
            for r in self.conn.execute(
                "SELECT project_id, status FROM meeting_projects WHERE meeting_id = ?", (result["meeting_id"],)
            )
        }
        self.assertEqual(statuses[ids[0]], "tagged")
        self.assertEqual(statuses[ids[1]], "dismissed")
        self.assertEqual(statuses[ids[2]], "tagged")

    async def test_mac_recording_files_by_local_project_id(self):
        project = await main.create_project(main.ProjectCreate(name="Survey", category="side_project"))
        stable = self.conn.execute(
            "SELECT stable_uuid FROM projects WHERE id = ?", (project["id"],)
        ).fetchone()["stable_uuid"]
        transcript = _transcript()
        transcript["bookmarks"] = [{"id": "b1", "label": "Screen share", "time": 75.0}]
        body = main.MeetingImport(
            meeting_id="mac-1", project_id=project["id"], source="mac", revision=1,
            markdown="# Weekly sync", transcript=transcript,
        )
        with mock.patch.dict(main._local_ai_availability, {"status": "unavailable"}):
            result = await main.import_meeting(body)
            await self._drain()
        self.assertEqual(result["project_id"], project["id"])
        meeting = await main.get_meeting(result["meeting_id"])
        self.assertEqual(meeting["source"], "mac")
        self.assertEqual(meeting["bookmarks"], [{"seconds": 75.0, "at": "[0:01:15]", "label": "Screen share"}])
        self.assertEqual([p["project_id"] for p in meeting["projects"]], [project["id"]])
        # meeting.json keeps the stable id, so a backfill finds the project.
        meta = json.loads((Path(result["folder"]) / "meeting.json").read_text())
        self.assertEqual(meta["projectStableID"], stable)

    async def test_recordings_joined_on_two_devices_are_linked(self):
        phone = _transcript(title="Weekly sync")
        phone["sessionID"] = "session-1"
        # The Mac joined 20 minutes late: too little time overlap to link
        # by time alone, but the shared session links them.
        mac = _transcript(title="Weekly sync", started="2026-03-04T15:50:00Z")
        mac["durationSeconds"] = 300
        mac["sessionID"] = "session-1"
        lone = _transcript(title="Later", started="2026-03-04T18:00:00Z")
        ids = []
        with mock.patch.dict(main._local_ai_availability, {"status": "unavailable"}):
            for external, source, transcript in (("p-1", "iphone", phone), ("m-1", "mac", mac), ("l-1", "iphone", lone)):
                result = await main.import_meeting(main.MeetingImport(
                    meeting_id=external, source=source, revision=1, markdown="# x", transcript=transcript,
                ))
                ids.append(result["meeting_id"])
            await self._drain()
        first = await main.get_meeting(ids[0])
        self.assertEqual(first["session_id"], "session-1")
        self.assertEqual(first["overlaps"], [ids[1]])
        self.assertEqual((await main.get_meeting(ids[1]))["overlaps"], [ids[0]])
        self.assertEqual((await main.get_meeting(ids[2]))["overlaps"], [])

    async def test_a_sensitive_shared_meeting_is_marked_sensitive_when_filed(self):
        shared = _transcript(title="Budget (Blake’s recording)")
        shared.update(recordedOn="shared", sharedBy="Blake", sharedSensitivity="sensitive")
        plain = _transcript(title="Standup", started="2026-03-04T18:00:00Z")
        with mock.patch.dict(main._local_ai_availability, {"status": "unavailable"}):
            marked = await main.import_meeting(main.MeetingImport(
                meeting_id="s-1", source="iphone", revision=1, markdown="# x", transcript=shared,
            ))
            other = await main.import_meeting(main.MeetingImport(
                meeting_id="s-2", source="iphone", revision=1, markdown="# x", transcript=plain,
            ))
            await self._drain()
        rows = dict(self.conn.execute(
            "SELECT id, sensitive_at FROM meetings WHERE id IN (?, ?)", (marked["meeting_id"], other["meeting_id"])
        ).fetchall())
        self.assertIsNotNone(rows[marked["meeting_id"]])
        self.assertIsNone(rows[other["meeting_id"]])

    async def test_trashed_meetings_are_hidden_restorable_and_removed_after_30_days(self):
        with mock.patch.dict(main._local_ai_availability, {"status": "unavailable"}):
            result = await main.import_meeting(main.MeetingImport(
                meeting_id="p-9", source="iphone", revision=1, markdown="# x",
                transcript=_transcript(title="Pocket recording"),
            ))
            await self._drain()
        mid = result["meeting_id"]
        folder = Path((await main.get_meeting(mid))["folder"])
        self.assertTrue(folder.is_dir())

        await main.trash_meeting(mid)
        self.assertEqual((await main.list_meetings())["meetings"], [])
        self.assertEqual((await main.pending_meeting_reviews())["meetings"], [])
        trash = (await main.meeting_trash())["meetings"]
        self.assertEqual([t["id"] for t in trash], [mid])
        self.assertEqual(trash[0]["days_left"], 30)

        await main.restore_meeting(mid)
        self.assertEqual([m["id"] for m in (await main.list_meetings())["meetings"]], [mid])
        self.assertEqual((await main.meeting_trash())["meetings"], [])

        await main.trash_meeting(mid)
        bin_dir = Path(self.temp.name) / "Trash"
        with mock.patch.dict(os.environ, {"AGENDA_TRASH_DIR": str(bin_dir)}):
            self.assertEqual(main.purge_trashed_meetings(), 0)
            later = datetime.now(timezone.utc) + timedelta(days=31)
            self.assertEqual(main.purge_trashed_meetings(now=later), 1)
        self.assertFalse(folder.exists())
        self.assertTrue((bin_dir / folder.name).is_dir())
        self.assertEqual((await main.meeting_trash())["meetings"], [])

    async def test_meetings_to_review_list_each_meeting_once_with_a_prompt(self):
        ids = []
        with mock.patch.dict(main._local_ai_availability, {"status": "unavailable"}):
            for external, source, started in (
                ("p-1", "iphone", "2026-03-04T15:30:00Z"),
                ("m-1", "mac", "2026-03-04T15:30:05Z"),
                ("p-2", "iphone", "2026-03-05T09:00:00Z"),
            ):
                result = await main.import_meeting(main.MeetingImport(
                    meeting_id=external, source=source, revision=1, markdown="# x",
                    transcript=_transcript(title=f"Sync {external}", started=started),
                ))
                ids.append(result["meeting_id"])
            await self._drain()
        pending = (await main.pending_meeting_reviews())["meetings"]
        self.assertEqual([p["meeting_ids"] for p in pending], [[ids[2]], sorted(ids[:2])])
        self.assertEqual(pending[1]["sources"], ["iPhone", "Mac"])
        prompt = pending[0]["prompt"]
        self.assertIn(f"M{ids[2]}", prompt)
        self.assertIn(f"start_meeting_review with meeting_id {ids[2]}", prompt)

        # Reviewing one recording reviews the meeting.
        await main.update_meeting(ids[1], main.MeetingReview(review_status="reviewed"))
        pending = (await main.pending_meeting_reviews())["meetings"]
        self.assertEqual([p["meeting_ids"] for p in pending], [[ids[2]]])

    async def test_recordings_of_one_meeting_are_combined_once(self):
        phone = _transcript(title="Weekly sync")
        mac = _transcript(title="Weekly sync", started="2026-03-04T15:30:05Z")
        ids = []
        with mock.patch.dict(main._local_ai_availability, {"status": "unavailable"}):
            for external, source, transcript in (("p-1", "iphone", phone), ("m-1", "mac", mac)):
                result = await main.import_meeting(main.MeetingImport(
                    meeting_id=external, source=source, revision=1, markdown="# x", transcript=transcript,
                ))
                ids.append(result["meeting_id"])
            await self._drain()
        groups = (await main.pending_meeting_combines())["groups"]
        self.assertEqual(len(groups), 1)
        group = groups[0]
        self.assertEqual(group["meeting_ids"], sorted(ids))
        self.assertEqual({r["device"] for r in group["recordings"]}, {"iPhone", "Mac"})
        self.assertTrue(all(Path(r["meeting_json"]).is_file() for r in group["recordings"]))
        self.assertNotIn("combined", await main.get_meeting(ids[0]))

        combined = {
            "recordings": [{"recordingID": "p-1", "device": "iPhone", "primary": True}],
            "agreement": 0.9,
            "passages": [
                {"id": "P1", "start": 12.0, "speakerKey": "S1", "status": "open",
                 "readings": [{"device": "iPhone", "text": "cross"}, {"device": "Mac", "text": "crossed"}]},
                {"id": "P2", "start": 20.0, "speakerKey": "S1", "status": "settled", "readings": []},
            ],
        }
        await main.save_meeting_combine(group["key"], main.MeetingCombineResult(
            stamp=group["stamp"], combined=combined, markdown="# Weekly sync (combined)",
        ))
        self.assertEqual((await main.pending_meeting_combines())["groups"], [])
        shown = (await main.get_meeting(ids[1]))["combined"]
        self.assertEqual(shown["primary_meeting_id"], ids[0])
        self.assertTrue(shown["current"])
        self.assertEqual(shown["settled"], 1)
        self.assertEqual(shown["open_questions"][0]["readings"], {"iPhone": "cross", "Mac": "crossed"})

        # Filing a recording again makes the combined transcript stale.
        with mock.patch.dict(main._local_ai_availability, {"status": "unavailable"}):
            await main.import_meeting(main.MeetingImport(
                meeting_id="m-1", source="mac", revision=2, markdown="# y", transcript=mac,
            ))
            await self._drain()
        self.assertEqual(len((await main.pending_meeting_combines())["groups"]), 1)
        self.assertFalse((await main.get_meeting(ids[0]))["combined"]["current"])
        with self.assertRaises(main.HTTPException):
            await main.save_meeting_combine("999,1000", main.MeetingCombineResult(
                stamp="x", combined={}, markdown="",
            ))

    async def test_a_shared_recording_is_named_after_its_person_not_a_device(self):
        # Shared meetings (D2): another person's transcript arrives through
        # this user's iPhone, but it isn't one of their devices.
        own = {**_transcript(title="Weekly sync"), "sessionID": "s-1", "recordedOn": "iphone"}
        theirs = {**_transcript(title="Weekly sync (Blake\u2019s recording)", started="2026-03-04T15:30:02Z"),
                  "sessionID": "s-1", "recordedOn": "shared", "sharedBy": "Blake"}
        unnamed = {**_transcript(title="Weekly sync (shared)", started="2026-03-04T15:30:03Z"),
                   "sessionID": "s-1", "recordedOn": "shared"}
        with mock.patch.dict(main._local_ai_availability, {"status": "unavailable"}):
            for external, transcript in (("p-1", own), ("p-2", theirs), ("p-3", unnamed)):
                await main.import_meeting(main.MeetingImport(
                    meeting_id=external, source="iphone", revision=1, markdown="# x", transcript=transcript,
                ))
            await self._drain()
        groups = (await main.pending_meeting_combines())["groups"]
        self.assertEqual(len(groups), 1)
        self.assertEqual(sorted(r["device"] for r in groups[0]["recordings"]),
                         ["Blake\u2019s recording", "Shared recording", "iPhone"])

    async def test_a_dropped_zoom_folder_stays_out_of_combining(self):
        # An iPhone and a Mac recorded the meeting, and its Zoom folder was
        # dropped on the board too; later, a second iPhone recording
        # overlaps only the (longer) Zoom recording.
        phone = _transcript(title="Weekly sync")
        mac = _transcript(title="Weekly sync", started="2026-03-04T15:30:05Z")
        later = _transcript(title="Next one", started="2026-03-04T16:10:00Z")
        ids = []
        with mock.patch.dict(main._local_ai_availability, {"status": "unavailable"}):
            for external, source, transcript in (("p-1", "iphone", phone), ("m-1", "mac", mac), ("p-2", "iphone", later)):
                result = await main.import_meeting(main.MeetingImport(
                    meeting_id=external, source=source, revision=1, markdown="# x", transcript=transcript,
                ))
                ids.append(result["meeting_id"])
            await self._drain()
        zoom = main.meeting_store.create(
            self.conn, title="Weekly sync (Zoom)", started_at="2026-03-04T15:29:00Z",
            duration_seconds=5400, source="files", transcript="Me: hello",
        )
        self.conn.commit()
        groups = (await main.pending_meeting_combines())["groups"]
        # The device recordings are combined once; the Zoom recording isn't
        # a device recording, and doesn't link the later iPhone recording
        # to the earlier ones.
        self.assertEqual([g["meeting_ids"] for g in groups], [sorted(ids[:2])])
        self.assertNotIn(zoom, [r["meeting_id"] for g in groups for r in g["recordings"]])
        shown = await main.get_meeting(zoom)
        self.assertNotIn("combined", shown)
        self.assertEqual(sorted(shown["overlaps"]), sorted(ids))
        # Reviewing goes through the Zoom recording, listed once.
        pending = (await main.pending_meeting_reviews())["meetings"]
        self.assertEqual(len(pending), 1)
        self.assertEqual(pending[0]["meeting_id"], zoom)
        self.assertEqual(sorted(pending[0]["meeting_ids"]), sorted(ids + [zoom]))

    async def test_dropped_zoom_audio_is_transcribed_then_combined(self):
        # The phone recorded the meeting; Zoom's local recording (audio and
        # video, no captions) was dropped on the board by its loose files,
        # so its date is the audio file's modification time (the end).
        phone = _transcript(title="Weekly sync")
        with mock.patch.dict(main._local_ai_availability, {"status": "unavailable"}):
            result = await main.import_meeting(main.MeetingImport(
                meeting_id="p-1", source="iphone", revision=1, markdown="# x", transcript=phone,
            ))
            await self._drain()
        folder = Path(self.temp.name) / "drop"
        folder.mkdir()
        (folder / "audio1790540693.m4a").write_bytes(b"x" * 50)
        (folder / "video1790540693.mp4").write_bytes(b"x" * 500)
        ended = "2026-03-04T16:00:35+00:00"
        zoom = main.meeting_store.create(
            self.conn, title="audio1790540693", started_at=ended, duration_seconds=0,
            source="files", transcript="", folder=str(folder),
            files=[{"path": "audio1790540693.m4a", "kind": "media", "size": 50}],
        )
        self.conn.execute("UPDATE meetings SET created_at = ? WHERE id = ?", ("2026-03-04T16:05:00+00:00", zoom))
        self.conn.commit()
        # Not a recording to combine until it has a transcript.
        self.assertEqual((await main.pending_meeting_combines())["groups"], [])
        pending = (await main.pending_meeting_transcriptions())["meetings"]
        self.assertEqual([p["meeting_id"] for p in pending], [zoom])
        self.assertEqual(pending[0]["recorded_on"], "zoom")
        self.assertTrue(pending[0]["audio"].endswith("audio1790540693.m4a"))  # audio, not the video

        helper_output = {
            **_transcript(title="ignored", started="2030-01-01T00:00:00Z"),
            "durationSeconds": 0,  # the helper isn't told a drop's length
            "recordedOn": "mac",
            "sessionID": "not-this-one",
            "turns": [{"speakerKey": "S1", "start": 7, "end": 9, "text": "Shall we start?"},
                      {"speakerKey": "S2", "start": 1830, "end": 1835, "text": "Bye."}],
        }
        with mock.patch.dict(main._local_ai_availability, {"status": "unavailable"}):
            await main.save_meeting_transcription(zoom, main.MeetingTranscriptionResult(
                transcript=helper_output, markdown="# Weekly sync",
            ))
            await self._drain()
        meta = json.loads((folder / "meeting.json").read_text())
        self.assertEqual(meta["recordedOn"], "zoom")
        self.assertEqual(meta["audioFile"], "audio1790540693.m4a")
        self.assertEqual(meta["title"], "audio1790540693")
        self.assertNotIn("sessionID", meta)
        self.assertEqual(meta["startedAt"], "2026-03-04T15:30:00Z")  # end time minus duration
        self.assertEqual(meta["durationSeconds"], 1835)
        shown = await main.get_meeting(zoom)
        self.assertIn("[0:00:07] Me: Shall we start?", shown["transcript"])
        self.assertEqual((await main.pending_meeting_transcriptions())["meetings"], [])
        with self.assertRaises(main.HTTPException):
            await main.save_meeting_transcription(zoom, main.MeetingTranscriptionResult(transcript=helper_output))

        groups = (await main.pending_meeting_combines())["groups"]
        self.assertEqual(len(groups), 1)
        self.assertEqual(groups[0]["meeting_ids"], sorted([result["meeting_id"], zoom]))
        by_id = {r["meeting_id"]: r for r in groups[0]["recordings"]}
        self.assertEqual(by_id[zoom]["device"], "Zoom")
        self.assertTrue(by_id[zoom]["audio"].endswith("audio1790540693.m4a"))
        # Backfill doesn't import the drop's meeting.json a second time.
        self.assertEqual(main.backfill_meetings(Path(self.temp.name))["imported"], 0)

    async def test_a_zoom_drop_of_a_reviewed_meeting_is_reviewed_too(self):
        # The phone's recording was reviewed; the meeting's Zoom recording was
        # dropped afterwards (loose files: dated by the audio's end time, so
        # it links to the phone's only once transcribed).
        phone = _transcript(title="Weekly sync")
        with mock.patch.dict(main._local_ai_availability, {"status": "unavailable"}):
            result = await main.import_meeting(main.MeetingImport(
                meeting_id="p-1", source="iphone", revision=1, markdown="# x", transcript=phone,
            ))
            await self._drain()
        phone_id = result["meeting_id"]
        await main.update_meeting(phone_id, main.MeetingReview(review_status="reviewed"))
        self.assertEqual((await main.pending_meeting_reviews())["meetings"], [])

        folder = Path(self.temp.name) / "drop"
        folder.mkdir()
        (folder / "audio1790540693.m4a").write_bytes(b"x" * 50)
        zoom = main.meeting_store.create(
            self.conn, title="audio1790540693", started_at="2026-03-04T16:00:35+00:00",
            duration_seconds=0, source="files", transcript="", folder=str(folder),
            files=[{"path": "audio1790540693.m4a", "kind": "media", "size": 50}],
        )
        self.conn.execute("UPDATE meetings SET created_at = ? WHERE id = ?", ("2026-03-04T16:05:00+00:00", zoom))
        self.conn.commit()
        # Waiting for its transcript, it isn't up for review yet.
        self.assertEqual((await main.pending_meeting_reviews())["meetings"], [])

        with mock.patch.dict(main._local_ai_availability, {"status": "unavailable"}):
            await main.save_meeting_transcription(zoom, main.MeetingTranscriptionResult(
                transcript={**_transcript(), "durationSeconds": 0, "recordedOn": "zoom",
                            "turns": [{"speakerKey": "S1", "start": 7, "end": 1835, "text": "Hi."}]},
                markdown="# Weekly sync",
            ))
            await self._drain()
        self.assertEqual((await main.get_meeting(zoom))["overlaps"], [phone_id])
        # Its meeting was reviewed (as the phone's recording), so it was too.
        self.assertEqual((await main.pending_meeting_reviews())["meetings"], [])
        shown = await main.get_meeting(zoom)
        self.assertEqual(shown["review_status"], "reviewed")
        self.assertEqual(shown["reviewed_with"], phone_id)
        self.assertIsNotNone(shown["reviewed_at"])
        unreviewed = (await main.list_meetings(review_status="new"))["meetings"]
        self.assertEqual(unreviewed, [])
        reviewed = (await main.list_meetings(review_status="reviewed"))["meetings"]
        self.assertEqual(sorted(m["id"] for m in reviewed), sorted([phone_id, zoom]))
        listed = {m["id"]: m for m in (await main.list_meetings())["meetings"]}
        self.assertEqual(listed[zoom]["review_status"], "reviewed")
        self.assertNotIn("reviewed_with", listed[phone_id])
        # Nothing was written to the Zoom recording's row.
        row = self.conn.execute("SELECT review_status FROM meetings WHERE id = ?", (zoom,)).fetchone()
        self.assertEqual(row["review_status"], "new")

        # Un-reviewing the meeting puts it back, once, through the Zoom recording.
        await main.update_meeting(phone_id, main.MeetingReview(review_status="new"))
        pending = (await main.pending_meeting_reviews())["meetings"]
        self.assertEqual([p["meeting_ids"] for p in pending], [sorted([phone_id, zoom])])
        self.assertEqual(pending[0]["meeting_id"], zoom)
        self.assertEqual((await main.get_meeting(zoom))["review_status"], "new")
        self.assertEqual(len((await main.list_meetings(review_status="new"))["meetings"]), 2)

    async def test_unknown_project_is_stored_untagged(self):
        body = main.MeetingImport(
            meeting_id="m-9", project_stable_id="not-a-project", revision=1,
            markdown="# x", transcript=_transcript(),
        )
        with mock.patch.dict(main._local_ai_availability, {"status": "unavailable"}):
            result = await main.import_meeting(body)
            await self._drain()
        self.assertIsNone(result["project_id"])
        self.assertTrue(result["folder"].startswith(str(Path(self.temp.name) / "default")))
        self.assertIsNotNone(result["meeting_id"])


if __name__ == "__main__":
    unittest.main()
