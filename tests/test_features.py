"""Feature switch registry (features.py), its API, and its migration.

The registry checks at the top run against the real FEATURES list: every
switch needs a doc page in docs/features/ and a test named
test_<key>_off_unchanged somewhere in tests/. The rest use a small fixture
registry so the machinery is exercised even while FEATURES is empty.
"""

import asyncio
import json
import re
import sqlite3
import tempfile
import unittest
from pathlib import Path
from unittest import mock

from fastapi import HTTPException

import db
import features
import main

ROOT = Path(__file__).resolve().parent.parent
TESTS_DIR = ROOT / "tests"


def off_test_names() -> set[str]:
    names: set[str] = set()
    for path in TESTS_DIR.rglob("test_*.py"):
        names.update(re.findall(r"def (test_\w+_off_unchanged)\b", path.read_text()))
    return names


def registry_problems(registry, docs_dir) -> list[str]:
    problems = features.validate_registry(registry, docs_dir)
    have = off_test_names()
    for f in registry:
        if f"test_{f.key}_off_unchanged" not in have:
            problems.append(f"{f.key}: no test named test_{f.key}_off_unchanged in tests/")
    return problems


FIXTURE = (
    features.Feature(
        key="fixture_compact_cards", label="Compact cards",
        summary="Shows project cards with less space between todos.",
        kind="bool", default=False, scope="board", stage="labs",
        doc="fixture_compact_cards.md", contributors=("someone",),
        no_tutorial="a fixture"),
    features.Feature(
        key="fixture_card_order", label="Card order",
        summary="Chooses how todos are ordered on a card.",
        kind=("manual", "deadline"), default="manual", scope="board", stage="stable",
        doc="fixture_card_order.md", contributors=("someone", "another"),
        mode_labels=("Manually", "By deadline"), no_tutorial="a fixture"),
    features.Feature(
        key="fixture_big_text", label="Bigger text",
        summary="Makes the board's text larger on this device.",
        kind="bool", default=False, scope="device", stage="labs",
        doc="fixture_big_text.md", contributors=("someone",),
        no_tutorial="a fixture"),
)


class RealRegistryTests(unittest.TestCase):
    def test_every_registered_switch_has_a_doc_and_an_off_test(self):
        self.assertEqual(registry_problems(features.FEATURES, features.DOCS_DIR), [])

    def test_template_exists_with_both_halves(self):
        text = (features.DOCS_DIR / "_template.md").read_text()
        for heading in ("## What it does", "## How to turn it on", "## Turning it off",
                        "## Agent appendix"):
            self.assertIn(heading, text)
        self.assertIn("_off_unchanged", text)


