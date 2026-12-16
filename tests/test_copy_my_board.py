"""scripts/copy_my_board.py: a safe development copy of the user's board."""

import asyncio
import importlib.util
import os
import sqlite3
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

import db
import main
import meeting_store
import usage_ledger

ROOT = Path(__file__).resolve().parent.parent
SCRIPT = ROOT / "scripts" / "copy_my_board.py"
_spec = importlib.util.spec_from_file_location("copy_my_board", SCRIPT)
copy_my_board = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(copy_my_board)


class CopyMyBoardTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.dir = Path(self.temp.name)
        self.old_path, self.old_conn = db.DB_PATH, db._conn
        db.DB_PATH = self.dir / "live" / "agenda.db"
        db.DB_PATH.parent.mkdir()
        db._conn = db._connect(db.DB_PATH)
        db.init_schema()
        conn = db.get_conn()
        pid = asyncio.run(main.create_project(
            main.ProjectCreate(name="Garden", category="side_project")))["id"]
        asyncio.run(main.create_todo(main.TodoCreate(project_id=pid, text="Plant seedlings")))
        conn.execute("UPDATE todos SET deadline = '2027-04-01' WHERE text = 'Plant seedlings'")
        meeting_store.create(
            conn, title="Saturday check-in", started_at="2026-11-01T10:00:00-05:00",
            folder=str(self.dir / "real-meetings" / "saturday"), transcript="hello",
        )
        usage_ledger.patch_config({"enabled": True}, conn)
        conn.commit()
        self.backups = self.dir / "backups"
        self.backup = db.create_backup(backup_dir=self.backups)

    def tearDown(self):
        db.get_conn().close()
        db._conn, db.DB_PATH = self.old_conn, self.old_path
        self.temp.cleanup()

    def _open(self, path):
        conn = sqlite3.connect(str(path))
        conn.row_factory = sqlite3.Row
        return conn

    def test_copy_keeps_the_board_and_drops_meetings_and_usage_tracking(self):
        dest = self.dir / "dev" / "my-board.db"
        removed = copy_my_board.copy_board(self.backup, dest)
        self.assertEqual(removed.get("meetings"), 1)
        conn = self._open(dest)
        try:
            todo = conn.execute("SELECT text, deadline FROM todos").fetchone()
            self.assertEqual((todo["text"], todo["deadline"]), ("Plant seedlings", "2027-04-01"))
            self.assertEqual(conn.execute("SELECT COUNT(*) FROM meetings").fetchone()[0], 0)
            self.assertEqual(conn.execute("SELECT enabled FROM usage_config").fetchone()[0], 0)
        finally:
            conn.close()

    def test_source_backup_is_left_unchanged(self):
        before = self.backup.read_bytes()
        copy_my_board.copy_board(self.backup, self.dir / "dev" / "my-board.db")
        self.assertEqual(self.backup.read_bytes(), before)

    def test_newest_backup_is_chosen(self):
        older = self.backups / "agenda-20200101T000000Z.db"
        older.write_bytes(self.backup.read_bytes())
        past = time.time() - 86400
        os.utime(older, (past, past))
        self.assertEqual(copy_my_board.newest_backup(self.backups), self.backup)
        self.assertIsNone(copy_my_board.newest_backup(self.dir / "missing"))

    def test_refuses_to_write_into_the_installed_apps_data(self):
        dest = self.dir / "Library" / "Application Support" / "Agenda" / "agenda.db"
        with self.assertRaises(ValueError):
            copy_my_board.copy_board(self.backup, dest)
        self.assertFalse(dest.exists())

    def test_command_line_reports_a_missing_backup(self):
        env = dict(os.environ, AGENDA_MY_BOARD_FROM=str(self.dir / "nothing-here"))
        result = subprocess.run(
            [sys.executable, str(SCRIPT), str(self.dir / "dev" / "x.db")],
            capture_output=True, text=True, env=env,
        )
        self.assertEqual(result.returncode, 1)
        self.assertIn("No Agenda backup found", result.stderr)


if __name__ == "__main__":
    unittest.main()
