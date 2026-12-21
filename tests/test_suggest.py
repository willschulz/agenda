"""Suggested instructions (Labs switch suggest_instructions): suggest.py and its routes.

Ollama is always a stand-in: a tiny server on a free port, or a replaced _ask.
"""
from __future__ import annotations

import asyncio
import json
import tempfile
import threading
import unittest
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
from unittest import mock

from fastapi import HTTPException

import db
import features
import main
import suggest

ROOT = Path(__file__).resolve().parent.parent


def run(coro):
    return asyncio.run(coro)


def clean(answer, typed="", known=""):
    return suggest.clean(answer, typed=typed, known=known)


class CleaningTests(unittest.TestCase):
    def test_invented_files_are_dropped(self):
        known = "Files: notes/Outline.md, data.csv"
        self.assertEqual(clean("Start with notes/Outline.md. Save it as final_v2.docx.", known=known),
                         "Start with notes/Outline.md.")
        self.assertEqual(clean("Begin in outline.md, e.g. the aims.", known=known), "Begin in outline.md, e.g. the aims.")
        for invented in ("Open `results.csv`.", "Use my-data.csv first.", "See other/secret.txt."):
            self.assertEqual(clean(invented, known=known), "", invented)

    def test_finishing_a_sentence(self):
        self.assertEqual(clean("Start with the aims, then cut.", typed="Start with the "), "aims, then cut.")
        self.assertEqual(clean("Start with the aims.", typed="start with the"), " aims.")
        self.assertEqual(clean("Start with the aims.", typed="Start with the ai"), "ms.")
        self.assertEqual(clean("the aims.", typed="Start with"), " the aims.")
        self.assertEqual(clean("Start with an outline.", typed="Start with the "), "")

    def test_nonsense_becomes_nothing(self):
        for answer in (None, 3, "", "   ", "<think>hmm", "x" * 900):
            self.assertEqual(clean(answer), "", answer)
        self.assertEqual(clean('<think>a</think> "Cut it\nto a page."'), "Cut it to a page.")
        self.assertLessEqual(len(clean("Cut it down. " * 60)), suggest.MAX_LENGTH)

    def test_a_restated_title_is_not_offered(self):
        todo, project = {"text": "Revise introduction", "notes": ["x"]}, {"name": "Paper"}
        with mock.patch.object(suggest, "_ask", return_value={"response": "Start with the introduction. Produce the revised version."}):
            self.assertEqual(suggest.suggest("m", todo, project, {}, None), "")
        with mock.patch.object(suggest, "_ask", return_value={"response": "Produce the refitted model."}):
            self.assertEqual(suggest.suggest("m", {"text": "Refit the model", "notes": ["x"]}, project, {}, None), "")
        with mock.patch.object(suggest, "_ask", return_value={"response": "Cut the introduction to a page."}):
            self.assertEqual(suggest.suggest("m", todo, project, {}, None), "Cut the introduction to a page.")