class FixtureCase(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        tmp = Path(self.tmp.name)
        self.docs = tmp / "docs"
        self.docs.mkdir()
        for f in FIXTURE:
            (self.docs / f.doc).write_text(
                f"# {f.label}\n\n## What it does\n\nPeople text.\n\n"
                "## Agent appendix\n\n- secret agent text\n")
        self.patches = [
            mock.patch.object(features, "FEATURES", FIXTURE),
            mock.patch.object(features, "DOCS_DIR", self.docs),
        ]
        for p in self.patches:
            p.start()
        self.old_path, self.old_conn = db.DB_PATH, db._conn
        db.DB_PATH = tmp / "agenda.db"
        db._conn = db._connect(db.DB_PATH)
        db.init_schema()
        self.conn = db.get_conn()

    def tearDown(self):
        db._conn.close()
        db._conn, db.DB_PATH = self.old_conn, self.old_path
        for p in self.patches:
            p.stop()
        self.tmp.cleanup()

    def get(self):
        return {f["key"]: f for f in asyncio.run(main.get_features())["features"]}

    def patch(self, body):
        request = mock.Mock()

        async def _json():
            if isinstance(body, Exception):
                raise body
            return body
        request.json = _json
        return asyncio.run(main.patch_features(request))

    def stored(self):
        return {r[0]: r[1] for r in self.conn.execute("SELECT key, value FROM feature_flags")}


class RegistryValidationTests(FixtureCase):
    def test_fixture_registry_is_valid(self):
        self.assertEqual(registry_problems(FIXTURE, self.docs), [])

    def test_validation_catches_bad_entries(self):
        bad = (
            features.Feature(key="Bad Key", label="", summary="", kind=("one",), default="x",
                             scope="cloud", stage="beta", doc="missing.md"),
            features.Feature(key="labs_on", label="L", summary="S", kind="bool", default=True,
                             scope="board", stage="labs", doc="fixture_compact_cards.md",
                             contributors=("a",)),
            features.Feature(key="labs_on", label="L", summary="S", kind="bool", default=1,
                             scope="board", stage="stable", doc="fixture_compact_cards.md",
                             contributors=("a",)),
        )
        problems = "\n".join(features.validate_registry(bad, self.docs))
        for expected in ("snake_case", "needs a label", "summary", "kind must be",
                         "scope must be", "stage must be", "doesn't exist",
                         "at least one contributor", "labs switch must default to off",
                         "registered twice", "default 1 isn't a valid value"):
            self.assertIn(expected, problems)

    def test_each_switch_names_its_tutorial_or_why_not(self):
        def entry(**kw):
            return (features.Feature(key="taught", label="L", summary="S", kind="bool", default=False,
                                     scope="board", stage="labs", doc="fixture_compact_cards.md",
                                     contributors=("a",), **kw),)
        for ok in ({"tutorial": "web:taught"}, {"tutorial": "web:todos.add"},
                   {"tutorial": "ios:board.cards"}, {"no_tutorial": "Nothing on screen changes."}):
            self.assertEqual(features.validate_registry(entry(**ok), self.docs), [], ok)
        for bad in ({}, {"tutorial": "web:taught", "no_tutorial": "both"}, {"no_tutorial": "  "}):
            self.assertIn("set tutorial=", "\n".join(features.validate_registry(entry(**bad), self.docs)), bad)
        for bad in ("taught", "web:", "mac:taught", "web:Taught", "web:a.b.c"):
            self.assertIn("must look like", "\n".join(features.validate_registry(entry(tutorial=bad), self.docs)), bad)

    def test_only_a_whole_web_chapter_is_offered_as_show_me(self):
        def chapter(ref):
            return features.tutorial_chapter(features.Feature(
                key="k", label="L", summary="S", kind="bool", default=False, scope="board",
                stage="labs", doc="k.md", tutorial=ref))
        self.assertEqual(chapter("web:taught"), "taught")
        self.assertIsNone(chapter("web:todos.add"))
        self.assertIsNone(chapter("ios:board"))
        self.assertIsNone(chapter(""))

    def test_contributors_are_github_handles_listed_once(self):
        def entry(*who):
            return (features.Feature(key="credit", label="L", summary="S", kind="bool", default=False,
                                     scope="board", stage="labs", doc="fixture_compact_cards.md",
                                     contributors=who, no_tutorial="a fixture"),)
        self.assertEqual(features.validate_registry(entry("octocat", "a-b1"), self.docs), [])
        for bad in (("Agenda maintainers",), ("@octocat",), ("-x",), ("a--b",), ("x" * 40,)):
            self.assertIn("must be a GitHub handle", "\n".join(features.validate_registry(entry(*bad), self.docs)), bad)
        self.assertIn("listed twice", "\n".join(features.validate_registry(entry("octocat", "octocat"), self.docs)))

    def test_walker_flags_a_switch_with_no_off_test(self):
        orphan = features.Feature(
            key="fixture_no_test_here", label="L", summary="S", kind="bool", default=False,
            scope="board", stage="labs", doc="fixture_compact_cards.md", contributors=("a",),
            no_tutorial="a fixture")
        problems = registry_problems((orphan,), self.docs)
        self.assertEqual(problems,
                         ["fixture_no_test_here: no test named "
                          "test_fixture_no_test_here_off_unchanged in tests/"])


class FeatureApiTests(FixtureCase):
    def test_get_lists_registry_with_defaults(self):
        got = self.get()
        self.assertEqual(list(got), [f.key for f in FIXTURE])
        compact = got["fixture_compact_cards"]
        self.assertEqual(compact["kind"], "bool")
        self.assertIs(compact["value"], False)
        self.assertEqual(compact["stage"], "labs")
        self.assertEqual(compact["doc"], "docs/features/fixture_compact_cards.md")
        self.assertEqual(compact["contributors"], ["someone"])
        order = got["fixture_card_order"]
        self.assertEqual(order["modes"], ["manual", "deadline"])
        self.assertEqual(order["mode_labels"], ["Manually", "By deadline"])
        self.assertEqual(order["value"], "manual")
        big = got["fixture_big_text"]
        self.assertTrue(big["device_scoped"])
        self.assertIs(big["value"], False)

    def test_patch_sets_bool_and_mode(self):
        out = self.patch({"fixture_compact_cards": True, "fixture_card_order": "deadline"})
        values = {f["key"]: f["value"] for f in out["features"]}
        self.assertIs(values["fixture_compact_cards"], True)
        self.assertEqual(values["fixture_card_order"], "deadline")
        self.assertIs(self.get()["fixture_compact_cards"]["value"], True)
        self.assertIs(features.effective_value(self.conn, "fixture_compact_cards"), True)

    def assertRejected(self, body, fragment):
        before = self.stored()
        with self.assertRaises(HTTPException) as ctx:
            self.patch(body)
        self.assertEqual(ctx.exception.status_code, 400)
        self.assertIn(fragment, ctx.exception.detail)
        self.assertEqual(self.stored(), before)

    def test_patch_rejects_unknown_key_and_writes_nothing(self):
        self.assertRejected({"fixture_compact_cards": True, "no_such_switch": True},
                            "unknown feature")

    def test_patch_rejects_invalid_values(self):
        self.assertRejected({"fixture_compact_cards": "yes"}, "true or false")
        self.assertRejected({"fixture_compact_cards": 1}, "true or false")
        self.assertRejected({"fixture_card_order": "random"}, "manual, deadline")

    def test_patch_rejects_device_scope(self):
        self.assertRejected({"fixture_big_text": True}, "device-scoped")

    def test_patch_rejects_non_object_bodies(self):
        self.assertRejected([], "object")
        self.assertRejected({}, "object")
        self.assertRejected(ValueError("bad json"), "JSON")

    def test_turning_off_keeps_the_row_and_unregistered_values_survive(self):
        self.conn.execute("INSERT INTO feature_flags (key, value) VALUES ('retired_switch', 'true')")
        self.patch({"fixture_compact_cards": True})
        self.patch({"fixture_compact_cards": False})
        stored = self.stored()
        self.assertEqual(stored["fixture_compact_cards"], "false")
        self.assertEqual(stored["retired_switch"], "true")
        self.assertNotIn("retired_switch", self.get())

    def test_retired_keys_are_ignored_when_stored_and_when_sent(self):
        # Boards that had a graduated Labs switch on keep the row; nothing reads it.
        for key in sorted(features.RETIRED_KEYS):
            self.conn.execute("INSERT INTO feature_flags (key, value) VALUES (?, 'true')", (key,))
            self.assertNotIn(key, self.get())
            self.assertIs(features.effective_value(self.conn, key), False)
        # An older page or script still sending one gets no error, and nothing changes.
        before = self.stored()
        out = self.patch({key: False for key in features.RETIRED_KEYS})
        self.assertEqual([f["key"] for f in out["features"]], [f.key for f in FIXTURE])
        self.assertEqual(self.stored(), before)
        # Mixed with a real switch, the real one is written.
        self.patch({"remote_devices": True, "fixture_compact_cards": True})
        self.assertEqual(self.stored()["fixture_compact_cards"], "true")
        self.assertEqual(self.stored()["remote_devices"], "true")

    def test_a_retired_key_cannot_come_back_as_a_new_switch(self):
        reused = features.Feature(
            key="custom_style", label="Something else", summary="A different feature.",
            kind="bool", default=False, scope="board", stage="labs",
            doc="fixture_compact_cards.md", contributors=("someone",), no_tutorial="a fixture")
        problems = features.validate_registry((reused,), self.docs)
        self.assertTrue(any("retired switch" in p for p in problems), problems)

    def test_stored_value_no_longer_valid_reads_as_default(self):
        self.conn.execute("INSERT INTO feature_flags (key, value) VALUES "
                          "('fixture_card_order', ?)", (json.dumps("gone_mode"),))
        self.assertEqual(self.get()["fixture_card_order"]["value"], "manual")
        self.assertEqual(features.effective_value(self.conn, "fixture_card_order"), "manual")

    def test_doc_returns_only_the_people_half(self):
        doc = asyncio.run(main.get_feature_doc("fixture_compact_cards"))
        self.assertIn("People text.", doc["markdown"])
        self.assertNotIn("Agent appendix", doc["markdown"])
        self.assertNotIn("secret agent text", doc["markdown"])
        with self.assertRaises(HTTPException) as ctx:
            asyncio.run(main.get_feature_doc("no_such_switch"))
        self.assertEqual(ctx.exception.status_code, 404)

    def test_fixture_compact_cards_off_unchanged(self):
        # Off by default, and changing other switches leaves it off: the
        # server reports exactly what it reported before anything was set.
        before = self.get()
        self.assertIs(features.effective_value(self.conn, "fixture_compact_cards"), False)
        self.patch({"fixture_card_order": "deadline"})
        self.patch({"fixture_card_order": "manual"})
        self.assertEqual(self.get()["fixture_compact_cards"], before["fixture_compact_cards"])
        self.assertIs(features.effective_value(self.conn, "fixture_compact_cards"), False)

    def test_fixture_card_order_off_unchanged(self):
        self.assertEqual(features.effective_value(self.conn, "fixture_card_order"), "manual")

    def test_fixture_big_text_off_unchanged(self):
        self.assertIs(features.effective_value(self.conn, "fixture_big_text"), False)
        self.assertIs(self.get()["fixture_big_text"]["value"], False)


class FeatureFlagsMigrationTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.old_path, self.old_conn = db.DB_PATH, db._conn
        db.DB_PATH = Path(self.tmp.name) / "agenda.db"
        db._conn = db._connect(db.DB_PATH)

    def tearDown(self):
        db._conn.close()
        db._conn, db.DB_PATH = self.old_conn, self.old_path
        self.tmp.cleanup()

    def dump(self, conn, skip=("feature_flags",)):
        out = {}
        tables = [r[0] for r in conn.execute(
            "SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name")]
        for t in tables:
            if t in skip:
                continue
            out[t] = (conn.execute(f"SELECT sql FROM sqlite_master WHERE name = ?", (t,)).fetchone()[0],
                      [tuple(r) for r in conn.execute(f'SELECT * FROM "{t}"')])
        return out

    def test_v8_board_upgrades_to_v9_with_no_data_change(self):
        db.init_schema()
        conn = db.get_conn()
        now = "2026-12-17T12:00:00+00:00"
        pid = conn.execute(
            "INSERT INTO projects (name, category, created_at, updated_at, stable_uuid) "
            "VALUES ('P', 'side_project', ?, ?, 'p-1')", (now, now)).lastrowid
        conn.execute("INSERT INTO todos (project_id, text, created_at, updated_at, stable_uuid) "
                     "VALUES (?, 'T', ?, ?, 't-1')", (pid, now, now))
        db.patch_settings({"points_enabled": False, "board_sort": "manual"})
        db.init_schema()  # let older migrations normalize the raw rows first
        conn = db.get_conn()
        # Make it a version 8 board: no feature_flags table yet.
        conn.execute("DROP TABLE feature_flags")
        conn.execute("PRAGMA user_version = 8")
        before = self.dump(conn)

        db.init_schema()
        conn = db.get_conn()
        self.assertEqual(db.SCHEMA_VERSION, 9)
        self.assertEqual(conn.execute("PRAGMA user_version").fetchone()[0], 9)
        self.assertEqual(self.dump(conn), before)
        cols = [r[1] for r in conn.execute("PRAGMA table_info(feature_flags)")]
        self.assertEqual(cols, ["key", "value"])
        self.assertEqual(conn.execute("SELECT COUNT(*) FROM feature_flags").fetchone()[0], 0)
        snaps = list((db.DB_PATH.parent / "backups").glob("pre-migration-v8-to-v9-*.db"))
        self.assertEqual(len(snaps), 1)

    def test_migration_is_idempotent_and_keeps_values(self):
        db.init_schema()
        conn = db.get_conn()
        conn.execute("INSERT INTO feature_flags (key, value) VALUES ('k', 'true')")
        db._migrate_add_feature_flags(conn)
        db.init_schema()
        self.assertEqual(db.get_conn().execute(
            "SELECT value FROM feature_flags WHERE key = 'k'").fetchone()[0], "true")


if __name__ == "__main__":
    unittest.main()
