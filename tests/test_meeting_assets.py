"""Meeting assets: backfill, corrections, screen frames, video retention, overlaps."""

import asyncio
import json
import os
import tempfile
import unittest
from datetime import datetime, timedelta, timezone
from pathlib import Path
from unittest import mock

import db
import main
import meeting_store
import meetings


def _phone_transcript(title="Garden sync", started="2026-03-04T15:30:00Z", project=None):
    return {
        "title": title,
        "startedAt": started,
        "durationSeconds": 1200,
        "projectStableID": project,
        "speakers": [{"key": "S1", "label": "Alex", "speakingSeconds": 600}],
        "turns": [{"speakerKey": "S1", "start": 3, "end": 9, "text": "The compost order is late."}],
    }


class FakeRequest:
    def __init__(self, data: bytes):
        self.data = data

    async def stream(self):
        yield self.data
        yield b""


class MeetingAssetTests(unittest.IsolatedAsyncioTestCase):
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
        })
        self.env.start()

    async def asyncTearDown(self):
        self.env.stop()
        while main._meeting_tasks:
            await asyncio.gather(*list(main._meeting_tasks), return_exceptions=True)
        self.conn.close()
        db._conn, db.DB_PATH = self.old_conn, self.old_path
        self.temp.cleanup()

    def _meeting(self, started="2026-03-04T10:00:00-05:00", duration=1800, **fields):
        return meeting_store.create(
            self.conn, title="Sync", started_at=started, duration_seconds=duration,
            folder=str(self.root / "m"), **fields,
        )

    # -- backfill -------------------------------------------------------------

    async def test_backfill_imports_old_phone_meetings_once(self):
        project = await main.create_project(main.ProjectCreate(name="Garden", category="early_stage"))
        stable = self.conn.execute(
            "SELECT stable_uuid FROM projects WHERE id = ?", (project["id"],)
        ).fetchone()["stable_uuid"]
        old_root = self.root / "meetings" / "garden"  # the per-project layout of before
        meetings.file_meeting(old_root, meeting_id="m-1", revision=1, markdown="# x",
                              transcript=_phone_transcript(project=stable))
        meetings.file_meeting(self.root / "meetings", meeting_id="m-2", revision=1, markdown="# y",
                              transcript=_phone_transcript(title="Unfiled"))
        counts = main.backfill_meetings()
        self.assertEqual((counts["found"], counts["imported"], counts["skipped"]), (2, 2, 0))
        rows = meeting_store.list_meetings(self.conn)
        by_title = {m["title"]: m for m in rows}
        garden = by_title["Garden sync"]
        self.assertEqual(garden["source"], "iphone")
        self.assertTrue(garden["folder"].startswith(str(old_root)))
        self.assertEqual([t["project_id"] for t in garden["projects"]], [project["id"]])
        full = meeting_store.get(self.conn, garden["id"])
        self.assertIn("Alex: The compost order is late.", full["transcript"])
        self.assertIn("transcript.md", [f["path"] for f in full["files"]])
        notes = json.loads(self.conn.execute(
            "SELECT notes FROM projects WHERE id = ?", (project["id"],)).fetchone()["notes"])
        self.assertEqual(notes, [])  # no second "filed" note
        again = main.backfill_meetings()
        self.assertEqual((again["imported"], again["skipped"]), (0, 2))
        # A meeting removed from Agenda stays removed: its folder is still
        # on disk, but the next backfill skips it.
        self.assertTrue(meeting_store.delete(self.conn, garden["id"]))
        after = main.backfill_meetings()
        self.assertEqual((after["imported"], after["skipped"]), (0, 2))
        self.assertNotIn("Garden sync", [m["title"] for m in meeting_store.list_meetings(self.conn)])
        # Sending it again from the phone is what brings it back.
        meeting_store.forget_removal(self.conn, "m-1")
        self.assertEqual(main.backfill_meetings()["imported"], 1)

    # -- corrections -------------------------------------------------------------

    def test_corrections_keep_the_original(self):
        mid = self._meeting(
            transcript="[0:00:01] Alex: Jordyn said the compost tee data is late. jordyn agreed.",
            notes_text="Notes: ask Jordyn.",
        )
        results = meeting_store.apply_corrections(self.conn, mid, [
            {"from": "Jordyn", "to": "Jordan"},
            {"from": "compost tee", "to": "compost tea"},
            {"from": "Farn", "to": "X"},  # whole words only: no match
        ])
        self.assertEqual([r["count"] for r in results], [3, 1, 0])
        m = meeting_store.get(self.conn, mid)
        self.assertIn("Jordan said the compost tea data", m["transcript"])
        self.assertEqual(m["notes_text"], "Notes: ask Jordan.")
        self.assertEqual(m["corrections_applied"], ["Jordyn → Jordan (3×)", "compost tee → compost tea (1×)"])
        self.assertTrue(m["has_original"])
        meeting_store.apply_corrections(self.conn, mid, [{"from": "Jordan", "to": "Fara"}])
        original = meeting_store.originals(self.conn, mid)
        self.assertIn("Jordyn said the compost tee", original["transcript"])
        self.assertEqual(original["notes_text"], "Notes: ask Jordyn.")

    def test_corrections_do_not_count_text_already_right(self):
        mid = self._meeting(transcript="[0:00:01] Alex: OpenAlex and Openalex.")
        results = meeting_store.apply_corrections(self.conn, mid, [{"from": "Openalex", "to": "OpenAlex"}])
        self.assertEqual(results[0]["count"], 1)
        self.assertEqual(meeting_store.get(self.conn, mid)["corrections_applied"], ["Openalex → OpenAlex (1×)"])

    def test_known_corrections_suggest_earlier_fixes(self):
        old = self._meeting(transcript="[0:00:01] Alex: Jordyn ran the Yuga survey. mythology.")
        meeting_store.apply_corrections(self.conn, old, [
            {"from": "Jordyn", "to": "Jordan"},
            {"from": "Yuga", "to": "YouGov"},
            {"from": "mythology", "to": "methodology"},  # ordinary word: never suggested
            {"from": "Blue Sky", "to": "Bluesky"},
        ])
        new = self._meeting(
            started="2026-03-05T10:00:00-05:00",
            transcript="[0:00:02] Sam: jordyn and Jordan saw yuga data. Our mythology. Bluesky.",
        )
        got = meeting_store.get(self.conn, new)["known_corrections"]
        self.assertEqual(
            sorted((k["from"], k["to"], k["count"], k["meeting_id"]) for k in got),
            [("Jordyn", "Jordan", 1, old), ("Yuga", "YouGov", 1, old)],
        )
        # A meeting never suggests its own fixes back to itself.
        self.assertEqual(meeting_store.get(self.conn, old)["known_corrections"], [])

    def test_glossary_outlives_the_transcripts(self):
        old = self._meeting(transcript="[0:00:01] Alex: Jordyn and jordyn ran it.")
        meeting_store.apply_corrections(self.conn, old, [{"from": "Jordyn", "to": "Jordan"}])
        meeting_store.apply_corrections(self.conn, old, [{"from": "Yuga", "to": "YouGov"}])  # not there: 0×
        self.assertEqual(meeting_store.glossary(self.conn), [
            {"from": "Jordyn", "to": "Jordan", "count": 2, "meeting_id": old},
        ])
        # The earlier meeting's raw text and review list are gone: the
        # glossary still suggests the fix.
        self.conn.execute(
            "UPDATE meetings SET transcript = '', transcript_original = NULL, review_json = '{}' WHERE id = ?",
            (old,),
        )
        new = self._meeting(started="2026-03-05T10:00:00-05:00", transcript="[0:00:02] Sam: Jordyn again.")
        got = meeting_store.get(self.conn, new)["known_corrections"]
        self.assertEqual([(k["from"], k["to"], k["count"], k["meeting_id"]) for k in got], [("Jordyn", "Jordan", 1, old)])
        # Corrections from a removed meeting still count.
        meeting_store.delete(self.conn, old)
        self.assertEqual(len(meeting_store.get(self.conn, new)["known_corrections"]), 1)

    def test_glossary_is_filled_from_earlier_reviews_once(self):
        mid = self._meeting(transcript="[0:00:01] Alex: fine.")
        self.conn.execute("DROP TABLE meeting_glossary")
        self.conn.execute(
            "UPDATE meetings SET review_json = ? WHERE id = ?",
            (json.dumps({"corrections": ["Open Alex → OpenAlex (4×)", "Blue Sky → Bluesky (1×)", "junk"]}), mid),
        )
        meeting_store.migrate(self.conn)
        meeting_store.migrate(self.conn)  # idempotent: counts aren't doubled
        self.assertEqual(
            [(g["from"], g["to"], g["count"]) for g in meeting_store.glossary(self.conn)],
            [("Blue Sky", "Bluesky", 1), ("Open Alex", "OpenAlex", 4)],
        )

    async def test_corrections_endpoint(self):
        mid = self._meeting(transcript="[0:00:01] Sam: Green House data.")
        out = await main.correct_meeting(mid, main.MeetingCorrections(replacements=[
            main.MeetingReplacement(**{"from": "Green House", "to": "Greenhouse"})]))
        self.assertEqual(out["results"][0]["count"], 1)
        self.assertEqual((await main.meeting_original(mid))["transcript"], "[0:00:01] Sam: Green House data.")

    def test_summary_loops_are_cut(self):
        looped = "\n".join(
            ["Overview.", "", "Action items:", "* Draft the memo.", "* Book a room.",
             "* Draft the memo.", "* Book a room.", "* Draft the memo.", "* Book a"]
        )
        self.assertEqual(
            main._drop_repeated_lines(looped),
            "Overview.\n\nAction items:\n* Draft the memo.\n* Book a room.",
        )
        clean = "Overview.\n\nDecisions:\n- One.\n\nAction items:\n- Two."
        self.assertEqual(main._drop_repeated_lines(clean), clean)

    def test_summary_cut_off_at_token_budget_ends_on_a_full_line(self):
        cut = "\n".join(
            ["The team planned the pilot.", "", "Decisions:", "- Run the pilot first.", "",
             "Action items:", "- Book the lab.", "- They agreed to meet again next"]
        )
        self.assertEqual(
            main._tidy_summary(cut),
            "The team planned the pilot.\n\nDecisions:\n- Run the pilot first.\n\nAction items:\n- Book the lab.",
        )
        # A paragraph is cut back to its last full sentence.
        self.assertEqual(
            main._tidy_summary("They compared two designs. The second was faster, but it was suggested"),
            "They compared two designs.",
        )
        # A heading left with nothing under it goes too.
        self.assertEqual(
            main._tidy_summary("Overview.\n\nDecisions:\n- One.\n\nAction items:\n- Wr"),
            "Overview.\n\nDecisions:\n- One.",
        )
        # Nothing complete at all: no summary rather than a fragment.
        self.assertEqual(main._tidy_summary("The meeting was about"), "")

    def test_summary_sections_are_plain(self):
        styled = "\n".join(
            ["Overview of the call.", "**Decisions:**", "*   Use the new form.",
             "## Action Items", "• Send the draft.", "1. Keep numbered lists as written."]
        )
        self.assertEqual(
            main._tidy_summary(styled),
            "Overview of the call.\n\nDecisions:\n- Use the new form.\n\nAction items:\n"
            "- Send the draft.\n1. Keep numbered lists as written.",
        )
        clean = "Overview.\n\nDecisions:\n- One.\n\nAction items:\n- Two."
        self.assertEqual(main._tidy_summary(clean), clean)
        # The meeting title echoed back, and an "Overview:" label, are dropped.
        echoed = "Garden sync \\& co\n\n**Overview:**\nThe compost order is late.\n\nDecisions:\n- Order early."
        self.assertEqual(
            main._tidy_summary(echoed, "Garden sync & co — participants: Alex, Sam"),
            "The compost order is late.\n\nDecisions:\n- Order early.",
        )

    def test_action_items_are_actions_not_discussion(self):
        summary = "\n".join([
            "Overview.", "", "Action items:",
            "- Sam and Alex discussed the budget for the spring.",
            "- Alex emphasized the importance of clear labels.",
            "- The team should consider a second supplier.",
            "- Alex suggested a shorter survey.",
            "- They agreed that the timeline is tight.",
            "- Discuss the budget with the finance office.",
            "- Sam agreed to send the revised budget.",
            "- Order the compost before March.",
            "- Talk to the landlord about the shed.",
        ])
        self.assertEqual(
            main._tidy_summary(summary),
            "Overview.\n\nAction items:\n- Discuss the budget with the finance office.\n"
            "- Sam agreed to send the revised budget.\n- Order the compost before March.\n"
            "- Talk to the landlord about the shed.",
        )
        # Decisions may report agreement; only action items are filtered.
        self.assertEqual(
            main._tidy_summary("Decisions:\n- Agree to pilot in March."),
            "Decisions:\n- Agree to pilot in March.",
        )

    def test_long_sections_are_capped(self):
        tasks = [f"- Task number {i}." for i in range(12)]
        decisions = [f"- Decision number {i}." for i in range(9)]
        out = main._tidy_summary("\n".join(["Overview.", "Decisions:", *decisions, "Action items:", *tasks]))
        self.assertEqual(out.count("Decision number"), 6)
        self.assertEqual(out.count("Task number"), 8)
        self.assertTrue(out.endswith("- Task number 7."))

    def test_combine_input_is_clipped_on_a_line(self):
        text = "Part 1 of 2:\n- alpha\n\nPart 2 of 2:\n- beta gamma"
        self.assertEqual(main._clip_lines(text, 22), "Part 1 of 2:\n- alpha")
        self.assertEqual(main._clip_lines(text, 1000), text)

    async def test_stored_summary_is_tidied(self):
        replies = iter([
            {"status": "ok", "summary": "Overview.\n\n**Action Items:**\n*   Book the lab.\n*   Send the"},
        ])

        async def fake(payload, timeout_seconds=None):
            return next(replies)

        with mock.patch.object(main, "_invoke_local_ai", fake), \
                mock.patch.object(main, "_local_ai_availability", {"status": "available"}):
            summary, reason = await main._summarize_text("[0:00:01] Sam: short meeting.", "Sync")
        self.assertEqual(summary, "Overview.\n\nAction items:\n- Book the lab.")
        self.assertIsNone(reason)

    # -- screens and video -----------------------------------------------------

    def test_frames_become_screen_lines_in_material(self):
        mid = self._meeting(transcript="[0:00:01] Alex: Look at this.")
        meeting_store.set_frames(self.conn, mid, [
            {"time_seconds": 754, "file": "frames/0-12-34.jpg", "text": "Survey results\nResponse rate 57%"},
        ])
        m = meeting_store.get(self.conn, mid)
        self.assertEqual(m["screens"], ["[0:12:34] screen: Survey results Response rate 57%"])
        self.assertIn("Shared screens:\n[0:12:34] screen:", meeting_store.material(m))

    async def test_drop_with_video_reads_screens_and_keeps_video_30_days(self):
        start = await main.start_meeting_drop(main.MeetingDropStart(names=["call"]))
        await main.upload_meeting_drop_file(start["drop_id"], FakeRequest(b"\x00" * 2048), path="call/rec.mp4")
        await main.upload_meeting_drop_file(start["drop_id"], FakeRequest(b"x"), path="call/rec.m4a")
        calls = []

        async def fake_ai(payload, timeout_seconds=None):
            calls.append(payload["operation"])
            if payload["operation"] == "keyframes":
                frames = Path(payload["out_dir"]) / "frames"
                frames.mkdir()
                (frames / "0-00-09.jpg").write_bytes(b"\xff\xd8jpeg")
                return {"status": "ok", "frames": [{"time": 9, "file": "frames/0-00-09.jpg", "text": "Slide text"}]}
            return {"status": "ok", "summary": "Short."}

        with mock.patch.object(main, "_local_ai_availability", {"status": "available"}), \
                mock.patch.object(main, "_invoke_local_ai", fake_ai):
            meeting = await main.finish_meeting_drop(start["drop_id"])
            while main._meeting_tasks:
                await asyncio.gather(*list(main._meeting_tasks))
        self.assertIn("keyframes", calls)
        m = meeting_store.get(self.conn, meeting["id"])
        self.assertEqual(m["video"]["file"], "call/rec.mp4")
        self.assertEqual(m["video"]["status"], "kept")
        self.assertEqual(m["video"]["frames_status"], "ok")
        until = datetime.fromisoformat(m["video"]["keep_until"])
        self.assertAlmostEqual((until - datetime.now(timezone.utc)).days, 29, delta=1)
        self.assertEqual(m["frames"][0]["file"], "frames/0-00-09.jpg")
        img = await main.meeting_file(meeting["id"], path="frames/0-00-09.jpg")
        self.assertEqual(img.media_type, "image/jpeg")

        # Not due yet; then due.
        self.assertEqual(main.expire_meeting_videos(datetime.now(timezone.utc)), 0)
        self.assertEqual(main.expire_meeting_videos(datetime.now(timezone.utc) + timedelta(days=31)), 1)
        m = meeting_store.get(self.conn, meeting["id"])
        self.assertEqual(m["video"]["status"], "deleted")
        self.assertFalse((Path(m["folder"]) / "call" / "rec.mp4").exists())
        self.assertFalse((self.root / "Trash").exists())  # deleted, not moved to the Trash
        self.assertTrue((Path(m["folder"]) / "call" / "rec.m4a").exists())  # audio stays

    async def test_failed_frames_keep_video_and_keep_or_remove_by_hand(self):
        folder = self.root / "v"
        folder.mkdir()
        (folder / "a.mov").write_bytes(b"v")
        mid = meeting_store.create(self.conn, title="V", started_at="2026-03-04T10:00:00Z", folder=str(folder))
        meeting_store.set_video(self.conn, mid, file="a.mov", status="kept",
                                keep_until="2026-01-01T00:00:00+00:00", frames_status="pending")

        async def failing(payload, timeout_seconds=None):
            return {"status": "error", "reason": "unreadable-video"}

        with mock.patch.object(main, "_invoke_local_ai", failing):
            await main._extract_meeting_frames(mid)
        m = meeting_store.get(self.conn, mid)
        self.assertEqual(m["video"]["status"], "kept_by_user")
        self.assertTrue(m["video"]["frames_status"].startswith("error"))
        self.assertEqual(main.expire_meeting_videos(), 0)
        out = await main.meeting_video(mid, main.MeetingVideoAction(action="remove"))
        self.assertEqual(out["video"]["status"], "deleted")
        self.assertFalse((folder / "a.mov").exists())
        self.assertFalse((self.root / "Trash").exists())

    async def test_files_endpoint_is_confined_to_images_in_the_folder(self):
        folder = self.root / "f"
        (folder / "frames").mkdir(parents=True)
        (folder / "frames" / "a.png").write_bytes(b"png")
        (folder / "notes.txt").write_text("secret")
        (self.root / "outside.png").write_bytes(b"png")
        mid = meeting_store.create(self.conn, title="F", started_at="2026-03-04T10:00:00Z", folder=str(folder))
        self.assertEqual((await main.meeting_file(mid, path="frames/a.png")).media_type, "image/png")
        for bad, code in (("../outside.png", 422), ("/etc/passwd", 422), ("notes.txt", 415), ("frames/none.png", 404)):
            with self.assertRaises(main.HTTPException) as ctx:
                await main.meeting_file(mid, path=bad)
            self.assertEqual(ctx.exception.status_code, code, bad)

    # -- overlaps --------------------------------------------------------------

    def test_overlapping_recordings_are_linked(self):
        zoom = self._meeting(started="2026-12-08T15:12:24-05:00", duration=2970)
        phone = self._meeting(started="2026-12-08T20:13:10+00:00", duration=2900)
        later = self._meeting(started="2026-12-08T17:00:00-05:00", duration=600)
        self.assertEqual(meeting_store.get(self.conn, zoom)["overlaps"], [phone])
        self.assertEqual(meeting_store.get(self.conn, phone)["overlaps"], [zoom])
        self.assertEqual(meeting_store.get(self.conn, later)["overlaps"], [])
        listed = {m["id"]: m["overlaps"] for m in meeting_store.list_meetings(self.conn)}
        self.assertEqual(listed[zoom], [phone])


if __name__ == "__main__":
    unittest.main()
