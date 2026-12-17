"""Shape checks for the guided tutorial's steps (static/tutorial/tutorial.json).

The browser walkthrough (tests/browser/tutorial_walkthrough.mjs) acts on every
step for real; these checks are the fast part that runs everywhere: every step
is complete, ids are unique, conditions and placeholders use forms the engine
understands, and every project a setup step names is on the starter board.
"""

import json
import re
import unittest
from pathlib import Path

import seed

ROOT = Path(__file__).resolve().parent.parent
CONTENT = ROOT / "static" / "tutorial" / "tutorial.json"
WALKTHROUGH = ROOT / "tests" / "browser" / "tutorial_walkthrough.mjs"

PLACEHOLDER = re.compile(r"\{(proj|todo|name|made|text|madeProj|row|rowLabel|rowsFilled|rowsTotal)(?::([^}]*))?\}")
ANY_BRACE = re.compile(r"\{([a-zA-Z]+)(?::[^}]*)?\}")
KNOWN_KINDS = {"proj", "todo", "name", "made", "text", "madeProj", "row", "rowLabel", "rowsFilled", "rowsTotal"}
COMPLETE_FORMS = ("api:", "appear:", "gone:", "js:", "event:")
ON_START_VERBS = {"close", "top", "scroll", "settings", "collapse", "expand", "later", "click",
                  "blur", "focus", "zoom", "rows", "norows", "mark", "api"}
SHOW_KINDS = {"click", "drag", "type", "hold", "key"}


def steps():
    data = json.loads(CONTENT.read_text())
    for chapter in data["chapters"]:
        for step in chapter["steps"]:
            yield chapter, step


class TutorialContentTests(unittest.TestCase):
    def setUp(self):
        self.data = json.loads(CONTENT.read_text())

    def test_top_level_copy(self):
        for key in ("offer", "mapTitle", "mapIntro", "finale"):
            self.assertIn(key, self.data)
        self.assertGreaterEqual(len(self.data["chapters"]), 1)

    def test_chapters_and_steps_are_complete(self):
        chapter_ids = [c["id"] for c in self.data["chapters"]]
        self.assertEqual(len(chapter_ids), len(set(chapter_ids)))
        for chapter in self.data["chapters"]:
            for key in ("id", "title", "summary", "wrapUp", "steps"):
                self.assertTrue(chapter.get(key), f"{chapter.get('id')}: {key}")
            ids = [s["id"] for s in chapter["steps"]]
            self.assertEqual(len(ids), len(set(ids)), chapter["id"])
            for step in chapter["steps"]:
                where = f"{chapter['id']}.{step.get('id')}"
                for key in ("id", "title", "body"):
                    self.assertTrue(step.get(key), f"{where}: {key}")
                # A step that waits for the user says what to do, and vice versa.
                self.assertEqual(bool(step.get("completeOn")), bool(step.get("doThis")), where)

    def test_conditions_use_known_forms(self):
        for chapter, step in steps():
            where = f"{chapter['id']}.{step['id']}"
            cond = step.get("completeOn")
            if cond:
                self.assertTrue(cond.startswith(COMPLETE_FORMS), where)
                if cond.startswith("api:"):
                    resolved = PLACEHOLDER.sub("1", cond[4:])
                    resolved = resolved.replace('"*"', '1')
                    self.assertRegex(resolved, r"^[A-Z]+ /\S+( \{.*\})?$", where)
                    body = re.match(r"^[A-Z]+ \S+ (\{.*\})$", resolved)
                    if body:
                        json.loads(body.group(1))
            on_start = step.get("onStart") or []
            for verb in [on_start] if isinstance(on_start, str) else on_start:
                self.assertIn(verb.split(":")[0], ON_START_VERBS, where)
            if step.get("show"):
                self.assertIn(step["show"].get("do", "click"), SHOW_KINDS, where)

    def test_placeholders_are_known(self):
        for chapter, step in steps():
            # JSON bodies in conditions ({"effort":5}) start with a quote, so
            # anything matching here is meant as a placeholder.
            for kind in ANY_BRACE.findall(json.dumps(step)):
                self.assertIn(kind, KNOWN_KINDS, f"{chapter['id']}.{step['id']}: unknown placeholder {{{kind}}}")
            for kind, arg in PLACEHOLDER.findall(json.dumps(step)):
                if kind in ("made", "text", "madeProj"):
                    self.assertRegex(arg, r"^(todo|project)\d+$", f"{chapter['id']}.{step['id']}")

    def test_named_projects_are_on_the_starter_board(self):
        # Only the first-run setup may name projects: later chapters run on any
        # board, so they use {proj:@top}, {proj:@stage} or what the learner made.
        starter = {p["name"] for p in seed.PROJECTS}
        for chapter, step in steps():
            for kind, name in PLACEHOLDER.findall(json.dumps(step)):
                if kind in ("proj", "name") and not name.startswith("@"):
                    self.assertTrue(chapter.get("firstRun"), f"{chapter['id']}.{step['id']} names {name}")
                    self.assertIn(name, starter, f"{chapter['id']}.{step['id']}: {name}")
                self.assertNotEqual(kind, "todo", f"{chapter['id']}.{step['id']}: {{todo:…}} needs a seeded board")

    def test_setup_comes_first_and_only_once(self):
        first_run = [c["id"] for c in self.data["chapters"] if c.get("firstRun")]
        self.assertEqual(first_run, [self.data["chapters"][0]["id"]])

    def test_walkthrough_acts_on_every_waiting_step(self):
        # The browser test fails at run time on a step it has no action for;
        # catching it here too means CI without Chrome still notices.
        source = WALKTHROUGH.read_text()
        for chapter, step in steps():
            if step.get("completeOn"):
                self.assertIn(f"'{chapter['id']}.{step['id']}'", source)


if __name__ == "__main__":
    unittest.main()