class OllamaTests(unittest.TestCase):
    """The real HTTP client against a stand-in server."""

    def setUp(self):
        self.answers, self.seen = {}, []
        test = self

        class Handler(BaseHTTPRequestHandler):
            def reply(self):
                test.seen.append((self.path, self.rfile.read(int(self.headers.get("Content-Length") or 0))))
                status, body, headers = test.answers[self.path]
                self.send_response(status)
                for pair in headers.items():
                    self.send_header(*pair)
                self.end_headers()
                self.wfile.write(body)
            do_GET = do_POST = reply

            def log_message(self, *args):
                pass
        server = HTTPServer(("127.0.0.1", 0), Handler)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        port = mock.patch.object(suggest, "PORT", server.server_port)
        port.start()
        self.addCleanup(port.stop)

    def answer(self, path, body, status=200, **headers):
        self.answers[path] = (status, body if isinstance(body, bytes) else json.dumps(body).encode(), headers)

    def test_only_models_that_run_here(self):
        self.answer("/api/tags", {"models": [
            {"name": "big:70b", "size": 9, "capabilities": ["completion"]},
            {"name": "small:3b", "size": 2},
            {"name": "embed", "size": 1, "capabilities": ["embedding"]},
            {"name": "hosted", "size": 0, "remote_host": "https://ollama.com:443"},
            {"name": "huge:cloud", "size": 0}, {"name": "huge:120b-cloud", "size": 0}, "junk"]})
        self.assertEqual(suggest.models(), ["small:3b", "big:70b"])
        self.assertEqual(suggest.default_model(["small:3b", suggest.PREFERRED]), suggest.PREFERRED)
        self.assertEqual(suggest.default_model(["small:3b", "big:70b"]), "small:3b")
        self.assertIsNone(suggest.default_model([]))

    def test_stays_on_this_mac(self):
        self.assertEqual(suggest.HOST, "127.0.0.1")
        self.answer("/api/tags", b"", status=302, Location="http://example.com/")
        with mock.patch.dict("os.environ", {"http_proxy": "http://192.0.2.1:9", "HTTP_PROXY": "http://192.0.2.1:9"}):
            self.assertEqual(suggest.models(), [])
        self.assertEqual([path for path, _ in self.seen], ["/api/tags"])

    def test_broken_answers(self):
        for status, body in ((200, b"not json"), (200, b"[]"), (500, b"{}"), (200, b'{"models": 3}')):
            self.answer("/api/tags", body, status=status)
            self.assertEqual(suggest.models(), [])
        with mock.patch.object(suggest, "PORT", 1):
            self.assertEqual(suggest.models(), [])

    def test_a_slow_ollama_is_given_up_on(self):
        self.answer("/api/generate", {})
        with mock.patch.object(suggest.http.client.HTTPConnection, "getresponse", side_effect=TimeoutError):
            with self.assertRaises(suggest.Unavailable):
                suggest.suggest("m", {"text": "T", "notes": ["x"]}, {"name": "P"}, {}, None)

    def test_nothing_known_means_no_draft(self):
        with mock.patch.object(suggest, "_ask", return_value={"response": "Cut two pages."}) as ask:
            self.assertEqual(suggest.suggest("m", {"text": "Revise introduction"}, {"name": "P"}, {}, None), "")
            ask.assert_not_called()
            self.assertEqual(suggest.suggest("m", {"text": "Revise introduction"}, {"name": "P"}, {}, None, "Cut"), " two pages.")

    def test_what_the_model_is_told(self):
        with tempfile.TemporaryDirectory() as temp:
            folder = Path(temp)
            (folder / "garden").mkdir()
            (folder / ".git" / "logs").mkdir(parents=True)
            (folder / "garden" / "Planting plan.md").write_text(
                "Beds and dates.\n\nSpring planting starts with the north bed, then beans.\npassword: hunter2 for spring planting\n\n"
                "The shed needs a new lock before anyone stores the tools there.")
            (folder / "diary.md").write_text("An unrelated afternoon, with nothing about the garden in it at all.")
            (folder / "spring planting credentials.md").write_text("Spring planting account, used for planting orders: PRIVATE")
            (folder / ".git" / "planting").write_text("x")
            (folder / ".git" / "logs" / "HEAD").write_text(
                "0 1 A <a@example.com> 1 +0000\tclone: from x\n1 2 A <a@example.com> 2 +0000\tcommit: Add bean dates\n")
            self.answer("/api/generate", {"response": "Start from Planting plan.md and list the beds."})
            text = suggest.suggest(
                "m", {"text": "Plan spring planting", "notes": [{"text": "Two beds."}], "brief": "", "deadline": "2027-03-01"},
                {"name": "Garden", "northstars": ["Grow food"], "notes": [{"text": "Shared with Robin."}]},
                {"nearby": ["Order seeds"], "parent": ["Open the garden"], "steps": ["Measure beds"], "done": ["Clear weeds"]}, folder)
        self.assertEqual(text, "Start from Planting plan.md and list the beds.")
        sent = json.loads(self.seen[0][1])
        for expected in ("Plan spring planting", "Two beds.", "Grow food", "Order seeds", "garden/Planting plan.md",
                         "starts with the north bed", "Add bean dates", "Shared with Robin.", "Open the garden",
                         "Measure beds", "Clear weeds", "2027-03-01"):
            self.assertIn(expected, sent["prompt"])
        for unexpected in ("hunter2", "PRIVATE", "unrelated afternoon", "new lock", "example.com", ".git"):
            self.assertNotIn(unexpected, sent["prompt"])
        self.assertIs(sent["think"], False)


