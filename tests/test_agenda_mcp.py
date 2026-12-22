"""The agent-integration MCP server, end to end against a real local API."""

import asyncio
import importlib.util
import io
import json
import socket
import tempfile
import threading
import time
import unittest
from unittest import mock
from pathlib import Path

import uvicorn

import db
import main
import meeting_store

_MCP_PATH = Path(__file__).resolve().parent.parent / "agent-integration" / "mcp" / "agenda_mcp.py"
_spec = importlib.util.spec_from_file_location("agenda_mcp", _MCP_PATH)
agenda_mcp = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(agenda_mcp)


class _JsonRequest:
    """Stands in for a FastAPI Request with a JSON body."""

    def __init__(self, payload):
        self.payload = payload

    async def json(self):
        return self.payload


def _free_port() -> int:
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


class AgendaMcpTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.temp = tempfile.TemporaryDirectory()
        cls.old_path, cls.old_conn = db.DB_PATH, db._conn
        db.DB_PATH = Path(cls.temp.name) / "agenda.db"
        db._conn = db._connect(db.DB_PATH)
        db.init_schema()
        port = _free_port()
        config = uvicorn.Config(main.app, host="127.0.0.1", port=port, lifespan="off", log_level="error")
        cls.uvicorn = uvicorn.Server(config)
        cls.thread = threading.Thread(target=cls.uvicorn.run, daemon=True)
        cls.thread.start()
        deadline = time.time() + 10
        while not cls.uvicorn.started and time.time() < deadline:
            time.sleep(0.02)
        cls.client = agenda_mcp.AgendaClient(f"http://127.0.0.1:{port}")
        cls.server = agenda_mcp.Server(agenda_mcp.Agenda(cls.client))

    @classmethod
    def tearDownClass(cls):
        cls.uvicorn.should_exit = True
        cls.thread.join(timeout=5)
        db._conn.close()
        db.DB_PATH, db._conn = cls.old_path, cls.old_conn
        cls.temp.cleanup()

    def setUp(self):
        project = asyncio.run(main.create_project(main.ProjectCreate(name=f"P{self.id()[-12:]}", category="side_project")))
        self.pid = project["id"]
        self._next_id = 0

    # -- helpers ------------------------------------------------------------

    def rpc(self, method, params=None, notify=False):
        self._next_id += 1
        msg = {"jsonrpc": "2.0", "method": method}
        if params is not None:
            msg["params"] = params
        if not notify:
            msg["id"] = self._next_id
        return self.server.handle(msg)

    def call(self, name, **args):
        resp = self.rpc("tools/call", {"name": name, "arguments": args})
        result = resp["result"]
        text = result["content"][0]["text"]
        return result["isError"], text

    def ok(self, name, **args):
        is_error, text = self.call(name, **args)
        self.assertFalse(is_error, text)
        try:
            return json.loads(text)
        except json.JSONDecodeError:
            return text

    def todo(self, tid):
        row = db.get_conn().execute("SELECT * FROM todos WHERE id = ?", (tid,)).fetchone()
        return main._todo_to_dict(row)

    def make(self, text, **fields):
        return asyncio.run(main.create_todo(main.TodoCreate(project_id=self.pid, text=text, **fields)))["id"]

    # -- others -------------------------------------------------------------

    def test_create_todo_with_owner_lists_it_under_others(self):
        msg = self.ok("create_todo", project_id=self.pid, title="Send robustness tables", owner="Alex")
        self.assertIn("Others section", msg)
        self.make("My own task")
        project = self.ok("get_project", project_id=self.pid)
        self.assertTrue(any("Alex: Send robustness tables" in line for line in project["others_todos"]))
        self.assertFalse(any("Send robustness tables" in line for line in project["open_todos"]))
        self.assertTrue(any("My own task" in line for line in project["open_todos"]))

    # -- briefs -------------------------------------------------------------

    def test_briefs_on_create_review_card_and_set_brief(self):
        text = self.ok("create_todo", project_id=self.pid, title="Pick a design",
                       brief="- [Open the page](https://example.com/p)")
        tid = int(text.split("#")[1].split()[0])
        self.assertEqual(self.todo(tid)["brief"], "- [Open the page](https://example.com/p)")
        self.assertEqual(self.ok("get_todo", todo_id=tid)["todo"]["brief"],
                         "- [Open the page](https://example.com/p)")

        text = self.ok("create_review_card", todo_id=tid, title="Review the page", substance="Built it",
                       brief="Check the colours.")
        rid = int(text.split("#")[1].split()[0])
        self.assertEqual(self.todo(rid)["brief"], "Check the colours.")

        self.assertIn("is set", self.ok("set_brief", todo_id=rid, brief="  New brief "))
        self.assertEqual(self.todo(rid)["brief"], "New brief")
        self.assertIn("Removed", self.ok("set_brief", todo_id=rid, brief=""))
        self.assertEqual(self.todo(rid)["brief"], "")
        self.assertNotIn("brief", self.ok("get_todo", todo_id=rid)["todo"])

    # -- custom style ---------------------------------------------------------

    def test_style_tools_read_write_undo(self):
        start = self.ok("get_style")
        self.assertNotIn("switched_off", start)  # always on: no switch to turn on
        self.assertEqual(start["reference"]["style_root"], ":root[data-custom-style][data-scheme]")
        self.assertTrue(any(t["name"] == "--accent" for t in start["reference"]["tokens"]))
        self.assertIn("Prefer tokens", start["how_to"])
        base = start["version"]

        css = ":root[data-custom-style][data-scheme] { --radius: 4px; }\n"
        dry = self.ok("set_style", css=css + "body { background: url(https://example.invalid/x.png); }",
                      summary="Square corners", dry_run=True)
        self.assertIn("Nothing was saved", dry["dry_run"])
        self.assertEqual(len(dry["removed"]), 1)
        self.assertEqual(self.ok("get_style")["version"], base)

        done = self.ok("set_style", css=css, summary="Square corners")
        self.assertTrue(done["changed"])
        self.assertIn("revert_style", done["undo"])
        self.assertEqual(done["last_change"]["by"], "an agent")
        self.assertEqual(self.ok("get_style")["css"], css)

        hist = self.ok("style_history", limit=3)["versions"]
        self.assertEqual(hist[0]["summary"], "Square corners")
        back = self.ok("revert_style")
        self.assertEqual(back["css"], self.ok("style_history", limit=3)["versions"][0]["css"])
        self.assertNotEqual(back["css"], css)
        again = self.ok("revert_style", version=done["version"])
        self.assertEqual(again["css"], css)

        is_error, text = self.call("set_style", css="a { color: red", summary="Broken")
        self.assertTrue(is_error)
        self.assertIn("never closed", text)
        is_error, text = self.call("set_style", summary="No css")
        self.assertTrue(is_error)
        self.assertIn("empty string removes", text)
        cleared = self.ok("set_style", css="", summary="Remove the style")
        self.assertEqual(cleared["css"], "")

    # -- protocol -----------------------------------------------------------

    def test_initialize_negotiates_version_and_sends_instructions(self):
        result = self.rpc("initialize", {"protocolVersion": "2025-06-18", "capabilities": {}})["result"]
        self.assertEqual(result["protocolVersion"], "2025-06-18")
        self.assertIn("tools", result["capabilities"])
        self.assertIn("in_progress", result["instructions"])
        unknown = self.rpc("initialize", {"protocolVersion": "1999-01-01"})["result"]
        self.assertEqual(unknown["protocolVersion"], agenda_mcp.SUPPORTED_PROTOCOL_VERSIONS[0])

    def test_notifications_get_no_response_and_unknown_methods_error(self):
        self.assertIsNone(self.rpc("notifications/initialized", notify=True))
        self.assertEqual(self.rpc("resources/list")["error"]["code"], -32601)

    def test_serve_reads_lines_and_reports_parse_errors(self):
        out = io.StringIO()
        self.server.serve(io.StringIO('{"jsonrpc":"2.0","id":1,"method":"ping"}\nnot json\n'), out)
        lines = [json.loads(l) for l in out.getvalue().splitlines()]
        self.assertEqual(lines[0], {"jsonrpc": "2.0", "id": 1, "result": {}})
        self.assertEqual(lines[1]["error"]["code"], -32700)

    def test_no_tool_can_set_in_progress(self):
        tools = self.rpc("tools/list")["result"]["tools"]
        for tool in tools:
            self.assertNotIn("in_progress", tool["inputSchema"]["properties"], tool["name"])
        tid = self.make("Task")
        is_error, text = self.call("start_work", todo_id=tid, in_progress=True)
        self.assertTrue(is_error)
        self.assertIn("Unknown argument", text)
        self.assertFalse(self.todo(tid)["in_progress"])

    def test_argument_types_are_checked(self):
        is_error, text = self.call("get_todo", todo_id="12")
        self.assertTrue(is_error)
        self.assertIn("integer", text)
        is_error, _ = self.call("get_todo")
        self.assertTrue(is_error)

    def test_unreachable_agenda_is_a_tool_error(self):
        server = agenda_mcp.Server(agenda_mcp.Agenda(agenda_mcp.AgendaClient(f"http://127.0.0.1:{_free_port()}")))
        resp = server.handle({"jsonrpc": "2.0", "id": 1, "method": "tools/call",
                              "params": {"name": "list_projects", "arguments": {}}})
        self.assertTrue(resp["result"]["isError"])
        self.assertIn("open the Agenda app", resp["result"]["content"][0]["text"])

    # -- meetings -----------------------------------------------------------

    def _meeting(self, transcript):
        conn = db.get_conn()
        # A day apart: recordings at the same time would be one meeting.
        day = conn.execute("SELECT COUNT(*) FROM meetings").fetchone()[0] + 1
        mid = meeting_store.create(
            conn, title="GMT20261208 Recording", started_at=f"2026-11-{day:02d}T14:00:00-05:00",
            duration_seconds=1800, transcript=transcript,
            participants=[{"name": "Alex"}, {"name": "Sam"}],
        )
        meeting_store.set_tag(conn, mid, self.pid, "tagged")
        return mid

    def test_prompt_lists_and_points_at_the_review_tool(self):
        init = self.rpc("initialize", {"protocolVersion": "2025-06-18"})["result"]
        self.assertIn("prompts", init["capabilities"])
        prompts = self.rpc("prompts/list")["result"]["prompts"]
        self.assertEqual([p["name"] for p in prompts], ["meeting_review"])
        got = self.rpc("prompts/get", {"name": "meeting_review", "arguments": {"meeting_id": "M7"}})["result"]
        text = got["messages"][0]["content"]["text"]
        self.assertIn("start_meeting_review with meeting_id 7", text)
        self.assertIn("clarifying questions before drafting", text)
        self.assertIn("error", self.rpc("prompts/get", {"name": "meeting_review", "arguments": {"meeting_id": "x"}}))

    def test_meeting_tools_round_trip(self):
        lines = "\n".join(f"[0:{i // 60:02d}:{i % 60:02d}] Alex: line {i} about the survey." for i in range(3000))
        mid = self._meeting(lines)
        listed = self.ok("list_meetings", project_id=self.pid)
        self.assertEqual(listed["meetings"][0]["id"], mid)
        self.assertEqual(self.ok("list_meetings", query="nothingmatcheshere"), "No meetings match.")

        page = self.ok("get_meeting", meeting_id=mid, transcript_chars=5000)
        self.assertTrue(page["transcript"].endswith("\n"))
        self.assertLessEqual(len(page["transcript"]), 5000)
        nxt = self.ok("get_meeting", meeting_id=mid, transcript_offset=page["transcript_next_offset"])
        self.assertTrue(nxt["transcript"].startswith("[0:"))

        start = self.ok("start_meeting_review")
        self.assertEqual(start["meeting"]["id"], mid)
        self.assertIn(f"M{mid}", start["workflow"])
        self.assertIn("Fix the transcript before anything else uses it", start["workflow"])
        self.assertIn("Check your premises with the user", start["workflow"])
        self.assertIn("offer a shareable summary page for the other attendees", start["workflow"])
        self.assertIn("never send it, or\n   anything else, to attendees", start["workflow"])

        other = asyncio.run(main.create_project(main.ProjectCreate(name="Other P", category="side_project")))["id"]
        self.assertIn("Other P", self.ok("tag_meeting", meeting_id=mid, project_id=other))
        self.ok("record_meeting_review", meeting_id=mid, summary="We chose the survey design.",
                decisions=["Use the two-wave survey (Alex, Sam agreed)"], title="Survey design")
        project = self.ok("get_project", project_id=other)
        self.assertEqual(project["recent_meetings"][0]["decisions"], ["Use the two-wave survey (Alex, Sam agreed)"])
        self.assertIn("Other P", self.ok("tag_meeting", meeting_id=mid, project_id=self.pid, tagged=False))
        self.assertEqual(self.ok("list_meetings", unreviewed_only=True), "No meetings match.")
        self.assertIn("no unreviewed meetings", self.ok("start_meeting_review"))

    def test_meeting_shred_trial_report(self):
        self.assertIn("hasn't been switched on", self.ok("meeting_shred_trial"))
        asyncio.run(main.update_meeting_shred_trial(main.MeetingTrialSwitch(enabled=True)))
        try:
            report = self.ok("meeting_shred_trial")
            self.assertIn("would-be loss(es)", report["verdict"])
            self.assertEqual(report["would_be_losses"]["events"], 0)
            self.assertIn("met", report["switch_bar"])
        finally:
            asyncio.run(main.update_meeting_shred_trial(main.MeetingTrialSwitch(enabled=False)))

    def test_get_meeting_reads_the_combined_transcript(self):
        mid = self._meeting("[0:00:01] Alex: the intervals cross zero.")
        combined = {
            "key": f"{mid},{mid + 1}", "meeting_ids": [mid, mid + 1], "primary_meeting_id": mid,
            "current": True, "markdown": "# Sync (combined)\n\n**[00:01] Alex:** the intervals ⟦iPhone: cross | Mac: crossed⟧ zero.\n",
            "agreement": 0.9, "settled": 3,
            "open_questions": [{"id": "P1", "start": 1.0, "speaker": "S1", "readings": {"iPhone": "cross", "Mac": "crossed"}}],
        }
        with mock.patch.object(main.meeting_store, "combined_for", return_value=combined):
            got = self.ok("get_meeting", meeting_id=mid)
        self.assertTrue(got["transcript_is_combined"])
        self.assertIn("⟦iPhone: cross | Mac: crossed⟧", got["transcript"])
        self.assertEqual(got["combined"]["recordings"], [f"M{mid}", f"M{mid + 1}"])
        self.assertEqual(got["combined"]["open_questions"][0]["readings"]["Mac"], "crossed")
        with mock.patch.object(main.meeting_store, "combined_for", return_value={**combined, "current": False}):
            stale = self.ok("get_meeting", meeting_id=mid)
        self.assertNotIn("transcript_is_combined", stale)
        self.assertIn("cross zero", stale["transcript"])
        self.assertIn("combined.current is false", self.ok("start_meeting_review", meeting_id=mid)["workflow"])
        # Leave no unreviewed meeting behind for the other tests.
        self.ok("record_meeting_review", meeting_id=mid, summary="Checked.")

    def test_get_meeting_returns_bookmarks(self):
        with tempfile.TemporaryDirectory() as folder:
            with open(f"{folder}/meeting.json", "w") as f:
                json.dump({"bookmarks": [
                    {"id": "b2", "label": "  ", "time": 1805.0528},
                    {"id": "b1", "label": "Budget slide", "time": 65.4},
                    {"id": "bad", "label": "x", "time": "soon"},
                ]}, f)
            conn = db.get_conn()
            mid = meeting_store.create(
                conn, title="Sync", started_at="2026-12-08T14:00:00-05:00", source="iphone",
                duration_seconds=1900, transcript="[0:00:01] Alex: hello.", folder=folder,
            )
            got = self.ok("get_meeting", meeting_id=mid)
            self.assertEqual(got["bookmarks"], [
                {"seconds": 65.4, "at": "[0:01:05]", "label": "Budget slide"},
                {"seconds": 1805.1, "at": "[0:30:05]", "label": ""},
            ])
            # Later pages carry only the transcript.
            self.assertNotIn("bookmarks", self.ok("get_meeting", meeting_id=mid, transcript_offset=5))
            workflow = self.ok("start_meeting_review", meeting_id=mid)["workflow"]
            self.assertIn("bookmarks are moments the user flagged", workflow)
            # Kept outputs carry no transcript timestamps (raw content may be shredded).
            self.assertIn("never put them in anything kept", workflow)
            self.assertNotIn("[screen 0:12:34]", workflow)
            self.ok("record_meeting_review", meeting_id=mid, summary="Checked.")
        # No meeting.json (e.g. a Zoom import): no bookmarks key.
        mid = self._meeting("[0:00:01] Alex: hi.")
        self.assertNotIn("bookmarks", self.ok("get_meeting", meeting_id=mid))
        self.ok("record_meeting_review", meeting_id=mid, summary="Checked.")

    def test_correct_meeting_transcript_parses_and_reports(self):
        mid = self._meeting("[0:00:01] Alex: Jordyn has the compost tee data.")
        text = self.ok("correct_meeting_transcript", meeting_id=mid,
                       corrections=["Jordyn => Jordan", " compost tee =>compost tea", "nothere => x"])
        self.assertIn("Jordyn => Jordan: 1x", text)
        self.assertIn("Not found (check spelling or case): nothere", text)
        got = self.ok("get_meeting", meeting_id=mid)
        self.assertIn("Jordan has the compost tea data", got["transcript"])
        self.assertEqual(len(got["corrections_applied"]), 2)
        is_error, msg = self.call("correct_meeting_transcript", meeting_id=mid, corrections=["no arrow"])
        self.assertTrue(is_error)
        self.assertIn("wrong => right", msg)
        self.ok("record_meeting_review", meeting_id=mid, summary="Data handoff.")  # leave none unreviewed
        # A later meeting with the same mishearing gets it as a suggestion.
        later = self._meeting("[0:00:02] Sam: jordyn again.")
        got = self.ok("get_meeting", meeting_id=later)
        self.assertEqual(got["known_corrections"], [f"Jordyn => Jordan (1× here; fixed in M{mid})"])
        self.assertIn("known_corrections", self.ok("start_meeting_review", meeting_id=later)["workflow"])
        self.ok("record_meeting_review", meeting_id=later, summary="Again.")
        # A near miss of the term is a lower-confidence guess, with an example line.
        near = self._meeting("[0:00:03] Sam: ask Jordann.")
        got = self.ok("get_meeting", meeting_id=near)
        self.assertEqual(got["possible_corrections"],
                         ['Jordann => Jordan? (1× here; e.g. "[0:00:03] Sam: ask Jordann.")'])
        self.assertIn("possible_corrections", self.ok("start_meeting_review", meeting_id=near)["workflow"])
        self.ok("record_meeting_review", meeting_id=near, summary="Near.")

    def test_update_project_context_needs_approval_and_appends(self):
        is_error, text = self.call("update_project_context", project_id=self.pid, user_approval=" ",
                                   add_northstars=["x"])
        self.assertTrue(is_error)
        self.ok("update_project_context", project_id=self.pid, user_approval="yes add it",
                add_northstars=["Keep surveys short"], add_paths=["notes/survey/"])
        project = self.ok("get_project", project_id=self.pid)
        self.assertEqual(project["northstars"], ["Keep surveys short"])
        self.assertEqual(project["paths"], ["notes/survey/"])
        self.assertIn("yes add it", project["recent_notes"][0]["text"])


    # -- reads --------------------------------------------------------------

    def test_get_todo_returns_pickup_context(self):
        parent = self.make("Parent")
        child = self.make("Child", parent_id=parent, paths=["src/x.py"])
        self.make("Grandchild", parent_id=child)
        self.ok("add_note", todo_id=child, text="Older note")
        self.ok("add_note", todo_id=child, text="Newest note")
        self.ok("add_note", project_id=self.pid, text="Project note")
        asyncio.run(main.update_project(self.pid, main.ProjectUpdate(northstars=["Goal"])))

        ctx = self.ok("get_todo", todo_id=child)
        self.assertEqual(ctx["todo"]["title"], "Child")
        self.assertEqual(ctx["todo"]["paths"], ["src/x.py"])
        self.assertEqual([n["text"] for n in ctx["todo"]["notes"]], ["Newest note", "Older note"])
        self.assertEqual(ctx["ancestors"], [{"id": parent, "title": "Parent"}])
        self.assertEqual([c["title"] for c in ctx["open_children"]], ["Grandchild"])
        self.assertEqual(ctx["project"]["northstars"], ["Goal"])
        self.assertEqual(ctx["project"]["recent_notes"][0]["text"], "Project note")

    def test_get_todo_lists_links_from_tools(self):
        todo = self.make("Read it")
        self.assertNotIn("links", self.ok("get_todo", todo_id=todo)["todo"])
        asyncio.run(main.put_todo_links("reports", main.TodoLinksUpdate(
            links=[{"todo": todo, "url": "https://example.com/r", "title": "Report"}])))
        self.assertEqual(self.ok("get_todo", todo_id=todo)["todo"]["links"],
                         [{"title": "Report", "url": "https://example.com/r"}])

    def test_get_project_outline_hides_later_and_completed(self):
        keep = self.make("Keep")
        self.make("Sub", parent_id=keep)
        self.make("Parked", for_later=True)
        done = self.make("Done")
        asyncio.run(main.complete_todo(done))
        proj = self.ok("get_project", project_id=self.pid)
        self.assertEqual(proj["open_todos"], [f"#{keep} Keep", f"  #{keep + 1} Sub"])
        self.assertEqual(proj["later_todos_hidden"], 1)
        with_later = self.ok("get_project", project_id=self.pid, include_later=True)
        self.assertTrue(any("Parked [for_later]" in line for line in with_later["open_todos"]))

    def test_search_and_list_projects(self):
        tid = self.make("Zebrafish pipeline")
        found = self.ok("search_todos", query="zebrafish")
        self.assertEqual([r["id"] for r in found["results"]], [tid])
        self.assertEqual(found["results"][0]["project"]["id"], self.pid)
        self.ok("start_work", todo_id=tid)
        listed = {p["id"]: p for p in self.ok("list_projects")["projects"]}
        self.assertEqual(listed[self.pid]["running_todos"], [tid])

    def test_touched_flag_marks_unfinished_idle_work(self):
        tid = self.make("Half done")
        fresh = self.make("Untouched")
        self.ok("start_work", todo_id=tid)
        db.get_conn().execute(
            "UPDATE todos SET active_since = '2026-01-01T00:00:00+00:00' WHERE id = ?",
            (tid,))
        # Still running: touched, but not a pickup candidate yet.
        self.assertNotIn("touched", self.ok("get_todo", todo_id=tid)["todo"].get("flags", []))
        self.ok("close_out", todo_id=tid, note="Stopping partway.")
        self.assertIn("touched", self.ok("get_todo", todo_id=tid)["todo"]["flags"])
        self.assertNotIn("touched", self.ok("get_todo", todo_id=fresh)["todo"].get("flags", []))
        listed = {p["id"]: p for p in self.ok("list_projects")["projects"]}
        self.assertEqual(listed[self.pid]["touched_todos"], [tid])

    # -- writes -------------------------------------------------------------

    def test_start_work_sets_running_only(self):
        tid = self.make("Task", in_progress=True)
        text = self.ok("start_work", todo_id=tid)
        self.assertIn("left alone", text)
        todo = self.todo(tid)
        self.assertTrue(todo["running"])
        self.assertTrue(todo["in_progress"])

    def test_start_work_refuses_completed_todo(self):
        tid = self.make("Done")
        asyncio.run(main.complete_todo(tid))
        is_error, _ = self.call("start_work", todo_id=tid)
        self.assertTrue(is_error)
        self.assertFalse(self.todo(tid)["running"])

    def test_create_todo_enforces_title_length_and_never_later(self):
        is_error, text = self.call("create_todo", project_id=self.pid, title="one two three four five six seven eight nine")
        self.assertTrue(is_error)
        self.assertIn("8 words", text)
        text = self.ok("create_todo", project_id=self.pid, title="Short task", notes=["Detail"], start_work=True)
        tid = int(text.split("#")[1].split()[0])
        todo = self.todo(tid)
        self.assertFalse(todo["for_later"])
        self.assertTrue(todo["running"])
        self.assertEqual(todo["notes"][0]["text"], "Detail")
        self.assertEqual(todo["notes"][0]["author"], "agent")
        self.assertTrue(todo["notes"][0]["ts"])

    def test_create_todo_follows_antecedent(self):
        first = self.make("First")
        second = self.make("Second")  # prepends: order is Second, First
        text = self.ok("create_todo", project_id=self.pid, title="After second", follows_todo_id=second)
        new = int(text.split("#")[1].split()[0])
        rows = db.get_conn().execute(
            "SELECT id FROM todos WHERE project_id = ? AND parent_id IS NULL AND for_later = 0 "
            "ORDER BY display_order, id", (self.pid,)).fetchall()
        self.assertEqual([r["id"] for r in rows], [second, new, first])

    def test_create_todo_after_parked_antecedent_goes_to_main_list(self):
        parked = self.make("Parked", for_later=True)
        text = self.ok("create_todo", project_id=self.pid, title="Follow-up", follows_todo_id=parked)
        new = int(text.split("#")[1].split()[0])
        self.assertIn("parked in Later", text)
        self.assertFalse(self.todo(new)["for_later"])

    def test_review_card_is_top_child_unless_parked(self):
        work = self.make("Work")
        self.make("Existing child", parent_id=work)
        self.ok("create_review_card", todo_id=work, title="Review layout", substance="Built it",
                decisions="Picked A", your_check="Look at it")
        children = db.get_conn().execute(
            "SELECT * FROM todos WHERE parent_id = ? ORDER BY display_order, id", (work,)).fetchall()
        review = main._todo_to_dict(children[0])
        self.assertEqual(review["text"], "Review layout")
        self.assertTrue(review["awaiting_review"])
        self.assertFalse(review["for_later"])
        self.assertEqual([n["text"] for n in review["notes"]],
                         ["Substance: Built it", "Decisions: Picked A", "Your check: Look at it"])
        self.assertIn(f"todo #{work}", review["paths"])

        parked = self.make("Parked", for_later=True)
        text = self.ok("create_review_card", todo_id=parked, title="Review parked", substance="x")
        rid = int(text.split("#")[1].split()[0])
        review = self.todo(rid)
        self.assertIsNone(review["parent_id"])
        self.assertFalse(review["for_later"])

    def test_close_out_without_completing(self):
        tid = self.make("Task")
        self.ok("start_work", todo_id=tid)
        is_error, _ = self.call("close_out", todo_id=tid)
        self.assertTrue(is_error)  # a note is required
        self.ok("close_out", todo_id=tid, note="Did X; next Y.")
        todo = self.todo(tid)
        self.assertFalse(todo["running"])
        self.assertFalse(todo["completed"])
        self.assertEqual(todo["notes"][0]["text"], "Did X; next Y.")
        self.assertEqual(todo["notes"][0]["author"], "agent")

    def test_close_out_completion_needs_basis_and_rollup(self):
        tid = self.make("Task")
        is_error, _ = self.call("close_out", todo_id=tid, note="n", complete=True, project_rollup="r")
        self.assertTrue(is_error)
        is_error, _ = self.call("close_out", todo_id=tid, note="n", complete=True, completion_basis="user_approved")
        self.assertTrue(is_error)
        self.assertFalse(self.todo(tid)["completed"])
        self.ok("close_out", todo_id=tid, note="Final note", complete=True,
                completion_basis="agent_created_request_verified", project_rollup="Delivered X.")
        todo = self.todo(tid)
        self.assertTrue(todo["completed"])
        self.assertFalse(todo["running"])
        project = asyncio.run(main.list_projects(include_archived=False, todo_notes="full"))
        notes = next(p for ps in project["projects"].values() for p in ps if p["id"] == self.pid)["notes"]
        self.assertEqual(notes[0]["text"], "Delivered X.")

    def test_park_in_later_needs_quote_and_top_level(self):
        root = self.make("Root")
        child = self.make("Child", parent_id=root)
        is_error, _ = self.call("park_in_later", todo_id=root, user_approval="  ")
        self.assertTrue(is_error)
        is_error, _ = self.call("park_in_later", todo_id=child, user_approval="park it")
        self.assertTrue(is_error)
        self.ok("park_in_later", todo_id=root, user_approval="yes, park the root")
        todo = self.todo(root)
        self.assertTrue(todo["for_later"])
        self.assertIn("yes, park the root", todo["notes"][0]["text"])

    def test_add_note_needs_exactly_one_target(self):
        tid = self.make("Task")
        is_error, _ = self.call("add_note", text="x")
        self.assertTrue(is_error)
        is_error, _ = self.call("add_note", text="x", todo_id=tid, project_id=self.pid)
        self.assertTrue(is_error)



class McpSetupEndpointTests(unittest.IsolatedAsyncioTestCase):
    async def test_reports_bundled_python_and_server_path(self):
        setup = await main.mcp_setup()
        self.assertTrue(setup["available"])
        server = setup["client_config"]["mcpServers"]["agenda"]
        self.assertEqual(server["args"][:2], ["-I", "-B"])
        self.assertEqual(Path(server["args"][2]).resolve(), _MCP_PATH)
        self.assertIn("claude mcp add --scope user agenda -- ", setup["claude_code_command"])
        self.assertNotIn("env", server)

    async def test_non_default_port_sets_agenda_url(self):
        import os
        from unittest import mock
        with mock.patch.dict(os.environ, {"AGENDA_PORT": "8562"}):
            setup = await main.mcp_setup()
        server = setup["client_config"]["mcpServers"]["agenda"]
        self.assertEqual(server["env"], {"AGENDA_URL": "http://127.0.0.1:8562"})
        self.assertIn("--env AGENDA_URL=http://127.0.0.1:8562 agenda", setup["claude_code_command"])


if __name__ == "__main__":
    unittest.main()
