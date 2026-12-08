"""Filing iPhone meeting transcripts into project folders."""

import json
import os
import tempfile
import unittest
from pathlib import Path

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


class ResolveRootTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.base = Path(self.temp.name)

    def tearDown(self):
        self.temp.cleanup()

    def test_explicit_meetings_path_wins(self):
        project = self.base / "proj"
        explicit = self.base / "elsewhere" / "meetings"
        project.mkdir()
        explicit.mkdir(parents=True)
        root, how = meetings.resolve_root([str(project), str(explicit)], "P", self.base / "default")
        self.assertEqual(root, explicit)
        self.assertEqual(how, "project meetings path")

    def test_first_folder_outside_git(self):
        repo = self.base / "repo"
        (repo / ".git").mkdir(parents=True)
        notes = self.base / "notes"
        notes.mkdir()
        root, how = meetings.resolve_root(
            [str(repo), str(self.base / "missing"), "relative/path", str(notes)],
            "P",
            self.base / "default",
        )
        self.assertEqual(root, notes / "meetings")
        self.assertEqual(how, "first project folder")

    def test_falls_back_to_default_folder(self):
        root, how = meetings.resolve_root([], "Big Project: 2026!", self.base / "default")
        self.assertEqual(root, self.base / "default" / "big-project-2026")
        self.assertEqual(how, "default folder")
        root, _ = meetings.resolve_root([], None, self.base / "default")
        self.assertEqual(root.name, "unfiled")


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

    def test_note_text_lists_speakers_who_spoke(self):
        text = meetings.note_text(_transcript(), "/x/2026-03-04_weekly-sync")
        self.assertIn("Weekly sync", text)
        self.assertIn("31 min", text)
        self.assertIn("speakers: Me, Alex", text)
        self.assertNotIn("Speaker 3", text)
        self.assertTrue(text.endswith("/x/2026-03-04_weekly-sync/transcript.md"))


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

    async def test_import_files_into_project_folder_and_notes_once(self):
        folder = Path(self.temp.name) / "project-notes"
        folder.mkdir()
        project = await main.create_project(main.ProjectCreate(name="Survey", category="side_project"))
        self.conn.execute(
            "UPDATE projects SET paths_json = ? WHERE id = ?",
            (json.dumps([str(folder)]), project["id"]),
        )
        stable = self.conn.execute(
            "SELECT stable_uuid FROM projects WHERE id = ?", (project["id"],)
        ).fetchone()["stable_uuid"]
        self.assertTrue(stable)

        body = main.MeetingImport(
            meeting_id="m-42", project_stable_id=stable, revision=1,
            markdown="# Weekly sync", transcript=_transcript(),
        )
        result = await main.import_meeting(body)
        self.assertTrue(result["created"])
        self.assertEqual(result["project_id"], project["id"])
        self.assertTrue(result["folder"].startswith(str(folder / "meetings")))
        notes = json.loads(self.conn.execute(
            "SELECT notes FROM projects WHERE id = ?", (project["id"],)
        ).fetchone()["notes"])
        self.assertEqual(len(notes), 1)
        self.assertIn("Meeting transcript filed: Weekly sync", notes[0]["text"])

        body.revision = 2
        body.markdown = "# Weekly sync v2"
        again = await main.import_meeting(body)
        self.assertFalse(again["created"])
        notes = json.loads(self.conn.execute(
            "SELECT notes FROM projects WHERE id = ?", (project["id"],)
        ).fetchone()["notes"])
        self.assertEqual(len(notes), 1)

    async def test_unknown_project_goes_to_unfiled(self):
        body = main.MeetingImport(
            meeting_id="m-9", project_stable_id="not-a-project", revision=1,
            markdown="# x", transcript=_transcript(),
        )
        result = await main.import_meeting(body)
        self.assertIsNone(result["project_id"])
        self.assertIn(str(Path(self.temp.name) / "default" / "unfiled"), result["folder"])


if __name__ == "__main__":
    unittest.main()
