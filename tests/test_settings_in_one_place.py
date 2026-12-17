"""Labs switch settings_in_one_place: the Mac app's settings in the board's
Settings drawer. The Swift side (bridge messages) is tested in
mac/Agenda/Tests/AgendaTests/NativeSettingsBridgeTests.swift."""

import asyncio
import re
import tempfile
import unittest
from pathlib import Path
from unittest import mock

import db
import features
import main

ROOT = Path(__file__).resolve().parent.parent
HTML = (ROOT / "static" / "index.html").read_text()
APP_SWIFT = (ROOT / "mac" / "Agenda" / "Sources" / "Agenda" / "AgendaApp.swift").read_text()
KEY = "settings_in_one_place"


class SettingsInOnePlaceTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.old_path, self.old_conn = db.DB_PATH, db._conn
        db.DB_PATH = Path(self.tmp.name) / "agenda.db"
        db._conn = db._connect(db.DB_PATH)
        db.init_schema()
        self.conn = db.get_conn()

    def tearDown(self):
        db._conn.close()
        db._conn, db.DB_PATH = self.old_conn, self.old_path
        self.tmp.cleanup()

    def listed(self):
        return {f["key"]: f for f in asyncio.run(main.get_features())["features"]}[KEY]

    def test_settings_in_one_place_off_unchanged(self):
        # Registered as a labs, board-scope switch that starts off.
        f = features.get_feature(KEY)
        self.assertEqual((f.kind, f.default, f.scope, f.stage), ("bool", False, "board", "labs"))
        self.assertIs(self.listed()["value"], False)
        self.assertIs(features.effective_value(self.conn, KEY), False)
        # The drawer's new sections start hidden and only show with both the
        # Mac app's bridge and the switch on; in a browser there's no bridge.
        for group in ("setting-this-mac", "setting-about"):
            self.assertRegex(HTML, rf'id="{group}"[^>]*\bhidden\b')
        self.assertIn("return !!agendaNativeSettingsBridge() && agendaFeature('settings_in_one_place') === true;", HTML)
        # ⌘, only goes to the drawer when the page says the switch is on.
        open_fn = re.search(r"window\.agendaOpenSettings = function \(\) \{(.*?)\};", HTML, re.S)
        self.assertIsNotNone(open_fn)
        self.assertIn("if (!settingsInOnePlaceActive()) return false;", open_fn.group(1))
        # The native window keeps every item it had when the switch is off.
        off_branch = APP_SWIFT.split("if serverController.settingsInOnePlace {", 1)[1].split("} else {", 1)[1]
        for item in ("Sync with iPhone and iPad", "dataAndSupport(includeAgentPack: true)",
                     "On-device intelligence", "Launch Agenda at login",
                     "Open Login Items Settings"):
            self.assertIn(item, off_branch)
        for item in ("Check for Updates…", "Reveal Backups in Finder",
                     "Reveal Agent Integration Pack…", "Report a Problem…"):
            self.assertIn(item, APP_SWIFT)

    def test_switch_on_is_stored_on_the_board(self):
        request = mock.Mock()

        async def _json():
            return {KEY: True}
        request.json = _json
        asyncio.run(main.patch_features(request))
        self.assertIs(self.listed()["value"], True)
        self.assertIs(features.effective_value(self.conn, KEY), True)

    def test_drawer_has_every_native_item(self):
        section = HTML.split('id="setting-this-mac"', 1)[1].split("</aside>", 1)[0]
        for action in ("checkForUpdates", "revealBackups", "revealAgentPack", "reportProblem"):
            self.assertIn(f'data-mac-action="{action}"', section)
        for ident in ("setting-mac-sync", "setting-mac-login", "setting-mac-login-items",
                      "setting-about-version", "setting-about-address"):
            self.assertIn(f'id="{ident}"', section)
        self.assertIn("Not available in this build.", HTML)


if __name__ == "__main__":
    unittest.main()
