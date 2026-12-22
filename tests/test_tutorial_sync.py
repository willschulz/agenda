"""Learn Agenda stays in step with the app (docs/tutorial.md).

Fast, static checks that run everywhere CI does, no browser needed:

- Every element a web tutorial step points at (anchors, extra rings, the
  selectors its conditions and onStart wait on) still exists in the board's
  source. Renaming or removing an id or class a step uses fails here, instead
  of the step silently skipping or ringing nothing.
- Every request a web step waits for or makes (`api:` conditions, onStart
  and cleanup demos) is one the server still answers (a route in main.py).
- Every anchor an iPhone step names is one the app declares
  (TutorialAnchorID), and every declared anchor is still attached to a view.
- Every iPhone step uses only fields the app reads (a misspelt one would be
  silently ignored), waits only for events the app still emits, and runs
  only onStart actions a screen still registers.
- Every feature switch says where it's taught: its `tutorial` reference names
  a chapter (and step) that exists, or `no_tutorial` says why it needs none.
  Its doc page's agent appendix says the same.
- A chapter that teaches one switch ("feature": "<key>") belongs to a
  registered switch that points back at it.

The browser walkthrough (tests/browser/tutorial_walkthrough.mjs) still plays
every step for real; run it, and look at its screenshots, whenever you change
a step.
"""

from __future__ import annotations

import json
import re
import unittest
from pathlib import Path

import features

ROOT = Path(__file__).resolve().parent.parent
WEB_CONTENT = ROOT / "static" / "tutorial" / "tutorial.json"
MAIN = ROOT / "main.py"
# The page, the tutorial engine, and the page's own scripts (static/*.js, not vendor/).
WEB_SOURCES = (ROOT / "static" / "index.html", ROOT / "static" / "tutorial" / "tutorial.js",
               *sorted((ROOT / "static").glob("*.js")))
IOS_CONTENT = ROOT / "ios" / "Sources" / "Tutorial" / "tutorial-chapters.json"
IOS_SOURCES = ROOT / "ios" / "Sources"
IOS_ANCHOR_MODEL = IOS_SOURCES / "Tutorial" / "TutorialModel.swift"
IOS_ENGINE = IOS_SOURCES / "Tutorial" / "TutorialCenter.swift"
# onStart actions the engine runs itself rather than a screen registering.
IOS_ENGINE_ACTIONS = {"dismissKeyboard"}
# Events the engine finishes itself (it watches the Mac's confirmation).
IOS_ENGINE_EVENTS = {"macConfirmed"}

# Step fields whose value is a CSS selector.
SELECTOR_FIELDS = ("anchor", "also", "keepClear", "keepVisible", "reveal", "dim", "countIf")
QUERY_CALL = re.compile(r"""(?:\$\$?|querySelector(?:All)?)\(\s*(['"])(.*?)(?<!\\)\1""")
PLACEHOLDER = re.compile(r"\{[a-zA-Z]+(?::[^}]*)?\}")
QUOTED = re.compile(r'"(?:[^"\\]|\\.)*"|\'(?:[^\'\\]|\\.)*\'')
ID_OR_CLASS = re.compile(r"(?<![\w-])([#.])(-?[A-Za-z_][\w-]*)")
ATTRIBUTE = re.compile(r"\[\s*([A-Za-z][\w-]*)")
DOC_TUTORIAL_LINE = re.compile(r"^\s*-\s*\*\*Tutorial:\*\*\s*(.+)$", re.MULTILINE)


# ---------------------------------------------------------------------------
# Web: what each step's selectors need from the page
# ---------------------------------------------------------------------------

