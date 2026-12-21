"""Start with agent (Labs switch start_with_agent): agent_start.py and its routes.

Nothing here opens an app: subprocess.run is replaced in every test that
could reach it.
"""
from __future__ import annotations

import asyncio
import plistlib
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest import mock
from urllib.parse import parse_qs, urlsplit

from fastapi import HTTPException
from pydantic import ValidationError

import agent_start
import db
import features
import main

ROOT = Path(__file__).resolve().parent.parent
AWKWARD = 'Fix "quotes" & #1, 50% of café\n<b>Новости</b>? a=b'


def run(coro):
    return asyncio.run(coro)


class AgentStartTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.dir = Path(self.temp.name).resolve()
        old_path, old_conn = db.DB_PATH, db._conn
        db.DB_PATH = self.dir / "agenda.db"
        db._conn = db._connect(db.DB_PATH)
        db.init_schema()

        def restore():
            db._conn.close()
            db.DB_PATH, db._conn = old_path, old_conn
        self.addCleanup(restore)
        for name in ("repo", "data folder", "todo"):
            (self.dir / name).mkdir()
        (self.dir / "todo" / "draft.md").write_text("x")
        self.project = run(main.create_project(main.ProjectCreate(
            name="Paper", category="early_stage", git_repo=str(self.dir / "repo"),
            paths=[str(self.dir / "data folder"), str(self.dir / "gone"), "relative/path"])))
        self.todo = self.add("Revise introduction")
        features.set_features(db.get_conn(), {"start_with_agent": True})
        patcher = mock.patch.object(main.subprocess, "run", return_value=SimpleNamespace(returncode=0))
        self.opened = patcher.start()
        self.addCleanup(patcher.stop)
        on_mac = mock.patch.object(main.sys, "platform", "darwin")  # CI also runs on Linux
        on_mac.start()
        self.addCleanup(on_mac.stop)

    def add(self, text, **fields):
        return run(main.create_todo(main.TodoCreate(project_id=self.project["id"], text=text, **fields)))

    def start(self, todo=None, **fields):
        fields = {"agent": "codex", **fields}
        return run(main.start_agent((todo or self.todo)["id"], main.AgentStartOpen(**fields)))

    def prompt(self, todo=None, **fields):
        return run(main.agent_start_prompt((todo or self.todo)["id"], main.AgentStart(**fields)))["prompt"]

    def refused(self, status, call):
        with self.assertRaises(HTTPException) as caught:
            call()
        self.assertEqual(caught.exception.status_code, status)
        self.opened.assert_not_called()

    def test_start_with_agent_off_unchanged(self):
        feature = features.get_feature("start_with_agent")
        self.assertEqual((feature.default, feature.stage), (False, "labs"))
        features.set_features(db.get_conn(), {"start_with_agent": False})
        self.refused(404, lambda: run(main.agent_start_choices(self.todo["id"])))
        self.refused(404, self.prompt)
        self.refused(404, self.start)
        self.refused(404, lambda: run(main.agent_start_agents()))
        self.refused(404, lambda: run(main.agent_start_icon("codex")))
        html = (ROOT / "static" / "index.html").read_text(encoding="utf-8")
        self.assertEqual(html.count("agentStart.buttons("), 1)
        self.assertIn("if (agendaFeature('start_with_agent') && !t.completed) right.appendChild(agentStart.buttons(t));", html)
        self.assertIn("if (agendaFeature('start_with_agent')) await agentStart.load();", html)

    def test_folders_in_order_and_only_real_ones(self):
        todo = self.add("With a file", paths=[str(self.dir / "todo" / "draft.md")])
        info = run(main.agent_start_choices(todo["id"]))
        self.assertEqual(info["folders"], [str(self.dir / n) for n in ("todo", "repo", "data folder")])
        self.assertEqual(info["todo_folder"], str(self.dir / "todo"))
        self.assertIsNone(run(main.agent_start_choices(self.todo["id"]))["todo_folder"])
        for bad in (None, "", "relative", str(self.dir / "gone"), "/tmp\n/x", "~nobody-here/x", "\0"):
            self.assertIsNone(agent_start.resolve_folder(bad), bad)

    def test_prompt_points_at_the_todo(self):
        text = self.prompt(folder=str(self.dir / "repo"))
        self.assertIn(f'task #{self.todo["id"]}, "Revise introduction", in the project Paper.', text)
        self.assertIn(f"Work in this folder: {self.dir / 'repo'}.", text)
        self.assertIn("wait for my go-ahead", text)
        self.assertNotIn("My instructions", text)
        go = self.prompt(mode="go", instructions="  Cut it to a page.  ")
        self.assertNotIn("Work in this folder", go)
        self.assertNotIn("wait for my go-ahead", go)
        self.assertTrue(go.endswith("My instructions: Cut it to a page."))

    def test_awkward_text_survives_every_link(self):
        todo = self.add(AWKWARD)
        folder = str(self.dir / "data folder")
        expected = self.prompt(todo, folder=folder, instructions=AWKWARD)
        self.assertIn(" ".join(AWKWARD.split()), expected)
        self.assertIn("My instructions: " + AWKWARD, expected)
        for agent, text_key, folder_key in (("claude_desktop", "q", "folder"), ("claude_terminal", "q", "cwd"),
                                            ("codex", "prompt", "path"), ("claude_vscode", "prompt", None)):
            self.start(todo, agent=agent, folder=folder, instructions=AWKWARD)
            command = self.opened.call_args.args[0]
            self.assertEqual((command[0], len(command)), ("/usr/bin/open", 2))
            query = parse_qs(urlsplit(command[1]).query, strict_parsing=True)
            self.assertEqual(query.pop(text_key), [expected], agent)
            self.assertEqual(query, {folder_key: [folder]} if folder_key else {}, agent)

    def test_longest_prompt_fits_a_terminal_link(self):
        todo = self.add("word " * 400)
        text = self.prompt(todo, folder=str(self.dir), mode="go", instructions="x" * agent_start.MAX_INSTRUCTIONS)
        self.assertLess(len(text) - len(str(self.dir)), 4100)  # leaves room for a long folder under 5,000
        with self.assertRaises(ValidationError):
            main.AgentStart(instructions="x" * (agent_start.MAX_INSTRUCTIONS + 1))

    def test_vscode_opens_the_folder_as_its_own_step(self):
        folder = str(self.dir / "repo")
        self.start(agent="claude_vscode", folder=folder, step="folder")
        command = self.opened.call_args.args[0]
        self.assertEqual((command[:2], command[3]), (["/usr/bin/open", "-a"], folder))
        self.opened.reset_mock()
        self.refused(400, lambda: self.start(agent="codex", folder=folder, step="folder"))
        self.refused(400, lambda: self.start(agent="claude_vscode", step="folder"))

    def test_refuses_what_it_does_not_know(self):
        self.refused(400, lambda: self.start(agent="/bin/sh"))
        self.refused(400, lambda: self.start(folder=str(self.dir / "gone")))
        self.refused(404, lambda: self.start({"id": 9999}))
        for bad in ({"mode": "yolo"}, {"step": "both"}):
            with self.assertRaises(ValidationError):
                main.AgentStartOpen(agent="codex", **bad)

    def test_a_failed_open_is_reported(self):
        self.opened.return_value = SimpleNamespace(returncode=1)
        with self.assertRaises(HTTPException) as caught:
            self.start()
        self.assertEqual(caught.exception.status_code, 502)

    def test_lists_only_installed_agents(self):
        def install(name, *schemes):
            contents = self.dir / "Applications" / f"{name}.app" / "Contents"
            contents.mkdir(parents=True)
            with (contents / "Info.plist").open("wb") as f:
                plistlib.dump({"CFBundleURLTypes": [{"CFBundleURLSchemes": list(schemes)}]}, f)
        with mock.patch.object(agent_start, "_app_dirs", return_value=[self.dir / "Applications"]), \
                mock.patch.object(agent_start, "_vscode_extension", return_value=False):
            self.assertEqual(agent_start.installed_agents(), [])
            install("Claude", "claude")
            install("Editor", "vscode")
            broken = self.dir / "Applications" / "Broken.app" / "Contents"
            broken.mkdir(parents=True)
            (broken / "Info.plist").write_text("not a plist")
            listed = run(main.agent_start_agents())["agents"]
            self.assertEqual(listed, [{"key": "claude_desktop", "label": "Claude", "two_steps": False}])

    def test_icon_comes_from_the_installed_app(self):
        contents = self.dir / "Applications" / "Claude.app" / "Contents"
        contents.mkdir(parents=True)
        with (contents / "Info.plist").open("wb") as f:
            plistlib.dump({"CFBundleIconFile": "app", "CFBundleURLTypes": [{"CFBundleURLSchemes": ["claude"]}]}, f)

        def convert(command, **_):
            self.assertEqual(command[-3], str(contents / "Resources" / "app.icns"))
            Path(command[-1]).write_bytes(b"png")
        self.opened.side_effect = convert
        with mock.patch.object(agent_start, "_app_dirs", return_value=[self.dir / "Applications"]):
            self.assertEqual(run(main.agent_start_icon("claude_desktop")).body, b"png")
            self.opened.reset_mock()
            self.refused(404, lambda: run(main.agent_start_icon("codex")))  # not installed
            self.refused(404, lambda: run(main.agent_start_icon("../x")))

    def post_raw(self, headers, body=b'{"agent": "codex"}'):
        """A request as a browser sends it, through every middleware."""
        async def post():
            sent = []
            scope = {"type": "http", "asgi": {"version": "3.0"}, "http_version": "1.1", "method": "POST",
                     "path": f"/api/todos/{self.todo['id']}/agent-start", "raw_path": b"", "query_string": b"",
                     "root_path": "", "scheme": "http", "server": ("127.0.0.1", 8552), "client": ("127.0.0.1", 1),
                     "headers": [(k.encode(), v.encode()) for k, v in headers.items()]}

            async def receive():
                return {"type": "http.request", "body": body, "more_body": False}

            async def send(message):
                sent.append(message)
            await main.app(scope, receive, send)
            return sent[0]["status"], dict(sent[0]["headers"])
        return run(post())

    def test_other_websites_cannot_start_an_agent(self):
        """A page elsewhere is refused whatever it sends, before FastAPI reads
        the body, so this doesn't depend on FastAPI's own content-type rules."""
        own = {"host": "127.0.0.1:8552"}
        for headers in ({**own, "origin": "https://example.com", "content-type": "text/plain"},
                        {**own, "origin": "https://example.com", "content-type": "application/x-www-form-urlencoded"},
                        {**own, "origin": "https://example.com", "content-type": "application/json"},
                        {**own, "origin": "http://127.0.0.1:3000", "content-type": "application/json"},
                        {**own, "origin": "null", "content-type": "application/json"},
                        {"host": "rebound.example:8552", "origin": "http://rebound.example:8552",
                         "content-type": "application/json"}):
            status, response = self.post_raw(headers)
            self.assertEqual(status, 403, headers)
            self.assertNotIn(b"access-control-allow-origin", response)
        self.opened.assert_not_called()
        # Agenda's own page, and programs on this Mac (no Origin), still work.
        self.assertEqual(self.post_raw({**own, "origin": "http://127.0.0.1:8552",
                                        "content-type": "application/json"})[0], 200)
        self.assertEqual(self.post_raw({**own, "content-type": "application/json"})[0], 200)

    def test_long_folders_keep_the_link_short(self):
        deep = self.dir
        while len(str(deep)) <= agent_start.MAX_FOLDER:
            deep = deep / ("d" * 100)
        deep.mkdir(parents=True)
        self.refused(400, lambda: self.prompt(folder=str(deep)))
        self.refused(400, lambda: self.start(agent="claude_terminal", folder=str(deep)))
        self.opened.assert_not_called()
        self.assertNotIn(str(deep), agent_start.folder_choices({"paths": [str(deep)]}, {}))
        longest_ok = self.dir
        while len(str(longest_ok)) < agent_start.MAX_FOLDER:
            room = agent_start.MAX_FOLDER - len(str(longest_ok)) - 1
            longest_ok = longest_ok / ("f" * min(100, room)) if room > 0 else longest_ok
            if room <= 0:
                break
        longest_ok.mkdir(parents=True)
        self.assertEqual(len(str(longest_ok)), agent_start.MAX_FOLDER)
        todo = self.add("word " * 400)
        text = self.prompt(todo, folder=str(longest_ok), mode="go", instructions="x" * agent_start.MAX_INSTRUCTIONS)
        self.assertLessEqual(len(text), 5000)

if __name__ == "__main__":
    unittest.main()
