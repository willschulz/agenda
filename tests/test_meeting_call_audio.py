"""A call recorded on the Mac with "Also record this Mac's audio": the far
end's audio (system-audio.wav) and the words recognized in it
(system-artifacts.json) must be protected exactly like the microphone's.

The Mac app keeps everything a recording makes in one working folder named
by the recording's id (MacRecordingStore), and files the meeting with that
id as its external_id. These tests build that layout and check that every
protection reaches the call's files: shredding, trash purge, backup
scrubbing and Time Machine exclusions, the crypto-shredding trial's shadow
members, and iCloud (a Mac recording never goes there, so there is nothing
to strip).
"""

import asyncio
import os
import sqlite3
import tempfile
import unittest
from datetime import datetime, timedelta, timezone
from pathlib import Path
from unittest import mock

import db
import main
import meeting_crypto_trial
import meeting_shred
import meeting_store

# What the far end of the call said: only ever in this Mac's audio.
REMOTE_SECRET = "the heron passphrase is tangerine"
OWN_WORDS = "can everyone hear me"
RECORDING_ID = "6F1C2A90-3B7D-4E21-9C55-0D8E4B7A1F33"
# What the Mac app's MacRecordingStore writes in a recording's folder.
CALL_FILES = {
    "recording.wav": b"RIFF mic",
    "system-audio.wav": b"RIFF far end " + REMOTE_SECRET.encode(),
    "system-artifacts.json": ('{"words": [{"text": "%s"}]}' % REMOTE_SECRET).encode(),
    "artifacts.json": b'{"words": []}',
    "payload.json": REMOTE_SECRET.encode(),
    "job.json": b'{"systemAudioPath": "system-audio.wav"}',
    "recording.json": b'{"systemAudio": true}',
}


def _call_transcript():
    return {
        "title": "Call with Robin",
        "startedAt": "2026-03-04T15:30:00Z",
        "durationSeconds": 120,
        "attendees": ["Robin"],
        "speakers": [
            {"key": "owner", "label": "Sam", "isOwner": True, "speakingSeconds": 10},
            {"key": "remote-unknown", "label": "Robin", "labelSource": "system-audio", "speakingSeconds": 20},
        ],
        "turns": [
            {"speakerKey": "owner", "start": 1, "end": 3, "text": OWN_WORDS},
            {"speakerKey": "remote-unknown", "start": 4, "end": 9, "text": f"Yes, and {REMOTE_SECRET}."},
        ],
        "recordedOn": "mac",
    }


