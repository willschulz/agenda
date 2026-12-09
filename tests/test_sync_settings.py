"""A phone can change the Mac's board settings, and the board-order snapshot
carries them for the phone's settings pane."""

import asyncio
import json
import tempfile
import unittest
from pathlib import Path

from fastapi import HTTPException

import db
import main


def setting_mutation(mutation_id, name, value, operation="scalar_edit"):
    return main.SyncMutationApply(
        schema_version=2,
        mutation_id=mutation_id,
        device_id="phone",
        entity_kind="setting",
        entity_id=name,
        operation=operation,
        base_revision=0,
        proposed_payload=json.dumps({"value": value}),
    )


def apply(mutation):
    return asyncio.run(main.apply_sync_mutation(mutation))


class SyncSettingsTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.path = Path(self.tmp.name) / "agenda.db"
        self.old_path, self.old_conn = db.DB_PATH, db._conn
        db.DB_PATH = self.path
        db._conn = db._connect(self.path)
        db.init_schema()

    def tearDown(self):
        db._conn.close()
        db._conn, db.DB_PATH = self.old_conn, self.old_path
        self.tmp.cleanup()

    def test_board_order_carries_the_settings(self):
        db.patch_settings({"vel_goal": 2.5, "retire_hours": 48,
                           "board_sort": "manual", "daily_goal": 6})
        payload = asyncio.run(main.sync_board_order())
        self.assertEqual(payload["daily_goal"], 6)
        self.assertEqual(payload["settings"], {
            "vel_goal": 2.5, "retire_hours": 48, "board_sort": "manual",
        })

    def test_phone_changes_each_setting(self):
        changes = {"daily_goal": 12, "vel_goal": 1.5, "retire_hours": 72,
                   "points_enabled": False, "board_sort": "manual"}
        for i, (name, value) in enumerate(changes.items()):
            self.assertEqual(apply(setting_mutation(f"m{i}", name, value))["outcome"], "accept")
        settings = db.get_settings()
        for name, value in changes.items():
            self.assertEqual(settings[name], value, name)

    def test_replay_returns_the_first_result_without_reapplying(self):
        first = apply(setting_mutation("m1", "daily_goal", 12))
        apply(setting_mutation("m2", "daily_goal", 8))
        self.assertEqual(apply(setting_mutation("m1", "daily_goal", 12)), first)
        self.assertEqual(db.get_settings()["daily_goal"], 8)
        results = asyncio.run(main.sync_results())["results"]
        self.assertIn("m1", {r["mutation_id"] for r in results})

    def test_bad_setting_mutations_are_rejected(self):
        before = db.get_settings()
        for mutation in (
            setting_mutation("m1", "onboarding_pending", True),   # not phone-settable
            setting_mutation("m8", "ip_effort_limit", 20),         # retired setting
            setting_mutation("m2", "daily_goal", 0),               # out of range
            setting_mutation("m3", "daily_goal", 2.5),             # not whole
            setting_mutation("m4", "points_enabled", 1),           # not a boolean
            setting_mutation("m5", "board_sort", "alphabetical"),
            setting_mutation("m6", "vel_goal", True),
            setting_mutation("m7", "daily_goal", 5, operation="delete"),
        ):
            with self.assertRaises(HTTPException, msg=mutation.mutation_id):
                apply(mutation)
        self.assertEqual(db.get_settings(), before)


if __name__ == "__main__":
    unittest.main()
