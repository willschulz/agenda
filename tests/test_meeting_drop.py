import asyncio
import json
import os
import tempfile
import unittest
from datetime import datetime, timezone
from pathlib import Path
from unittest import mock

import db
import main
import meeting_drop

ZOOM_VTT = """WEBVTT

1
00:00:01.000 --> 00:00:04.500
Alex Rivera: Thanks for joining, let's decide on the split.

2
00:00:05.000 --> 00:00:09.000
Jordan Lee: I think the algorithm results stand on their own.

3
00:00:09.500 --> 00:00:12.000
Alex Rivera: Okay, we split the paper.
"""

ZOOM_CHAT = """14:02:11 From Jordan Lee to Everyone:
\tHere is the draft link
14:05:40 From Sam Park to Everyone:
\tThanks!
"""

ZOOM_CAPTIONS = """[Alex Rivera] 14:00:01
Hello everyone.

[Jordan Lee] 14:00:05
Hi Alex, good to see you.
"""


class ParsingTests(unittest.TestCase):
    def test_vtt_speakers_from_zoom_prefix(self):
        cues = meeting_drop.parse_cues(ZOOM_VTT)
        self.assertEqual([c.speaker for c in cues], ["Alex Rivera", "Jordan Lee", "Alex Rivera"])
        self.assertEqual(cues[1].text, "I think the algorithm results stand on their own.")
        self.assertAlmostEqual(cues[0].end, 4.5)

    def test_vtt_voice_tags_and_srt(self):
        vtt = "WEBVTT\n\n00:01.000 --> 00:02.000\n<v Sam Park>Hello there</v>\n"
        self.assertEqual(meeting_drop.parse_cues(vtt)[0].speaker, "Sam Park")
        srt = "1\n00:00:01,000 --> 00:00:02,500\nJust words: no speaker. Really.\n"
        cue = meeting_drop.parse_cues(srt)[0]
        self.assertAlmostEqual(cue.end, 2.5)
        self.assertEqual(cue.speaker, "Just words")
        sentence = "1\n00:00:01,000 --> 00:00:02,500\nWe agreed on one thing. Then: more.\n"
        self.assertIsNone(meeting_drop.parse_cues(sentence)[0].speaker)

    def test_bracket_captions(self):
        cues = meeting_drop.parse_bracket_transcript(ZOOM_CAPTIONS)
        self.assertEqual([c.speaker for c in cues], ["Alex Rivera", "Jordan Lee"])
        self.assertEqual(cues[0].end, cues[1].start)

    def test_chat_formats(self):
        self.assertEqual(
            meeting_drop.parse_chat(ZOOM_CHAT),
            [("Jordan Lee", "Here is the draft link"), ("Sam Park", "Thanks!")],
        )
        old = "14:02:11\t From  Jordan Lee : hello\n"
        self.assertEqual(meeting_drop.parse_chat(old), [("Jordan Lee", "hello")])

    def test_title_and_date(self):
        title, when = meeting_drop.guess_title_and_date(["2026-12-08 14.00.12 Paper planning"])
        self.assertEqual(title, "Paper planning")
        self.assertEqual(when, datetime(2026, 12, 8, 14, 0, 12))
        title, when = meeting_drop.guess_title_and_date(
            ["notes from call.md"], last_modified_ms=datetime(2026, 1, 2, 3, 4).timestamp() * 1000
        )
        self.assertEqual(title, "notes from call")
        self.assertEqual(when.date(), datetime(2026, 1, 2).date())
        title, _ = meeting_drop.guess_title_and_date(["2026-03-01_kickoff.txt"])
        self.assertEqual(title, "kickoff")
        title, when = meeting_drop.guess_title_and_date(["GMT20261208-190012_Recording.transcript.vtt"])
        self.assertEqual(title, "Zoom meeting")
        self.assertEqual(when.astimezone(timezone.utc).strftime("%Y%m%d%H%M"), "202612081900")
        title, _ = meeting_drop.guess_title_and_date(["a.vtt", "b.txt"])
        self.assertEqual(title, "a")

    def test_safe_relative(self):
        self.assertEqual(meeting_drop.safe_relative("Zoom/a.vtt").as_posix(), "Zoom/a.vtt")
        for bad in ["", "/etc/passwd", "../x", "a/../../x", "a\x00b"]:
            with self.assertRaises(ValueError):
                meeting_drop.safe_relative(bad)
        self.assertEqual(meeting_drop.safe_relative("summary.md").as_posix(), "dropped-summary.md")

    def test_chunks_cover_everything_or_thin_evenly(self):
        text = "\n".join(f"line {i} " + "x" * 50 for i in range(400))
        pieces = meeting_drop.chunks(text, max_chars=1000, max_chunks=100)
        self.assertEqual("\n".join(pieces), text)
        thinned = meeting_drop.chunks(text, max_chars=1000, max_chunks=5)
        self.assertEqual(len(thinned), 5)
        self.assertEqual(thinned[0], pieces[0])


class AnalysisTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.folder = Path(self.temp.name) / "drop"
        zoom = self.folder / "2026-12-08 14.00.12 Paper planning"
        zoom.mkdir(parents=True)
        (zoom / "GMT20261208-190012_Recording.transcript.vtt").write_text(ZOOM_VTT)
        (zoom / "meeting_saved_chat.txt").write_text(ZOOM_CHAT)
        (zoom / "closed_caption.txt").write_text(ZOOM_CAPTIONS)
        (zoom / "audio.m4a").write_bytes(b"\x00" * 10)
        (zoom / ".DS_Store").write_bytes(b"x")
        (self.folder / "my notes.md").write_text("Follow up with Sam about data access.")

    def tearDown(self):
        self.temp.cleanup()

    def test_analyze_and_render(self):
        a = meeting_drop.analyze(self.folder, "Paper planning", datetime(2026, 12, 8, 14))
        kinds = {Path(f.path).name: f.kind for f in a.files}
        self.assertEqual(kinds["meeting_saved_chat.txt"], "chat")
        self.assertEqual(kinds["closed_caption.txt"], "transcript")
        self.assertEqual(kinds["audio.m4a"], "media")
        self.assertEqual(kinds["my notes.md"], "notes")
        self.assertNotIn(".DS_Store", kinds)
        # The longer named transcript (the VTT) wins.
        self.assertTrue(a.transcript_file.endswith(".vtt"))
        self.assertEqual([s["name"] for s in a.speakers()], ["Alex Rivera", "Jordan Lee"])
        material = a.material()
        self.assertIn("Alex Rivera: Thanks for joining", material)
        self.assertIn("Follow up with Sam", material)
        self.assertIn("Jordan Lee: Here is the draft link", material)

        md = meeting_drop.render_summary(a, self.folder, "They decided to split.\n\nDecisions:\n- split", None)
        self.assertIn("## Summary", md)
        self.assertIn("| Alex Rivera |", md)
        self.assertIn("(transcript used)", md)
        plain = meeting_drop.render_summary(a, self.folder, None, "Apple Intelligence isn't available")
        self.assertIn("No automatic summary", plain)

        fields = meeting_drop.store_fields(a, self.folder)
        self.assertTrue(fields["transcript"].startswith("[0:00:01] Alex Rivera: Thanks for joining"))
        self.assertIn("## my notes.md", fields["notes_text"])
        self.assertIn("Jordan Lee: Here is the draft link", fields["chat_text"])
        self.assertEqual(fields["participants"][0]["name"], "Alex Rivera")


class FakeRequest:
    def __init__(self, data: bytes):
        self.data = data

    async def stream(self):
        for i in range(0, len(self.data), 4):
            yield self.data[i:i + 4]
        yield b""


class EndpointTests(unittest.IsolatedAsyncioTestCase):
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

    async def test_drop_upload_finish_stores_tagged_meeting(self):
        project = await main.create_project(main.ProjectCreate(name="Survey", category="side_project"))
        pid = project["id"]
        start = await main.start_meeting_drop(
            main.MeetingDropStart(names=["2026-12-08 14.00.12 Paper planning"], project_id=pid)
        )
        folder = Path(start["folder"])
        self.assertEqual(folder.name, "2026-12-08_paper-planning")
        self.assertEqual(folder.parent, Path(self.temp.name) / "default")

        await main.upload_meeting_drop_file(
            start["drop_id"], FakeRequest(ZOOM_VTT.encode()),
            path="2026-12-08 14.00.12 Paper planning/t.vtt",
        )
        with self.assertRaises(main.HTTPException):
            await main.upload_meeting_drop_file(
                start["drop_id"], FakeRequest(b"x"), path="../escape.txt"
            )
        with self.assertRaises(main.HTTPException):
            await main.upload_meeting_drop_file("nope", FakeRequest(b"x"), path="a.txt")

        async def fake_ai(payload, timeout_seconds=None):
            return {"status": "ok", "summary": "They agreed to split the paper."}

        with mock.patch.object(main, "_local_ai_availability", {"status": "available"}), \
                mock.patch.object(main, "_invoke_local_ai", fake_ai):
            result = await main.finish_meeting_drop(start["drop_id"])
            self.assertEqual(result["files"], 1)
            self.assertEqual([p["project_id"] for p in result["projects"]], [pid])
            while main._meeting_tasks:
                await asyncio.gather(*list(main._meeting_tasks))

        self.assertEqual(
            (folder / "2026-12-08 14.00.12 Paper planning" / "t.vtt").read_text(), ZOOM_VTT
        )
        summary = (folder / "summary.md").read_text()
        self.assertIn("They agreed to split the paper.", summary)
        meeting = await main.get_meeting(result["id"])
        self.assertEqual(meeting["auto_summary"], "They agreed to split the paper.")
        self.assertIn("Alex Rivera:", meeting["transcript"])
        notes = json.loads(
            self.conn.execute("SELECT notes FROM projects WHERE id = ?", (pid,)).fetchone()["notes"]
        )
        self.assertTrue(notes[0]["text"].startswith("Meeting filed: Paper planning"))
        # The unreviewed summary isn't quoted: it is shredded, project notes are kept.
        self.assertNotIn("They agreed to split the paper.", notes[0]["text"])
        # A finished drop can't take more files.
        with self.assertRaises(main.HTTPException):
            await main.upload_meeting_drop_file(start["drop_id"], FakeRequest(b"x"), path="late.txt")

    async def test_finish_without_files_removes_empty_folder(self):
        start = await main.start_meeting_drop(main.MeetingDropStart(names=["x.txt"]))
        with self.assertRaises(main.HTTPException):
            await main.finish_meeting_drop(start["drop_id"])
        self.assertFalse(Path(start["folder"]).exists())


if __name__ == "__main__":
    unittest.main()
