"""Meetings in the database: tags, guesses, reviews, and their API."""

import json
import tempfile
import unittest
from pathlib import Path

import db
import main
import meeting_store


TRANSCRIPT = """[0:00:01] Alex: Let's go over the garden survey. The soil samples came back.
[0:00:20] Sam: The compost plots beat the control beds on nitrogen. We should plant tomatoes in plot B.
[0:00:45] Alex: Agreed, tomatoes in plot B. Sam will order the seedlings, and I'll redo the soil survey map."""


class MeetingStoreTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.old_path, self.old_conn = db.DB_PATH, db._conn
        db.DB_PATH = Path(self.temp.name) / "agenda.db"
        db._conn = db._connect(db.DB_PATH)
        db.init_schema()
        self.conn = db.get_conn()
        self.garden = (await main.create_project(main.ProjectCreate(name="Community Garden", category="side_project")))["id"]
        self.taxes = (await main.create_project(main.ProjectCreate(name="Taxes", category="side_project")))["id"]
        self.novel = (await main.create_project(main.ProjectCreate(name="Novel Draft", category="side_project")))["id"]
        for pid, texts, star in [
            (self.garden, ["Order compost for the beds", "Map soil samples by plot", "Plant seedlings"], "Grow vegetables with compost and good soil"),
            (self.taxes, ["Collect receipts", "File quarterly estimate"], "Pay taxes on time"),
            (self.novel, ["Rewrite chapter three", "Outline the ending"], "Finish the first draft"),
        ]:
            for text in texts:
                await main.create_todo(main.TodoCreate(project_id=pid, text=text))
            self.conn.execute("UPDATE projects SET northstars = ? WHERE id = ?", (json.dumps([star]), pid))

    async def asyncTearDown(self):
        self.conn.close()
        db._conn, db.DB_PATH = self.old_conn, self.old_path
        self.temp.cleanup()

    def _meeting(self, transcript=TRANSCRIPT, title="Saturday check-in"):
        # A day apart: recordings at the same time would be one meeting.
        day = self.conn.execute("SELECT COUNT(*) FROM meetings").fetchone()[0] + 1
        return meeting_store.create(
            self.conn, title=title, started_at=f"2026-11-{day:02d}T10:00:00-05:00",
            duration_seconds=60, transcript=transcript,
            participants=[{"name": "Alex"}, {"name": "Sam"}],
        )

    def test_guess_ranks_the_matching_project_first(self):
        guesses = meeting_store.guess_projects(self.conn, TRANSCRIPT, ["Alex", "Sam"])
        self.assertEqual(guesses[0]["project_id"], self.garden)
        self.assertGreater(guesses[0]["share"], 0.55)
        self.assertEqual(meeting_store.guess_projects(self.conn, "", []), [])

    def test_auto_tag_only_without_a_tag_and_dismissals_stick(self):
        mid = self._meeting()
        meeting_store.refresh_suggestions(self.conn, mid, auto_tag=True)
        m = meeting_store.get(self.conn, mid)
        self.assertEqual([t["project_id"] for t in m["projects"]], [self.garden])
        self.assertEqual(m["projects"][0]["source"], "guess")

        meeting_store.set_tag(self.conn, mid, self.garden, "dismissed")
        meeting_store.set_tag(self.conn, mid, self.taxes, "tagged")
        meeting_store.refresh_suggestions(self.conn, mid, auto_tag=True)
        m = meeting_store.get(self.conn, mid)
        self.assertEqual([t["project_id"] for t in m["projects"]], [self.taxes])
        self.assertNotIn(self.garden, [t["project_id"] for t in m["suggestions"]])
        self.assertEqual([t["project_id"] for t in m["dismissed"]], [self.garden])

    def test_vague_meeting_is_not_auto_tagged(self):
        mid = self._meeting(transcript="[0:00:01] Alex: Hi. [0:00:02] Sam: Hello, see you.")
        meeting_store.refresh_suggestions(self.conn, mid, auto_tag=True)
        self.assertEqual(meeting_store.get(self.conn, mid)["projects"], [])

    def test_list_filters_by_tag_words_and_status(self):
        a = self._meeting()
        b = self._meeting(transcript="[0:00:01] Sam: Receipts are in the folder.", title="Taxes")
        meeting_store.set_tag(self.conn, a, self.garden, "tagged")
        meeting_store.set_tag(self.conn, a, self.novel, "tagged")
        meeting_store.set_tag(self.conn, b, self.taxes, "suggested")
        ids = lambda rows: [r["id"] for r in rows]
        self.assertEqual(ids(meeting_store.list_meetings(self.conn, project_id=self.novel)), [a])
        self.assertEqual(ids(meeting_store.list_meetings(self.conn, project_id=self.taxes)), [])
        self.assertEqual(
            ids(meeting_store.list_meetings(self.conn, project_id=self.taxes, include_suggested=True)), [b]
        )
        self.assertEqual(ids(meeting_store.list_meetings(self.conn, query="tomatoes plot")), [a])
        meeting_store.record_review(self.conn, a, {"decisions": ["Plant tomatoes in plot B"], "review_status": "reviewed"})
        self.assertEqual(ids(meeting_store.list_meetings(self.conn, review_status="new")), [b])
        self.assertNotIn("transcript", meeting_store.list_meetings(self.conn)[0])

    def test_deleting_a_project_drops_its_tags_only(self):
        mid = self._meeting()
        meeting_store.set_tag(self.conn, mid, self.taxes, "tagged")
        self.conn.execute("DELETE FROM projects WHERE id = ?", (self.taxes,))
        m = meeting_store.get(self.conn, mid)
        self.assertIsNotNone(m)
        self.assertEqual(m["projects"], [])

    async def test_api_review_and_tags(self):
        mid = self._meeting()
        out = await main.update_meeting(mid, main.MeetingReview(
            summary="Compost works; tomatoes go in plot B.",
            decisions=["Plant tomatoes in plot B", "  "],
            action_items=["Sam: order seedlings", "Alex: redo the soil map"],
            review_status="reviewed",
        ))
        self.assertEqual(out["decisions"], ["Plant tomatoes in plot B"])
        self.assertEqual(out["review_status"], "reviewed")
        self.assertTrue(out["reviewed_at"])
        with self.assertRaises(main.HTTPException):
            await main.update_meeting(mid, main.MeetingReview(review_status="done"))

        out = await main.tag_meeting(mid, self.novel, main.MeetingTag(status="tagged"))
        self.assertEqual([t["project_id"] for t in out["projects"]], [self.novel])
        out = await main.untag_meeting(mid, self.novel)
        self.assertEqual(out["projects"], [])
        out = await main.refresh_meeting_suggestions(mid)
        self.assertEqual(out["suggestions"][0]["project_id"], self.garden)
        listed = await main.list_meetings(project_id=None, q="seedlings", review_status=None,
                                          include_suggested=False, limit=10)
        self.assertEqual([m["id"] for m in listed["meetings"]], [mid])
        await main.delete_meeting(mid)
        with self.assertRaises(main.HTTPException):
            await main.get_meeting(mid)


if __name__ == "__main__":
    unittest.main()
