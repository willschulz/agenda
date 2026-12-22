"""Links other tools attach to todos (docs/links_from_tools.md)."""

import asyncio
import re
import tempfile
import unittest
from pathlib import Path

from fastapi import HTTPException

import db
import main
import remote_devices
import todo_links


def notes_of(*ids):
    return asyncio.run(main.list_todo_notes(ids=",".join(map(str, ids))))


def put(source, *links):
    body = main.TodoLinksUpdate(links=[dict(todo=t, url=u, title=n) for t, u, n in links])
    return asyncio.run(main.put_todo_links(source, body))


class LinksFromToolsTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.old_path, self.old_conn = db.DB_PATH, db._conn
        db.DB_PATH = Path(self.temp.name) / "agenda.db"
        db._conn = db._connect(db.DB_PATH)
        db.init_schema()
        self.pid = asyncio.run(main.create_project(main.ProjectCreate(name="Paper", category="side_project")))["id"]
        self.a, self.b = (asyncio.run(main.create_todo(main.TodoCreate(project_id=self.pid, text=t)))["id"] for t in "AB")

    def tearDown(self):
        db._conn.close()
        db.DB_PATH, db._conn = self.old_path, self.old_conn
        self.temp.cleanup()

    def test_nothing_changes_until_a_tool_sends_links(self):
        self.assertEqual(asyncio.run(main.list_todo_link_sources()), {"sources": []})
        for entry in notes_of(self.a, self.b)["todos"].values():
            self.assertEqual(set(entry), {"rev", "notes"})

    def test_each_tool_replaces_only_its_own_list(self):
        self.assertTrue(put("reports", (self.a, "https://example.com/#/r/a%2Fb", "June  report\n"), (self.a, "https://example.com/2", "Two"))["changed"])
        put("papers", (self.a, "https://papers.example/9", "Nine"), (self.b, "http://localhost:3000/x", "X"))
        got = notes_of(self.a, self.b)["todos"]
        self.assertEqual([(l["source"], l["title"], l["url"]) for l in got[str(self.a)]["links"]],
                         [("papers", "Nine", "https://papers.example/9"),
                          ("reports", "June report", "https://example.com/#/r/a%2Fb"), ("reports", "Two", "https://example.com/2")])
        put("reports", (self.a, "https://example.com/2", "Two"))
        self.assertEqual([l["title"] for l in notes_of(self.a)["todos"][str(self.a)]["links"]], ["Nine", "Two"])
        put("reports")
        self.assertEqual(asyncio.run(main.list_todo_link_sources()), {"sources": [{"source": "papers", "links": 2}]})

    def test_todos_sync_and_open_boards_are_left_alone(self):
        def rows():
            return [tuple(r) for r in db.get_conn().execute("SELECT * FROM todos ORDER BY id")]
        def synced():
            return {k: v for k, v in main._sync_snapshot(db.get_conn()).items() if k != "generated_at"}
        before, snapshot, version = rows(), synced(), main._board_version
        put("reports", (self.a, "https://example.com/1", "One"), (99999, "https://example.com/2", "No such todo"))
        self.assertFalse(put("reports", (self.a, "https://example.com/1", "One"), (99999, "https://example.com/2", "No such todo"))["changed"])
        self.assertEqual((rows(), synced(), main._board_version), (before, snapshot, version))
        self.assertNotIn("99999", notes_of(self.a, 99999)["todos"])

    def test_one_bad_link_keeps_the_old_list(self):
        put("reports", (self.a, "https://example.com/1", "One"))
        good = (self.b, "https://example.com/2", "Two")
        for url, title in [("javascript:alert(1)", "x"), ("file:///etc/passwd", "x"), ("agenda://todo/1", "x"), ("https://", "x"),
                           ("https://exa mple.com", "x"), ("https://me:secret@example.com/r", "x"), ("https://token@example.com/r", "x"), ("https://[bad", "x"), ("example.com", "x"), ("https://example.com", "  ")]:
            with self.subTest(url=url), self.assertRaises(HTTPException) as caught:
                put("reports", good, (self.a, url, title))
            self.assertEqual(caught.exception.status_code, 400)
        for bad in [dict(todo=0, url="https://example.com/3", title="x"), dict(todo=2**63, url="https://example.com/3", title="x"),
                    dict(todo=self.a, url="https://example.com/3", title="x" * 2001)]:
            with self.subTest(bad=str(bad)[:60]), self.assertRaises(ValueError):
                main.TodoLinksUpdate(links=[bad])
        for source in ("", "Reports", "a/b", "-a", "a" * 41, "a\n"):
            with self.subTest(source=source), self.assertRaises(HTTPException):
                put(source, good)
        self.assertEqual(todo_links.sources(db.get_conn()), [{"source": "reports", "links": 1}])

    def test_migration_can_run_again(self):
        put("reports", (self.a, "https://example.com/1", "One"))
        db.init_schema()
        self.assertEqual(todo_links.sources(db.get_conn()), [{"source": "reports", "links": 1}])

    def test_paired_devices_cant_reach_it(self):
        self.assertFalse([p for _, p in remote_devices.REMOTE_ROUTES if re.search("todo-(links|notes)", p)])


if __name__ == "__main__":
    unittest.main()