def step_selectors(step: dict) -> list[tuple[str, str]]:
    """(field, selector) for every CSS selector a web step uses."""
    out: list[tuple[str, str]] = []
    for name in SELECTOR_FIELDS:
        value = step.get(name)
        if isinstance(value, str) and name != "countIf":
            out.append((name, value))
        elif isinstance(value, str):
            out += [(name, m.group(2)) for m in QUERY_CALL.finditer(value)]
    conditions = step.get("completeOn") or []
    for cond in [conditions] if isinstance(conditions, str) else conditions:
        if cond.startswith(("appear:", "gone:")):
            out.append(("completeOn", cond.split(":", 1)[1]))
        elif cond.startswith("js:"):
            out += [("completeOn", m.group(2)) for m in QUERY_CALL.finditer(cond)]
    if step.get("when"):
        out += [("when", m.group(2)) for m in QUERY_CALL.finditer(step["when"])]
    on_start = step.get("onStart") or []
    for action in [on_start] if isinstance(on_start, str) else on_start:
        verb, _, arg = action.partition(":")
        if verb in ("scroll", "click") and arg:
            out.append(("onStart", arg))
        elif verb == "focus" and arg:
            out.append(("onStart", arg))
        elif verb == "mark" and "=" in arg:
            out.append(("onStart", arg.split("=", 1)[1]))
    return out


def selector_needs(selector: str) -> list[str]:
    """The ids (#x), classes (.x) and attributes ([x]) a selector relies on.
    Placeholders and quoted attribute values are dropped: they're data."""
    plain = PLACEHOLDER.sub("X", selector).replace('\\"', '"')
    plain = QUOTED.sub('""', plain)
    needs = [kind + name for kind, name in ID_OR_CLASS.findall(plain)]
    needs += ["[" + a for a in ATTRIBUTE.findall(plain)]
    return needs


def _word(name: str) -> re.Pattern:
    return re.compile(r"(?<![\w-])" + re.escape(name) + r"(?![\w-])")


def missing_from(source: str, need: str) -> bool:
    """Whether the page source no longer has anything a selector needs.
    Ids and classes must appear as a whole word somewhere (markup, a class
    list built in JS, a template); a data-* attribute may also be set through
    `dataset` under its camelCase name."""
    if need.startswith("["):
        attr = need[1:]
        if attr in ("open", "hidden", "disabled", "type", "id", "class") or attr in source:
            return False
        if attr.startswith("data-"):
            camel = re.sub(r"-([a-z])", lambda m: m.group(1).upper(), attr[5:])
            return not _word(camel).search(source)
        return True
    return not _word(need[1:]).search(source)


def web_problems(content: dict, source: str) -> list[str]:
    problems = []
    for chapter in content["chapters"]:
        for step in chapter["steps"]:
            for field, selector in step_selectors(step):
                for need in selector_needs(selector):
                    if missing_from(source, need):
                        problems.append(f"web {chapter['id']}.{step['id']} ({field}): "
                                        f"{need} isn't in static/index.html or tutorial.js any more")
    return problems


def server_routes(main_source: str) -> list[tuple[str, re.Pattern]]:
    return [(m.group(1).upper(), re.compile("^" + re.sub(r"\{[^}]+\}", "[^/]+", m.group(2)) + "$"))
            for m in re.finditer(r'@app\.(get|post|put|patch|delete)\(\s*"([^"]+)"', main_source)]


def step_requests(step: dict) -> list[tuple[str, str]]:
    specs = []
    conditions = step.get("completeOn") or []
    specs += [("completeOn", c[4:]) for c in ([conditions] if isinstance(conditions, str) else conditions)
              if c.startswith("api:")]
    on_start = step.get("onStart") or []
    specs += [("onStart", a[4:]) for a in ([on_start] if isinstance(on_start, str) else on_start)
              if a.startswith("api:")]
    return specs


def api_problems(content: dict, main_source: str) -> list[str]:
    """Requests a step waits for or makes that no server route answers: a
    renamed endpoint, or a pattern like /api/meetings/* that can't match
    /api/meetings/1/sensitive ("*" stands for one path segment)."""
    routes = server_routes(main_source)
    problems = []
    for chapter in content["chapters"]:
        found = [(f"{s['id']} ({field})", spec) for s in chapter["steps"] for field, spec in step_requests(s)]
        cleanup = chapter.get("cleanup") or []
        found += [("cleanup", spec) for spec in ([cleanup] if isinstance(cleanup, str) else cleanup)]
        for where, spec in found:
            parts = PLACEHOLDER.sub("1", spec).split()
            if len(parts) < 2:
                problems.append(f"web {chapter['id']}.{where}: {spec!r} isn't 'METHOD /path'")
                continue
            method, path = parts[0].upper(), parts[1].replace("*", "1")
            if not any(m == method and rx.match(path) for m, rx in routes):
                problems.append(f"web {chapter['id']}.{where}: no server route answers {method} {parts[1]}")
    return problems


