"""The guard the Mac app runs before using a contributor's own code."""

import shutil
import tempfile
import unittest
from pathlib import Path

import own_code_check

REPO = Path(__file__).resolve().parent.parent
FILES = ("main.py", "db.py", "seed.py", *own_code_check.SYNC_MODULES)


class OwnCodeCheckTests(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp)
        self.bundled = self._copy("bundled")
        self.mine = self._copy("mine")

    def _copy(self, name):
        dest = self.tmp / name
        (dest / "static").mkdir(parents=True)
        for f in FILES:
            shutil.copy(REPO / f, dest / f)
        shutil.copy(REPO / "static" / "index.html", dest / "static" / "index.html")
        return dest

    def test_identical_copy_is_ok(self):
        self.assertIsNone(own_code_check.problem(self.bundled, self.mine))

    def test_feature_change_outside_sync_is_ok(self):
        main = self.mine / "main.py"
        main.write_text(main.read_text() + '\n\n@app.get("/api/my-calendar")\ndef my_calendar():\n    return {}\n')
        (self.mine / "static" / "index.html").write_text("<html>changed</html>")
        (self.mine / "db.py").write_text((self.mine / "db.py").read_text() + "\n# a new switch\n")
        self.assertIsNone(own_code_check.problem(self.bundled, self.mine))

    def test_changed_sync_module_is_refused(self):
        p = self.mine / "sync_contract.py"
        p.write_text(p.read_text() + "\n# changed\n")
        self.assertIn("sync_contract.py", own_code_check.problem(self.bundled, self.mine))

    def test_changed_sync_route_is_refused(self):
        main = self.mine / "main.py"
        text = main.read_text()
        self.assertIn('@app.get("/api/sync/snapshot")', text)
        main.write_text(text.replace('@app.get("/api/sync/snapshot")', '@app.get("/api/sync/snapshot")\n# changed', 1))
        reason = own_code_check.problem(self.bundled, self.mine)
        self.assertIn("/api/sync/snapshot", reason)

    def test_added_sync_route_is_refused(self):
        main = self.mine / "main.py"
        main.write_text(main.read_text() + '\n\n@app.post("/api/sync/extra")\ndef extra():\n    return {}\n')
        self.assertIn("/api/sync/extra", own_code_check.problem(self.bundled, self.mine))

    def test_not_agenda_code_is_refused(self):
        (self.mine / "db.py").unlink()
        self.assertIn("db.py", own_code_check.problem(self.bundled, self.mine))

    def test_missing_folder_is_refused(self):
        self.assertIn("isn't a folder", own_code_check.problem(self.bundled, self.tmp / "nope"))

    def test_folder_inside_an_app_is_refused(self):
        inside = self.tmp / "Agenda.app" / "Contents" / "Resources" / "server"
        shutil.copytree(self.mine, inside)
        self.assertIn("inside an app", own_code_check.problem(self.bundled, inside))

    def test_unparseable_main_is_refused(self):
        (self.mine / "main.py").write_text("def broken(:\n")
        self.assertIn("doesn't parse", own_code_check.problem(self.bundled, self.mine))

    def test_main_exit_codes(self):
        self.assertEqual(own_code_check.main(["x", str(self.bundled), str(self.mine)]), 0)
        (self.mine / "sync_recovery.py").write_text("# different\n")
        self.assertEqual(own_code_check.main(["x", str(self.bundled), str(self.mine)]), 1)


if __name__ == "__main__":
    unittest.main()