class MacCallAudioProtectionTests(unittest.IsolatedAsyncioTestCase):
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

    async def _file_call(self, *, keep_working_audio=True):
        """A call recorded on the Mac and filed the way the app files it:
        the working folder, then POST /api/meetings/import with the mixed
        m4a. ``keep_working_audio`` leaves the WAVs behind (a recording
        not yet cleaned up, or a removal that failed)."""
        working = meeting_shred.default_recordings_dir(db.DB_PATH) / RECORDING_ID
        working.mkdir(parents=True)
        for name, data in CALL_FILES.items():
            if keep_working_audio or not name.endswith(".wav"):
                (working / name).write_bytes(data)
        mixed = working / "audio.m4a"
        mixed.write_bytes(b"m4a both sides " + REMOTE_SECRET.encode())
        result = await main.import_meeting(main.MeetingImport(
            meeting_id=RECORDING_ID, source="mac", revision=1,
            markdown=f"# Call\n\nRobin: {REMOTE_SECRET}", transcript=_call_transcript(),
            audio_path=str(mixed), audio_ext="m4a",
        ))
        while main._meeting_tasks:
            await asyncio.gather(*list(main._meeting_tasks), return_exceptions=True)
        return result["meeting_id"], working

    def _db_bytes(self) -> bytes:
        data = db.DB_PATH.read_bytes()
        wal = db.DB_PATH.with_name(db.DB_PATH.name + "-wal")
        return data + (wal.read_bytes() if wal.exists() else b"")

    async def test_call_files_are_raw_content_of_the_meeting(self):
        mid, working = await self._file_call()
        raw = meeting_shred.raw_content(self.conn, mid, **self.paths)
        self.assertEqual(raw.recording_folders, [working])
        self.assertIsNone(raw.cloud_record)  # a Mac recording never went through iCloud
        folder = Path(meeting_store.get(self.conn, mid)["folder"])
        self.assertIn(REMOTE_SECRET.encode(), b"".join(p.read_bytes() for p in folder.rglob("*") if p.is_file()))

    async def test_shred_removes_both_sides_of_the_call_everywhere(self):
        mid, working = await self._file_call()
        folder = Path(meeting_store.get(self.conn, mid)["folder"])
        tomb = meeting_shred.shred(self.conn, mid, reason="manual", **self.paths)
        self.assertFalse(working.exists(), "the recorder's folder (system-audio.wav) survived the shred")
        self.assertFalse(folder.exists(), "the filed folder (mixed audio) survived the shred")
        self.assertIn(str(working), tomb["removed"]["folders"])
        self.assertEqual(tomb["removed"]["cloud"], "none")
        self.assertEqual(meeting_shred.cloud_pending(self.conn), [])
        self.assertNotIn(b"tangerine", self._db_bytes())
        # Nothing of the call is left anywhere under Agenda's folders.
        for path in self.root.rglob("*"):
            if path.is_file() and path.suffix != ".db" and "agenda.db" not in path.name:
                self.assertNotIn(b"tangerine", path.read_bytes(), str(path))

    async def test_trash_purge_while_shredding_is_on_removes_the_call_audio(self):
        meeting_shred.update_settings(self.conn, {"enabled": True, "days_after_review": 60})
        mid, working = await self._file_call()
        meeting_store.trash(self.conn, mid)
        later = datetime.now(timezone.utc) + timedelta(days=31)
        self.assertEqual(main.purge_trashed_meetings(now=later), 1)
        self.assertFalse(working.exists())
        self.assertFalse((self.root / "Trash").exists())

    async def test_backups_hold_no_remote_speech_while_shredding_is_on(self):
        await self._file_call()
        meeting_shred.update_settings(self.conn, {"enabled": True})
        backup = db.create_backup(backup_dir=self.root / "backups", prefix="scrubbed")
        self.assertNotIn(b"tangerine", backup.read_bytes())
        copy = sqlite3.connect(backup)
        self.assertEqual(copy.execute("SELECT count(*) FROM meetings").fetchone(), (1,))
        copy.close()

    async def test_time_machine_exclusions_cover_every_call_file(self):
        mid, working = await self._file_call()
        excluded = meeting_shred.backup_exclusions(
            self.paths["meetings_base"], self.paths["recordings_dir"], db.DB_PATH
        )
        folder = Path(meeting_store.get(self.conn, mid)["folder"])
        files = [p for p in list(working.rglob("*")) + list(folder.rglob("*")) if p.is_file()]
        self.assertTrue(any(p.name == "system-audio.wav" for p in files))
        for path in files:
            self.assertTrue(
                any(path.resolve().is_relative_to(e.resolve()) for e in excluded),
                f"{path} would be in Time Machine backups while shredding is on",
            )

    async def test_crypto_trial_shadows_the_call_audio_and_its_words(self):
        mid, working = await self._file_call()
        raw = meeting_shred.raw_content(self.conn, mid, **self.paths)
        names = {m.name for m in meeting_crypto_trial.members_of(self.conn, raw)}
        for name in ("system-audio.wav", "system-artifacts.json", "recording.wav"):
            self.assertIn(f"recorder/{RECORDING_ID}/{name}", names)
        self.assertIn("field/transcript", names)

    async def test_filed_call_without_working_audio_still_covers_the_words(self):
        # The normal case after filing: the app removed the WAVs (the
        # filed folder holds the mixed audio); the recognized words stay
        # until the shred.
        mid, working = await self._file_call(keep_working_audio=False)
        self.assertFalse((working / "system-audio.wav").exists())
        raw = meeting_shred.raw_content(self.conn, mid, **self.paths)
        names = {m.name for m in meeting_crypto_trial.members_of(self.conn, raw)}
        self.assertIn(f"recorder/{RECORDING_ID}/system-artifacts.json", names)
        meeting_shred.shred(self.conn, mid, **self.paths)
        self.assertFalse(working.exists())


if __name__ == "__main__":
    unittest.main()