# ---------------------------------------------------------------------------
# iPhone: declared anchors
# ---------------------------------------------------------------------------

def ios_declared_anchors(model_source: str) -> dict[str, str]:
    """TutorialAnchorID's constants: Swift name -> anchor id."""
    block = model_source.split("enum TutorialAnchorID", 1)[1]
    return dict(re.findall(r'static let (\w+)\s*=\s*"([^"]+)"', block))


def ios_known(anchor: str, declared: dict[str, str]) -> bool:
    return any(anchor.startswith(k) and len(anchor) > len(k) if k.endswith(".") else anchor == k
               for k in declared.values())


def ios_problems(content: dict, declared: dict[str, str], view_sources: str) -> list[str]:
    problems = []
    for chapter in content["chapters"]:
        for step in chapter["steps"]:
            for field in ("anchor", "skipIfVisible", "onlyIfPresent"):
                anchor = step.get(field)
                if anchor and not ios_known(anchor, declared):
                    problems.append(f"ios {chapter['id']}.{step['id']} ({field}): {anchor} isn't a TutorialAnchorID")
    for name, anchor in declared.items():
        if not re.search(r"TutorialAnchorID\." + re.escape(name) + r"\b", view_sources):
            problems.append(f"ios anchor {anchor} (TutorialAnchorID.{name}) is no longer attached to any view")
    return problems


def ios_step_fields(model_source: str) -> set[str]:
    """The fields TutorialStep decodes (its stored `let`s)."""
    block = model_source.split("struct TutorialStep", 1)[1].split("\n}", 1)[0]
    return set(re.findall(r"^\s*let (\w+)\s*:", block, re.MULTILINE))


def ios_declared_events(engine_source: str) -> set[str]:
    """TutorialEvent.all: the events chapters may wait for."""
    block = engine_source.split("enum TutorialEvent", 1)[1].split("]", 1)[0]
    return set(re.findall(r'"(\w+)"', block))


def ios_behaviour_problems(content: dict, step_fields: set[str], events: set[str],
                           view_sources: str) -> list[str]:
    """Fields, events and onStart actions an iPhone step uses that the app
    doesn't read, emit or register."""
    emitted = set(re.findall(r'\bemit\(\s*"(\w+)"', view_sources)) | IOS_ENGINE_EVENTS
    registered = set(re.findall(r'register\(\s*action:\s*"(\w+)"', view_sources)) | IOS_ENGINE_ACTIONS
    problems = []
    for chapter in content["chapters"]:
        for step in chapter["steps"]:
            where = f"ios {chapter['id']}.{step['id']}"
            for field in sorted(set(step) - step_fields):
                problems.append(f"{where}: {field!r} isn't a TutorialStep field, so the app ignores it")
            event = step.get("completeOn")
            if event and event not in events:
                problems.append(f"{where}: completeOn {event!r} isn't in TutorialEvent.all")
            elif event and event not in emitted:
                problems.append(f"{where}: nothing emits {event!r} (Tutorial.emit) any more")
            for action in (step.get("onStart") or "").split():
                if action not in registered:
                    problems.append(f"{where}: no screen registers the onStart action {action!r}")
    return problems


# ---------------------------------------------------------------------------
# Feature switches: where each is taught
# ---------------------------------------------------------------------------

def load_tutorials() -> dict[str, dict]:
    return {"web": json.loads(WEB_CONTENT.read_text()), "ios": json.loads(IOS_CONTENT.read_text())}


