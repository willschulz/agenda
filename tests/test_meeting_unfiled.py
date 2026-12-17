"""Recordings that never became a meeting (meeting_unfiled.py)."""

import asyncio
import json
import os
import tempfile
import time
import unittest
from datetime import datetime, timedelta, timezone
from pathlib import Path
from unittest import mock

from fastapi import HTTPException

import db
import main
import meeting_crypto_trial
import meeting_shred
import meeting_store
import meeting_unfiled

SECRET = "the walrus code is persimmon"
AUDIO = b"RIFF" + b"\x01\x02" * 2000 + SECRET.encode()


def _meta(rid, state, **extra):
    return {
        "id": rid,
        "title": extra.pop("title", "Budget call"),
        "startedAt": "2026-03-04T15:30:00Z",
        "durationSeconds": 642.5,
        "mode": "group",
        "attendees": ["Alex", "Sam"],
        "bookmarks": [{"time": 12.0, "label": "Numbers"}],
        "notes": "typed notes",
        "state": state,
        "revision": 0,
        "sessionID": "S-1",
        **extra,
    }


class UnfiledRecordingTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.root = Path(self.temp.name)
        self.old_path, self.old_conn = db.DB_PATH, db._conn
        db.DB_PATH = self.root / "agenda.db"
        db._conn = db._connect(db.DB_PATH)
        db.init_schema()
        self.conn = db.get_conn()
        self.env = mock.patch.dict(os.environ, {
            "AGENDA_MEETINGS_DIR": str(self.root / "filed-meetings"),
            "AGENDA_TRASH_DIR": str(self.root / "Trash"),
            "AGENDA_SKIP_TMUTIL": "1",
        })
        self.env.start()
        self.ai = mock.patch.dict(main._local_ai_availability, {"status": "unavailable"})
        self.ai.start()
        self.rec = meeting_shred.default_recordings_dir(db.DB_PATH)
        self.rec.mkdir(parents=True)

    async def asyncTearDown(self):
        self.ai.stop()
        self.env.stop()
        while main._meeting_tasks:
            await asyncio.gather(*list(main._meeting_tasks), return_exceptions=True)
        self.conn.close()
        db._conn, db.DB_PATH = self.old_conn, self.old_path
        self.temp.cleanup()

    # -- helpers -------------------------------------------------------------

    def _recording(self, rid, state="failed", *, age_days=40, meta=True, files=None, **extra):
        """A recorder working folder as the Mac app leaves it."""
        folder = self.rec / rid
        folder.mkdir()
        if files is None:
            files = {"recording.wav": AUDIO, "payload.json": json.dumps({"markdown": SECRET}).encode()}
        for name, data in files.items():
            (folder / name).write_bytes(data)
        if meta:
            extra.setdefault("problem", "The speech model stopped." if state == "failed" else None)
            (folder / "recording.json").write_text(json.dumps(_meta(rid, state, **extra)))
        self._age(folder, age_days)
        return folder

    def _age(self, path, days):
        when = time.time() - days * 86400
        for p in [path, *path.rglob("*")] if path.is_dir() else [path]:
            os.utime(p, (when, when))

    def _items(self):
        return {i["name"]: i for i in meeting_unfiled.plan(self.conn, self.rec)}

    def _on(self):
        meeting_shred.update_settings(self.conn, {"enabled": True})
        # Past the arming grace period.
        self.conn.execute("UPDATE meeting_shred_settings SET armed_at = '2020-01-01T00:00:00+00:00'")

    async def _drain(self):
        while main._meeting_tasks:
            await asyncio.gather(*list(main._meeting_tasks), return_exceptions=True)

    # -- every orphan path is found -------------------------------------------

    def test_failed_transcription_is_listed_with_its_problem(self):
        self._recording("r-failed", "failed")
        item = self._items()["r-failed"]
        self.assertEqual(item["kind"], "failed")
        self.assertEqual(item["problem"], "The speech model stopped.")
        self.assertTrue(item["can_retry"])
        self.assertTrue(item["can_file"])
        self.assertEqual(item["title"], "Budget call")
        self.assertEqual(item["duration_seconds"], 642.5)
        self.assertNotIn(SECRET, json.dumps(item))  # listing never reads content

    def test_quit_or_crash_mid_recording(self):
        self._recording("r-crash", "recording")
        self.assertEqual(self._items()["r-crash"]["kind"], "interrupted")

    def test_recording_in_progress_is_never_listed_or_shredded(self):
        self._on()
        self._recording("r-live", "recording", age_days=0)
        self._recording("r-busy", "processing", age_days=0.5)
        self.assertEqual(self._items(), {})
        self.assertEqual(meeting_unfiled.run_due(self.conn, self.rec), [])
        with self.assertRaises(ValueError):
            meeting_unfiled.shred(self.conn, self.rec, "r-live")
        self.assertTrue((self.rec / "r-live" / "recording.wav").exists())

    def test_recovered_but_never_transcribed(self):
        self._recording("r-stalled", "recorded")
        self._recording("r-stuck", "processing")
        items = self._items()
        self.assertEqual(items["r-stalled"]["kind"], "stalled")
        self.assertEqual(items["r-stuck"]["kind"], "stalled")

    def test_stopped_before_its_details_were_saved(self):
        # Agenda stopped between the microphone starting and recording.json
        # being written: the recorder can't list it at all.
        self._recording("r-nometa", meta=False)
        item = self._items()["r-nometa"]
        self.assertEqual(item["kind"], "unknown")
        self.assertFalse(item["can_retry"])  # nothing to transcribe it with
        self.assertTrue(item["can_file"])

    def test_partial_and_temporary_files_count(self):
        # A compression cut short, a half-written payload: still raw content.
        self._recording("r-partial", "failed", files={"audio.m4a": AUDIO[:100], ".tmp-x.json": b"{"})
        item = self._items()["r-partial"]
        self.assertEqual(sorted(item["files"]), [".tmp-x.json", "audio.m4a", "recording.json"])
        self.assertFalse(item["can_retry"])  # no WAV left to transcribe
        self.assertTrue(item["can_file"])

    def test_meeting_removed_leaves_its_working_folder(self):
        # DELETE /api/meetings/{id} removes the row and leaves files.
        self._recording("r-removed", "filed", files={"payload.json": SECRET.encode()})
        item = self._items()["r-removed"]
        self.assertEqual(item["kind"], "removed")
        self.assertFalse(item["can_file"])
        self.assertFalse(item["can_retry"])

    def test_interrupted_voice_sample(self):
        clip = self.rec / "enrollment.wav"
        clip.write_bytes(AUDIO)
        self.assertEqual(self._items(), {})  # may still be recording
        self._age(clip, 1)
        self.assertEqual(self._items()["enrollment.wav"]["kind"], "voice_sample")
        (self.rec / "voice-profile.json").write_text("{}")  # not audio: never listed
        self.assertEqual(list(self._items()), ["enrollment.wav"])

    def test_call_audio_beside_the_microphone_is_covered(self):
        # This Mac's audio for a call is written into the same folder.
        folder = self._recording("r-call", "failed", files={
            "recording.wav": AUDIO, "system-audio.wav": AUDIO, "system-artifacts.json": SECRET.encode(),
        })
        self._on()
        self.assertEqual(meeting_unfiled.run_due(self.conn, self.rec), ["r-call"])
        self.assertFalse(folder.exists())

    def test_folders_of_meetings_and_empty_folders_are_not_listed(self):
        self._recording("r-filed", "filed")
        meeting_store.create(self.conn, title="Filed", started_at="2026-03-04T10:00:00Z",
                             external_id="r-filed", source="mac")
        (self.rec / "r-empty").mkdir()
        # A filed meeting's own folder (meetings folder set to this one).
        self._recording("2026-03-04_weekly", meta=False, files={"meeting.json": b"{}", "audio.m4a": AUDIO})
        self.assertEqual(self._items(), {})
        with self.assertRaises(KeyError):
            meeting_unfiled.shred(self.conn, self.rec, "r-filed")

    # -- when they go ------------------------------------------------------------

    def test_kept_while_shredding_is_off(self):
        self._recording("r-old", "failed", age_days=400)
        self.assertEqual(self._items()["r-old"]["status"], "off")
        self.assertEqual(meeting_unfiled.run_due(self.conn, self.rec), [])
        self.assertTrue((self.rec / "r-old").exists())

    def test_shredded_after_keep_days_while_on(self):
        self._on()
        self._recording("r-new", "failed", age_days=meeting_unfiled.UNFILED_KEEP_DAYS - 2)
        self._recording("r-old", "failed", age_days=meeting_unfiled.UNFILED_KEEP_DAYS + 1)
        items = self._items()
        self.assertEqual(items["r-new"]["status"], "scheduled")
        self.assertEqual(items["r-old"]["status"], "due")
        self.assertEqual(main.shred_due_meetings(), [])  # no meetings, but the loop shreds unfiled ones
        self.assertFalse((self.rec / "r-old").exists())
        self.assertTrue((self.rec / "r-new").exists())

    def test_a_longer_review_retention_keeps_them_longer(self):
        meeting_shred.update_settings(self.conn, {"enabled": True, "days_after_review": 90})
        self.conn.execute("UPDATE meeting_shred_settings SET armed_at = '2020-01-01T00:00:00+00:00'")
        self._recording("r-60", "failed", age_days=60)
        self.assertEqual(self._items()["r-60"]["status"], "scheduled")
        self.assertEqual(self._items()["r-60"]["keep_days"], 90)

    def test_nothing_goes_within_the_grace_period_after_turning_on(self):
        meeting_shred.update_settings(self.conn, {"enabled": True})
        self._recording("r-old", "failed", age_days=400)
        self.assertEqual(self._items()["r-old"]["status"], "scheduled")
        self.assertEqual(meeting_unfiled.run_due(self.conn, self.rec), [])

    def test_retry_restarts_the_clock(self):
        self._on()
        self._recording("r-old", "failed", age_days=meeting_unfiled.UNFILED_KEEP_DAYS + 1)
        meeting_unfiled.retry(self.conn, self.rec, "r-old")
        self.assertEqual(self._items(), {})  # queued again: in progress
        self.assertEqual(meeting_unfiled.run_due(self.conn, self.rec), [])

    async def test_preview_lists_unfiled_recordings(self):
        self._recording("r-old", "failed")
        preview = await main.meeting_shred_preview(enabled=True, days_after_review=7)
        self.assertEqual([i["name"] for i in preview["unfiled"]], ["r-old"])

    # -- shredding destroys the bytes -----------------------------------------

    async def test_shred_deletes_every_byte_and_leaves_a_contentless_record(self):
        folder = self._recording("r-1", "failed")
        with self.assertRaises(HTTPException) as ctx:
            await main.shred_unfiled_recording("r-1", main.UnfiledShredNow())
        self.assertEqual(ctx.exception.status_code, 422)
        out = await main.shred_unfiled_recording("r-1", main.UnfiledShredNow(confirm=True))
        self.assertEqual(out["reason"], "manual")
        self.assertFalse(folder.exists())
        found = [p for p in self.root.rglob("*") if p.is_file() and SECRET.encode() in p.read_bytes()]
        self.assertEqual(found, [])  # not in the database, not anywhere under the data folder
        self.assertTrue(meeting_unfiled.was_shredded(self.conn, "r-1"))
        self.assertEqual(meeting_unfiled.shredded(self.conn)[0]["title"], "Budget call")
        with self.assertRaises(HTTPException) as ctx:
            await main.shred_unfiled_recording("r-1", main.UnfiledShredNow(confirm=True))
        self.assertEqual(ctx.exception.status_code, 404)

    async def test_a_shredded_recording_is_never_filed_later(self):
        # A recorder that still had it in memory tries to file it.
        self._recording("r-1", "failed")
        await main.shred_unfiled_recording("r-1", main.UnfiledShredNow(confirm=True))
        result = await main.import_meeting(main.MeetingImport(
            meeting_id="r-1", source="mac", revision=1, markdown=SECRET,
            transcript={"title": "x", "startedAt": "2026-03-04T15:30:00Z"},
        ))
        self.assertTrue(result["shredded"])
        self.assertIsNone(meeting_store.find_external(self.conn, "r-1"))

    def test_a_failed_delete_changes_nothing(self):
        self._recording("r-1", "failed")
        with mock.patch.object(meeting_shred.shutil, "rmtree", side_effect=OSError("busy")):
            with self.assertRaises(meeting_shred.ShredError):
                meeting_unfiled.shred(self.conn, self.rec, "r-1")
        self.assertFalse(meeting_unfiled.was_shredded(self.conn, "r-1"))
        self.assertIn("r-1", self._items())

    def test_crypto_trial_has_no_key_for_an_unfiled_recording(self):
        # The trial seals meetings: an unfiled recording never gets a
        # shadow or key, so deleting its files is the whole shred.
        meeting_crypto_trial.set_enabled(self.conn, True)
        self._recording("r-1", "failed")
        paths = main._shred_paths()
        work = meeting_crypto_trial.work(self.conn, device="mac-1", platform="mac", **paths)
        self.assertEqual(work["items"], [])
        self.assertIsNone(self.conn.execute("SELECT 1 FROM meeting_trial").fetchone())

    # -- Retry and File anyway ------------------------------------------------

    async def test_retry_queues_it_for_the_recorder(self):
        folder = self._recording("r-1", "failed")
        await main.retry_unfiled_recording("r-1")
        meta = json.loads((folder / "recording.json").read_text())
        self.assertEqual(meta["state"], "recorded")
        self.assertNotIn("problem", meta)
        self.assertEqual(meta["startedAt"], "2026-03-04T15:30:00Z")  # as the recorder wrote it
        self.assertEqual(meta["sessionID"], "S-1")
        self._recording("r-nometa", meta=False)
        with self.assertRaises(HTTPException) as ctx:
            await main.retry_unfiled_recording("r-nometa")
        self.assertEqual(ctx.exception.status_code, 409)

    async def test_file_anyway_makes_it_a_meeting_that_shredding_reaches(self):
        folder = self._recording("r-1", "failed", files={
            "recording.wav": AUDIO, "artifacts.json": SECRET.encode(),
        })
        result = await main.file_unfiled_recording("r-1")
        await self._drain()
        mid = result["meeting_id"]
        meeting = meeting_store.get(self.conn, mid)
        self.assertEqual(meeting["title"], "Budget call")
        self.assertEqual(meeting_store.find_external(self.conn, "r-1"), mid)
        filed = Path(result["folder"])
        self.assertEqual((filed / "audio.wav").read_bytes(), AUDIO)
        # The working audio is gone (the meeting's folder has it); the
        # recorder sees the recording as filed.
        self.assertFalse((folder / "recording.wav").exists())
        meta = json.loads((folder / "recording.json").read_text())
        self.assertEqual((meta["state"], meta["meetingRowID"]), ("filed", mid))
        self.assertEqual(self._items(), {})
        # It is now the meeting's: shredding the meeting removes both folders.
        meeting_shred.shred(self.conn, mid, reason="manual", **main._shred_paths())
        self.assertFalse(filed.exists())
        self.assertFalse(folder.exists())

    async def test_file_anyway_needs_audio(self):
        self._recording("r-removed", "filed", files={"payload.json": b"x"})
        with self.assertRaises(HTTPException) as ctx:
            await main.file_unfiled_recording("r-removed")
        self.assertEqual(ctx.exception.status_code, 409)

    async def test_list_endpoint(self):
        self._recording("r-1", "failed")
        out = await main.unfiled_recordings()
        self.assertEqual([r["name"] for r in out["recordings"]], ["r-1"])
        self.assertFalse(out["auto_shred"])
        self.assertEqual(out["keep_days"], meeting_unfiled.UNFILED_KEEP_DAYS)

    # -- backups, Time Machine, sync -------------------------------------------

    def test_backups_never_hold_unfiled_audio_or_transcripts(self):
        self._recording("r-1", "failed")
        self._on()
        backup = db.create_backup(backup_dir=self.root / "backups")
        self.assertNotIn(SECRET.encode(), backup.read_bytes())
        self.assertFalse(backup.parent.resolve().is_relative_to(self.rec.resolve()))
        self.assertEqual([p.name for p in (self.root / "backups").iterdir()], [backup.name])

    def test_time_machine_excludes_the_folder_holding_unfiled_recordings(self):
        folder = self._recording("r-1", "failed")
        paths = main._shred_paths()
        excluded = meeting_shred.backup_exclusions(paths["meetings_base"], paths["recordings_dir"], db.DB_PATH)
        self.assertIn(self.rec, excluded)
        self.assertTrue(folder.resolve().is_relative_to(self.rec.resolve()))
        calls = []
        with mock.patch.dict(os.environ, {"AGENDA_SKIP_TMUTIL": ""}), \
                mock.patch.object(meeting_shred.sys, "platform", "darwin"), \
                mock.patch.object(meeting_shred.shutil, "which", return_value="/usr/bin/tmutil"), \
                mock.patch.object(meeting_shred.subprocess, "run",
                                  side_effect=lambda args, **kw: calls.append(args) or mock.Mock(returncode=0)):
            main._apply_backup_exclusions(True)
        self.assertIn(["/usr/bin/tmutil", "addexclusion", str(self.rec)], calls)

    def test_the_ledger_is_not_synced(self):
        triggers = self.conn.execute(
            "SELECT name FROM sqlite_master WHERE type = 'trigger' AND tbl_name = 'meeting_unfiled_shredded'"
        ).fetchall()
        self.assertEqual(triggers, [])
        root = Path(main.__file__).parent
        for path in root.glob("sync_*.py"):
            self.assertNotIn("meeting_unfiled", path.read_text(encoding="utf-8"), path.name)


if __name__ == "__main__":
    unittest.main()