class PassageTests(unittest.TestCase):
    ABOUT = "Plan spring planting"
    TEXT = "Spring planting starts with the north bed and the beans."

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.folder = Path(temp.name)

    def read(self):
        return suggest.passages(self.folder, suggest.file_names(self.folder), self.ABOUT)

    def test_only_readable_files_that_are_on_this_mac(self):
        (self.folder / "data.csv").write_text(self.TEXT)
        (self.folder / "image.md").write_bytes(b"\0" + self.TEXT.encode())
        (self.folder / "api_key.md").write_text(self.TEXT)
        (self.folder / "outside.md").symlink_to(self.folder / "data.csv")
        self.assertEqual(self.read(), [])
        (self.folder / "plan.md").write_text(self.TEXT)
        self.assertEqual(self.read(), [("plan.md", self.TEXT)])
        real = Path.lstat

        def online_only(path):
            info = real(path)
            return mock.Mock(st_mode=info.st_mode, st_flags=suggest.ONLINE_ONLY)
        with mock.patch.object(Path, "lstat", online_only):
            self.assertEqual(self.read(), [])

    def test_lines_that_look_secret_are_left_out(self):
        # Built here so the repository's own privacy check doesn't mistake them for real keys.
        fake_key, fake_hash = "-".join(["sk", "ant", "abcdefgh12345678"]), "a1b2c3d4" * 4
        for secret in ("api" + "_key = abc", "Token: abc", fake_key, fake_hash):
            (self.folder / "plan.md").write_text(f"{self.TEXT}\nspring {secret}")
            self.assertEqual(self.read(), [("plan.md", self.TEXT)], secret)
        (self.folder / "plan.md").write_text(f"{self.TEXT}\nSee notes/a_rather_long_file_name_about_planting.md")
        self.assertIn("a_rather_long_file_name", self.read()[0][1])

    def test_a_few_short_passages_at_most(self):
        (self.folder / "plan.md").write_text("\n\n".join(f"{i} {'word ' * 300}{self.TEXT}" for i in range(30)))
        found = self.read()
        self.assertEqual(len(found), suggest.MAX_PASSAGES)
        for _, text in found:
            self.assertLessEqual(len(text), suggest.MAX_PASSAGE)
            self.assertIn("Spring planting", text)


class RouteTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        old_path, old_conn = db.DB_PATH, db._conn
        db.DB_PATH = Path(self.temp.name) / "agenda.db"
        db._conn = db._connect(db.DB_PATH)
        db.init_schema()

        def restore():
            db._conn.close()
            db.DB_PATH, db._conn = old_path, old_conn
        self.addCleanup(restore)
        project = run(main.create_project(main.ProjectCreate(name="Paper", category="early_stage")))
        self.todo = run(main.create_todo(main.TodoCreate(project_id=project["id"], text="Revise introduction", notes=["Too long."])))
        run(main.create_todo(main.TodoCreate(project_id=project["id"], text="Find the long parts", parent_id=self.todo["id"])))
        run(main.create_todo(main.TodoCreate(project_id=project["id"], text="Pick a journal")))
        patcher = mock.patch.object(suggest, "_ask")
        self.ask = patcher.start()
        self.addCleanup(patcher.stop)
        self.switch(start_with_agent=True, suggest_instructions=True)

    def switch(self, **values):
        features.set_features(db.get_conn(), values)

    def suggest(self, **fields):
        return run(main.agent_start_suggest(self.todo["id"], main.AgentStartSuggest(**fields)))["text"]

    def test_suggest_instructions_off_unchanged(self):
        feature = features.get_feature("suggest_instructions")
        self.assertEqual((feature.default, feature.stage), (False, "labs"))
        for off in ({"suggest_instructions": False}, {"suggest_instructions": True, "start_with_agent": False}):
            self.switch(**off)
            with self.assertRaises(HTTPException) as caught:
                self.suggest()
            self.assertEqual(caught.exception.status_code, 404)
        self.switch(suggest_instructions=False)
        with self.assertRaises(HTTPException):
            run(main.suggest_models())
        self.ask.assert_not_called()
        html = (ROOT / "static" / "index.html").read_text(encoding="utf-8")
        self.assertIn("if (agendaFeature('suggest_instructions') === true) askTimer = setTimeout(ask, wait);", html)
        self.assertEqual(html.count("agent-start/suggest`"), 1)

    def test_uses_the_chosen_model_only_if_it_is_installed(self):
        def ask(method, path, body=None, timeout=3):
            if path == "/api/tags":
                return {"models": [{"name": "a", "size": 1}, {"name": "b", "size": 2}]}
            self.assertIn("not part of this one: Pick a journal\n", body["prompt"])
            self.assertIn("Its steps: Find the long parts\n", body["prompt"])
            return {"response": f"Cut a page, said {body['model']}."}
        self.ask.side_effect = ask
        self.assertEqual(run(main.suggest_models()), {"models": ["a", "b"], "default": "a"})
        self.assertEqual(self.suggest(model="b"), "Cut a page, said b.")
        self.assertEqual(self.suggest(model="somewhere:cloud"), "Cut a page, said a.")

    def test_no_ollama_is_just_empty(self):
        self.ask.side_effect = suggest.Unavailable("no")
        self.assertEqual(self.suggest(), "")
        self.assertEqual(run(main.suggest_models()), {"models": [], "default": None})


if __name__ == "__main__":
    unittest.main()