def ref_problem(ref: str, tutorials: dict[str, dict]) -> str | None:
    """Why a "web:chapter.step" reference doesn't resolve (None when it does)."""
    if not features.TUTORIAL_REF.match(ref):
        return f"{ref!r} isn't a tutorial reference"
    client, _, rest = ref.partition(":")
    chapter_id, _, step_id = rest.partition(".")
    chapter = next((c for c in tutorials[client]["chapters"] if c["id"] == chapter_id), None)
    if chapter is None:
        return f"{ref}: no chapter {chapter_id!r} in the {client} tutorial"
    if step_id and not any(s["id"] == step_id for s in chapter["steps"]):
        return f"{ref}: chapter {chapter_id!r} has no step {step_id!r}"
    return None


def doc_tutorial_line(doc_text: str) -> str | None:
    appendix = features.APPENDIX_HEADING.split(doc_text, maxsplit=1)
    if len(appendix) < 2:
        return None
    m = DOC_TUTORIAL_LINE.search(appendix[1])
    return m.group(1).strip() if m else None


def doc_line_ref(line: str) -> str | None:
    """The reference a doc's Tutorial line names, "" for "none: <reason>",
    None when it's neither."""
    for token in re.findall(r"`([^`]+)`", line):
        if features.TUTORIAL_REF.match(token):
            return token
    return "" if re.match(r"(?i)^none\b\W+\w", line) else None


def feature_problems(registry, docs_dir: Path, tutorials: dict[str, dict]) -> list[str]:
    problems = []
    by_key = {f.key: f for f in registry}
    for f in registry:
        if f.tutorial:
            why = ref_problem(f.tutorial.strip(), tutorials)
            if why:
                problems.append(f"{f.key}: tutorial {why}")
    for chapter in tutorials["web"]["chapters"]:
        key = chapter.get("feature")
        if not key:
            continue
        f = by_key.get(key)
        if f is None:
            problems.append(f"web chapter {chapter['id']!r} teaches {key!r}, which isn't a registered switch")
        elif f.tutorial.strip() != f"web:{chapter['id']}":
            problems.append(f"web chapter {chapter['id']!r} teaches {key!r}, but {key} has "
                            f"tutorial={f.tutorial!r}; set it to 'web:{chapter['id']}'")
        if chapter.get("firstRun"):
            problems.append(f"web chapter {chapter['id']!r}: a feature's chapter can't be the first-run setup")
    # Doc pages, including switches that live outside features.py (the
    # iPhone's own Labs switches): the appendix says where it's taught.
    for doc in sorted(docs_dir.glob("*.md")):
        if doc.name.startswith("_"):
            continue
        key = doc.stem
        line = doc_tutorial_line(doc.read_text(encoding="utf-8"))
        if line is None:
            problems.append(f"docs/features/{doc.name}: add a '- **Tutorial:**' line to the agent appendix "
                            "(a reference like `web:<chapter>`, or 'none: <why>')")
            continue
        ref = doc_line_ref(line)
        if ref is None:
            problems.append(f"docs/features/{doc.name}: Tutorial line {line!r} names neither a reference "
                            "in backticks nor 'none: <why>'")
            continue
        if ref:
            why = ref_problem(ref, tutorials)
            if why:
                problems.append(f"docs/features/{doc.name}: {why}")
        f = by_key.get(key)
        if f is not None and ref != (f.tutorial or "").strip():
            problems.append(f"docs/features/{doc.name}: Tutorial line says {ref or 'none'!r}, "
                            f"features.py says {f.tutorial.strip() or 'none'!r}")
    return problems


# ---------------------------------------------------------------------------

