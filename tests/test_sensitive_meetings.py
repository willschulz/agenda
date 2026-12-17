"""Sensitive meetings (Labs switch sensitive_meetings): a per-meeting mark
that keeps the agent's review on the user's own board.

Runs the API in-process and the MCP server against it, on a temporary
database (never the real board)."""

import asyncio
import copy
import importlib.util
import socket
import tempfile
import threading
import time
import unittest
from pathlib import Path

import uvicorn
from fastapi import HTTPException

import db
import features
import main
import meeting_store

_MCP_PATH = Path(__file__).resolve().parent.parent / "agent-integration" / "mcp" / "agenda_mcp.py"
_spec = importlib.util.spec_from_file_location("agenda_mcp_sensitive", _MCP_PATH)
agenda_mcp = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(agenda_mcp)


def _free_port() -> int:
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


class SensitiveMeetingsTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.temp = tempfile.TemporaryDirectory()
        cls.old_path, cls.old_conn = db.DB_PATH, db._conn
        db.DB_PATH = Path(cls.temp.name) / "agenda.db"
        db._conn = db._connect(db.DB_PATH)
        db.init_schema()
        port = _free_port()
        config = uvicorn.Config(main.app, host="127.0.0.1", port=port, lifespan="off", log_level="error")
        cls.uvicorn = uvicorn.Server(config)
        cls.thread = threading.Thread(target=cls.uvicorn.run, daemon=True)
        cls.thread.start()
        deadline = time.time() + 10
        while not cls.uvicorn.started and time.time() < deadline:
            time.sleep(0.02)
        cls.agenda = agenda_mcp.Agenda(agenda_mcp.AgendaClient(f"http://127.0.0.1:{port}"))

    @classmethod
    def tearDownClass(cls):
        cls.uvicorn.should_exit = True
        cls.thread.join(timeout=5)
        db._conn.close()
        db.DB_PATH, db._conn = cls.old_path, cls.old_conn
        cls.temp.cleanup()

    def setUp(self):
        self.conn = db.get_conn()
        with self.conn:
            self.conn.execute("DELETE FROM meetings")
            self.conn.execute("DELETE FROM feature_flags")
        project = asyncio.run(main.create_project(main.ProjectCreate(name=f"P{self.id()[-10:]}", category="side_project")))
        self.pid = project["id"]

    def _meeting(self, day=1, hour=14, transcript="Alex: we hire in March.\nSam: agreed."):
        mid = meeting_store.create(
            self.conn, title="Hiring", started_at=f"2026-11-{day:02d}T{hour:02d}:00:00-05:00",
            duration_seconds=1800, transcript=transcript,
            participants=[{"name": "Alex"}, {"name": "Sam"}],
        )
        meeting_store.set_tag(self.conn, mid, self.pid, "tagged")
        return mid

    def _switch(self, on: bool):
        features.set_features(self.conn, {"sensitive_meetings": on})

    def _mark(self, mid, sensitive=True):
        return asyncio.run(main.set_meeting_sensitive(mid, main.MeetingSensitive(sensitive=sensitive)))

    def _snapshot(self, mid):
        """Everything the switch could change: API reads, the pending
        prompt, and what the MCP server tells an agent."""
        meeting = asyncio.run(main.get_meeting(mid))
        listed = asyncio.run(main.list_meetings(limit=50))
        pending = asyncio.run(main.pending_meeting_reviews())
        for m in [meeting, *listed["meetings"]]:
            m.pop("updated_at", None)
        return copy.deepcopy({
            "meeting": meeting,
            "list": listed,
            "pending": pending,
            "review": self.agenda.start_meeting_review(mid),
            "get_meeting": self.agenda.get_meeting(mid),
            "list_meetings": self.agenda.list_meetings(),
        })

    # -- off -----------------------------------------------------------------

    def test_sensitive_meetings_off_unchanged(self):
        """Switch off and nothing marked: exactly as before the feature."""
        mid = self._meeting()
        snap = self._snapshot(mid)
        self.assertNotIn("sensitive", snap["meeting"])
        self.assertTrue(all("sensitive" not in m for m in snap["list"]["meetings"]))
        self.assertNotIn("sensitive", snap["pending"]["meetings"][0])
        self.assertNotIn("marked sensitive", snap["pending"]["meetings"][0]["prompt"])
        self.assertEqual(
            snap["review"]["workflow"],
            agenda_mcp.MEETING_REVIEW_WORKFLOW.replace("{meeting_id}", str(mid)),
        )
        self.assertNotIn("sensitive", snap["review"]["meeting"])
        self.assertNotIn("sensitive", snap["get_meeting"])
        # Marking needs the switch on.
        with self.assertRaises(HTTPException) as err:
            self._mark(mid)
        self.assertEqual(err.exception.status_code, 409)
        self.assertEqual(self._snapshot(mid), snap)

    def test_mark_holds_with_switch_off_until_unmarked(self):
        """A mark is a meeting-level decision: turning the switch off keeps
        enforcing it, leaves unmarked meetings as before, and the meeting
        can still be unmarked on its own."""
        mid = self._meeting()
        other = self._meeting(day=3)
        before_other = self._snapshot(other)
        self._switch(True)
        self._mark(mid)
        self._switch(False)

        self.assertTrue(asyncio.run(main.get_meeting(mid))["sensitive"])
        review = self.agenda.start_meeting_review(mid)
        self.assertTrue(review["workflow"].startswith("This meeting is marked SENSITIVE"))
        self.assertIn("sensitive", review["meeting"])
        pending = {p["meeting_id"]: p for p in asyncio.run(main.pending_meeting_reviews())["meetings"]}
        self.assertTrue(pending[mid]["sensitive"])
        self.assertIn("marked sensitive", pending[mid]["prompt"])
        listed = {m["id"]: m for m in asyncio.run(main.list_meetings(limit=50))["meetings"]}
        self.assertTrue(listed[mid]["sensitive"])
        # The unmarked meeting is untouched (the list differs only by the marked one).
        after_other = self._snapshot(other)
        self.assertEqual(after_other["meeting"], before_other["meeting"])
        self.assertEqual(after_other["review"], before_other["review"])

        # Unmarking works with the switch off, and then it's as before.
        got = self._mark(mid, False)
        self.assertNotIn("sensitive", got)
        self.assertNotIn("sensitive", asyncio.run(main.get_meeting(mid)))
        self.assertEqual(
            self.agenda.start_meeting_review(mid)["workflow"],
            agenda_mcp.MEETING_REVIEW_WORKFLOW.replace("{meeting_id}", str(mid)),
        )

    # -- on ------------------------------------------------------------------

    def test_marked_meeting_gets_local_only_review(self):
        self._switch(True)
        mid = self._meeting()
        other = self._meeting(day=3)
        plain = self.agenda.start_meeting_review(other)
        self.assertIn("offer a shareable summary page", plain["workflow"])
        self.assertNotIn("SENSITIVE", plain["workflow"])
        self.assertFalse(asyncio.run(main.get_meeting(other))["sensitive"])

        got = self._mark(mid)
        self.assertTrue(got["sensitive"])
        review = self.agenda.start_meeting_review(mid)
        workflow = review["workflow"]
        self.assertTrue(workflow.startswith("This meeting is marked SENSITIVE"))
        self.assertNotIn("offer a shareable summary page", workflow)
        self.assertIn("7. No summary page: this meeting is marked sensitive", workflow)
        self.assertIn("1. Read everything", workflow)  # the rest of the steps are kept
        self.assertIn("transcript reaches your model\nprovider", workflow)
        self.assertIn("marked sensitive", review["meeting"]["sensitive"])
        self.assertIn("sensitive", self.agenda.get_meeting(mid))
        listed = {m["id"]: m for m in self.agenda.list_meetings()["meetings"]}
        self.assertIn("sensitive", listed[mid])
        self.assertNotIn("sensitive", listed[other])

        pending = {p["meeting_id"]: p for p in asyncio.run(main.pending_meeting_reviews())["meetings"]}
        self.assertTrue(pending[mid]["sensitive"])
        self.assertIn("marked sensitive", pending[mid]["prompt"])
        self.assertFalse(pending[other]["sensitive"])
        self.assertNotIn("marked sensitive", pending[other]["prompt"])

    def test_mark_covers_other_recordings_and_deletes_nothing(self):
        self._switch(True)
        phone = self._meeting(day=5)
        mac = self._meeting(day=5, transcript="Mac recording of the same meeting.")
        asyncio.run(main.update_meeting(phone, main.MeetingReview(summary="We hire in March.")))
        before = dict(self.conn.execute("SELECT * FROM meetings WHERE id = ?", (phone,)).fetchone())

        self._mark(mac)
        self.assertTrue(asyncio.run(main.get_meeting(phone))["sensitive"])
        self._mark(phone, False)
        self.assertFalse(asyncio.run(main.get_meeting(mac))["sensitive"])
        self.assertFalse(asyncio.run(main.get_meeting(phone))["sensitive"])

        after = dict(self.conn.execute("SELECT * FROM meetings WHERE id = ?", (phone,)).fetchone())
        for key in ("transcript", "summary", "review_json", "notes_text", "title"):
            self.assertEqual(after[key], before[key], key)
        self.assertIsNone(after["sensitive_at"])

    def test_unknown_meeting_is_404(self):
        self._switch(True)
        with self.assertRaises(HTTPException) as err:
            self._mark(999999)
        self.assertEqual(err.exception.status_code, 404)

    def test_migration_is_idempotent(self):
        meeting_store.migrate(self.conn)
        meeting_store.migrate(self.conn)
        cols = [r[1] for r in self.conn.execute("PRAGMA table_info(meetings)")]
        self.assertEqual(cols.count("sensitive_at"), 1)


if __name__ == "__main__":
    unittest.main()