class TutorialSyncTests(unittest.TestCase):
    def test_web_steps_point_at_elements_that_exist(self):
        source = "\n".join(p.read_text(encoding="utf-8") for p in WEB_SOURCES)
        self.assertEqual(web_problems(json.loads(WEB_CONTENT.read_text()), source), [])

    def test_web_steps_wait_for_requests_the_server_answers(self):
        self.assertEqual(api_problems(json.loads(WEB_CONTENT.read_text()), MAIN.read_text(encoding="utf-8")), [])

    def test_ios_steps_name_declared_anchors_that_views_attach(self):
        declared = ios_declared_anchors(IOS_ANCHOR_MODEL.read_text())
        self.assertGreater(len(declared), 10)
        views = "\n".join(p.read_text(encoding="utf-8") for p in IOS_SOURCES.rglob("*.swift")
                          if p != IOS_ANCHOR_MODEL)
        self.assertEqual(ios_problems(json.loads(IOS_CONTENT.read_text()), declared, views), [])

    def test_ios_steps_use_fields_events_and_actions_the_app_has(self):
        model = IOS_ANCHOR_MODEL.read_text(encoding="utf-8")
        fields = ios_step_fields(model)
        self.assertIn("onlyIfPresent", fields)
        events = ios_declared_events(IOS_ENGINE.read_text(encoding="utf-8"))
        self.assertIn("todoCreated", events)
        sources = "\n".join(p.read_text(encoding="utf-8") for p in IOS_SOURCES.rglob("*.swift"))
        self.assertEqual(ios_behaviour_problems(json.loads(IOS_CONTENT.read_text()), fields, events, sources), [])

    def test_every_switch_is_taught_or_says_why_not(self):
        self.assertEqual(feature_problems(features.FEATURES, features.DOCS_DIR, load_tutorials()), [])

    def test_template_asks_for_the_tutorial(self):
        text = (features.DOCS_DIR / "_template.md").read_text()
        self.assertIsNotNone(doc_tutorial_line(text))


class CheckerCatchesDriftTests(unittest.TestCase):
    """The checks above are only worth having if they fail on real drift."""

    CONTENT = {"chapters": [{"id": "c", "steps": [
        {"id": "s", "anchor": '.card[data-project-id="{proj:@top}"] .add-todo input',
         "also": "#setting-daily-goal", "when": "!!$('#meter')",
         "completeOn": "appear:#pane:not(.hidden)", "onStart": ["click:#open-btn"]}]}]}
    SOURCE = ("<div id=\"setting-daily-goal\"></div><div id='meter'></div><div id=\"pane\" class=\"hidden\"></div>"
              "<button id=\"open-btn\"></button>"
              "el('div', { class: 'card', dataset: { projectId: p.id } }, [el('form', { class: 'add-todo' })])")

    def test_clean_source_passes(self):
        self.assertEqual(web_problems(self.CONTENT, self.SOURCE), [])

    def test_renamed_or_removed_elements_fail(self):
        for old, new, want in (("setting-daily-goal", "setting-goal", "#setting-daily-goal"),
                               ("'meter'", "'gauge'", "#meter"),
                               ("'add-todo'", "'new-todo'", ".add-todo"),
                               ("projectId", "projectKey", "[data-project-id"),
                               ("open-btn", "show-btn", "#open-btn")):
            problems = "\n".join(web_problems(self.CONTENT, self.SOURCE.replace(old, new)))
            self.assertIn(want, problems, old)

    def test_unanswered_requests_fail(self):
        main_source = '@app.post("/api/todos")\n@app.put("/api/meetings/{meeting_id}/sensitive")\n'
        content = {"chapters": [{"id": "c", "cleanup": ["DELETE /api/gone/1"], "steps": [
            {"id": "ok", "completeOn": "api:PUT /api/meetings/*/sensitive {\"sensitive\":true}"},
            {"id": "short", "completeOn": "api:PUT /api/meetings/* {\"sensitive\":true}"},
            {"id": "demo", "onStart": ["api:PATCH /api/todos/{made:todo1} {\"running\":true}"]}]}]}
        problems = "\n".join(api_problems(content, main_source))
        self.assertNotIn("c.ok", problems)
        self.assertIn("c.short (completeOn): no server route answers PUT /api/meetings/*", problems)
        self.assertIn("c.demo (onStart): no server route answers PATCH", problems)
        self.assertIn("c.cleanup: no server route answers DELETE /api/gone/1", problems)

    def test_ios_drift_fails(self):
        model = 'enum TutorialAnchorID {\n static let card = "board.card."\n static let done = "settings.done"\n}'
        declared = ios_declared_anchors(model)
        content = {"chapters": [{"id": "c", "steps": [{"id": "a", "anchor": "board.card.{project}"},
                                                      {"id": "b", "anchor": "settings.gone"}]}]}
        views = ".tutorialAnchor(TutorialAnchorID.card + id)"
        problems = "\n".join(ios_problems(content, declared, views))
        self.assertIn("settings.gone isn't a TutorialAnchorID", problems)
        self.assertIn("TutorialAnchorID.done) is no longer attached", problems)
        self.assertNotIn("c.a", problems)

    def test_ios_fields_events_and_actions_drift_fails(self):
        fields = ios_step_fields("struct TutorialStep: Codable {\n    let id: String\n    let completeOn: String?\n"
                                 "    let onStart: String?\n    var isAction: Bool { true }\n}\n")
        self.assertEqual(fields, {"id", "completeOn", "onStart"})
        events = ios_declared_events('enum TutorialEvent {\n static let all: Set<String> = [\n "opened", "gone",\n ]\n}')
        self.assertEqual(events, {"opened", "gone"})
        sources = 'Tutorial.emit("opened", id)\nTutorialCenter.shared.register(action: "showIt") { }'
        content = {"chapters": [{"id": "c", "steps": [
            {"id": "ok", "completeOn": "opened", "onStart": "dismissKeyboard showIt"},
            {"id": "typo", "onlyIfVisibel": "x"},
            {"id": "unknown", "completeOn": "closed"},
            {"id": "silent", "completeOn": "gone"},
            {"id": "noaction", "onStart": "showThat"}]}]}
        problems = "\n".join(ios_behaviour_problems(content, fields, events, sources))
        self.assertNotIn("c.ok", problems)
        self.assertIn("c.typo: 'onlyIfVisibel' isn't a TutorialStep field", problems)
        self.assertIn("c.unknown: completeOn 'closed' isn't in TutorialEvent.all", problems)
        self.assertIn("c.silent: nothing emits 'gone'", problems)
        self.assertIn("c.noaction: no screen registers the onStart action 'showThat'", problems)

    def test_feature_refs_and_doc_lines_are_checked(self):
        import tempfile
        tutorials = {"web": {"chapters": [{"id": "todos", "steps": [{"id": "add"}]},
                                          {"id": "show-me", "feature": "taught", "steps": [{"id": "one"}]},
                                          {"id": "stray", "feature": "nobody", "steps": [{"id": "one"}]}]},
                     "ios": {"chapters": [{"id": "board", "steps": [{"id": "cards"}]}]}}

        def feat(key, **kw):
            return features.Feature(key=key, label="L", summary="S", kind="bool", default=False,
                                    scope="board", stage="labs", doc=f"{key}.md", contributors=("a",), **kw)
        registry = (feat("taught", tutorial="web:show-me"), feat("step_only", tutorial="web:todos.gone"),
                    feat("quiet", no_tutorial="Nothing on screen changes."),
                    feat("mismatch", tutorial="ios:board.cards"))
        with tempfile.TemporaryDirectory() as tmp:
            docs = Path(tmp)
            head = "# X\n\n## Agent appendix\n\n"
            (docs / "taught.md").write_text(head + "- **Tutorial:** `web:show-me`, from Show me\n")
            (docs / "step_only.md").write_text(head + "- **Tutorial:** `web:todos.gone`\n")
            (docs / "quiet.md").write_text(head + "- **Tutorial:** none: nothing on screen changes\n")
            (docs / "mismatch.md").write_text(head + "- **Tutorial:** none: oops\n")
            (docs / "phone_only.md").write_text(head + "- **Tutorial:** `ios:board.nope`\n")
            (docs / "no_line.md").write_text(head + "- **Off test:** x\n")
            problems = "\n".join(feature_problems(registry, docs, tutorials))
        self.assertIn("step_only: tutorial web:todos.gone: chapter 'todos' has no step 'gone'", problems)
        self.assertIn("'stray' teaches 'nobody', which isn't a registered switch", problems)
        self.assertIn("mismatch.md: Tutorial line says 'none'", problems)
        self.assertIn("phone_only.md: ios:board.nope", problems)
        self.assertIn("no_line.md: add a '- **Tutorial:**' line", problems)
        self.assertNotIn("taught.md", problems)
        self.assertNotIn("quiet", problems)


if __name__ == "__main__":
    unittest.main()
