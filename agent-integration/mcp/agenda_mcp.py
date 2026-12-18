#!/usr/bin/env python3
"""Agenda MCP server: the local Agenda API as MCP tools, over stdio.

Standard library only (Python 3.9+), so any agent client that can start a
local process can use it without installing anything. It talks to the
running Agenda app at AGENDA_URL (default http://127.0.0.1:8552).

The tools follow the agent workflow in this pack, and some of its rules are
enforced here rather than left to the agent:

- No tool sets or clears `in_progress`; that flag belongs to the user.
- `start_work` sets the agent-owned `running` flag; `close_out` always
  leaves a lab note and clears `running` (or completes the todo).
- Completing a todo needs a stated basis (the user approved it, or the agent
  created the todo for a request and verified the work) plus a project
  rollup note.
- New todos are never placed in `Later…`; `park_in_later` needs the user's
  approval quoted.
- Notes are appended, never replaced. Todo titles are at most eight words.

Register it with an MCP client as a stdio server, for example:

    claude mcp add agenda -- python3 /path/to/agent-integration/mcp/agenda_mcp.py
"""

from __future__ import annotations

import json
import os
from datetime import datetime, timezone
import sys
import urllib.error
import urllib.parse
import urllib.request
from typing import Any, Callable, Dict, List, Optional

SERVER_NAME = "agenda"
SERVER_VERSION = "1.0.0"
SUPPORTED_PROTOCOL_VERSIONS = ("2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05")
DEFAULT_URL = "http://127.0.0.1:8552"
TIMEOUT_SECONDS = 8
MAX_TITLE_WORDS = 8
MEETING_PAGE_CHARS = 60000

INSTRUCTIONS = """\
Agenda is the user's local project tracker. Workflow:
- Pickup: get_todo (or search_todos to find it) gives the todo, its notes, and
  the project's northstars, paths and recent notes. Read northstars first.
  Summarize and propose a plan; wait for the user's go-ahead before changing
  anything.
- Work the user asked for without naming a todo: search_todos first. Reuse
  an open todo that clearly is this work; otherwise create_todo with
  start_work=true and say "Tracking this as Agenda #N on <project>". Ask when
  several todos or projects could fit. Skip this for questions and read-only
  checks.
- Call start_work immediately before the first change (edit, commit, deploy,
  job), not after. Agenda clears running after 12 hours with no activity from
  you on the todo; call start_work again if you come back to it.
- Closeout: create any approved follow-ups first, then close_out with a terse
  2-4 sentence note. Complete only with the user's approval, or for a todo you
  created for their request once the work is verified.
- Use create_review_card only when a decision or judgment is left that only
  the user can make, never for checks you can run yourself.
- When a todo needs the user to open something (an artifact, doc, render),
  give it a brief: a few lines of markdown pinned atop its dialog, with each
  link on its own list line so it shows as a button. Say what to open and
  what to decide; no status history (that goes in notes).
- A todo flagged touched was worked on before (in progress or running for
  20 s or more) and left unfinished, with nobody on it now: a candidate to
  pick up. list_projects gives each project's touched todos.
- in_progress is the user's flag; there is no tool to change it. Later... is
  the user's parking area; park_in_later needs their explicit approval.
- Meetings: transcripts live in Agenda, tagged with projects. To answer what
  was said or decided about a project, use list_meetings / get_meeting. When
  the user wants to go through a meeting (review, process, debrief), call
  start_meeting_review and follow the steps it returns.
- How Agenda looks: when the user asks to restyle their board (colours,
  fonts, sizes, "make it look like ..."), call get_style, then set_style
  with the whole stylesheet, changing only what they asked for. Tell them
  what changed and that undoing is one step (revert_style, or Undo in
  Settings > Appearance).
"""

STYLE_OFF = (
    "Custom style is switched off on this board, so nothing shows yet. Ask the user to "
    "turn on Settings > Labs > Custom style (a style you save now appears as soon as it's on)."
)

STYLE_GUIDE = """\
How to change how Agenda looks:
1. Work from the current css below: keep the user's existing rules and change
   only what they asked for. set_style replaces the whole stylesheet.
2. Prefer tokens (CSS custom properties in reference.tokens) to restyling
   parts: a token keeps every state, contrast and both looks consistent, and
   tokens stay stable across Agenda updates. Use hooks (reference.hooks) for
   what no token covers; other class names may change in an update.
3. Start every selector with the style root (reference.style_root), or put
   [data-scheme="dark"] / [data-scheme="light"] in place of [data-scheme]
   for one scheme. Give dark mode its own colours when you change colours.
4. Nothing may load from the network: no web fonts, @import, or url() other
   than data:. Use fonts already on the Mac (system-ui, ui-serif,
   ui-monospace, ui-rounded, or installed fonts by name).
5. Small, reviewable changes: one set_style per request, with a summary the
   user will recognise. Use dry_run to check what would be removed.
6. Afterwards, tell the user what changed and how to undo it: ask you to
   revert (revert_style), or press Undo in Settings > Appearance. If a style
   ever hides Settings, Esc pressed three times pauses it.
"""

MEETING_REVIEW_WORKFLOW = """\
Post-meeting review of meeting M{meeting_id}. The point: enrich each
project's context, lose no idea or commitment, record decisions where the
user and their collaborators will see them, and turn action items into
tracked work that agents can start on. Work in these steps, in order.

What you write must stand on its own: Agenda can shred the raw recording
and transcript after review. Transcript timestamps ("[h:mm:ss]") are for
finding things while you review (bookmarks, screens, questions to the
user); never put them in anything kept: the review, lab notes, todo notes,
pages. Paraphrase what was said; quote the meeting only for a
non-standard phrase that has no good plain substitute.

1. Read everything before saying anything.
   - get_meeting(M{meeting_id}); keep calling with transcript_offset until
     there is no transcript_next_offset. Read notes, chat and screens (text
     read from shared screens, "[h:mm:ss] screen: ...") too.
   - bookmarks are moments the user flagged while recording (on this
     recording's clock), often with no label: something on screen to look
     at, a decision, a point to come back to. Read the transcript around
     each one and work out why it was set. When a video of the meeting
     exists (e.g. a Zoom recording of a screen share), offer to pull a
     frame at each bookmark; ask the user if you can't tell why it is there.
   - If it has a "combined" transcript, the meeting was recorded on several
     of the user's devices and Agenda has already lined the recordings up
     and settled what one of them heard clearly. When transcript_is_combined
     is true, the transcript you get is the combined one (each unsettled
     passage is marked ⟦device: reading | ...⟧); its open_questions are the
     only transcription questions to ask about. Apply corrections to combined.primary_meeting_id. If
     combined.current is false, a recording changed since: say so and also
     read the recordings themselves.
   - Otherwise, if it lists overlaps, the same meeting was also recorded
     elsewhere (e.g. on the phone and in Zoom): get_meeting those too. Use
     the better transcript as primary (Zoom's speaker labels are reliable; a
     phone's can be wrong), the other to fill gaps. Recordings that share a
     session_id were made on purpose on several of the user's devices: keep
     all of them, settle unclear words and speakers from whichever recording
     heard them clearly, and ask the user only about what none of them
     settles. For other overlaps, tell the user and offer to remove the
     duplicate.
   - get_project (notes_limit 15, include_later true) for every tagged and
     suggested project. Northstars, notes and todos tell you who people are,
     what was already decided, and where new work belongs.
   - list_meetings for each tagged project: earlier decisions this meeting
     may confirm, change or reverse.

2. Fix the transcript before anything else uses it.
   Start from known_corrections in get_meeting: fixes earlier reviews made
   whose wrong form appears here again. Apply the ones that fit this
   meeting's context (drop the trailing "(… here; fixed in M…)"); skip any
   where the wrong form is a real word used correctly here. Then check
   possible_corrections: spellings here that look or sound like a term an
   earlier review corrected to, each with an example line. These are
   guesses, never apply them unread: search the transcript for each one
   and fix only the places where the term is what was meant (the same
   spelling can be an ordinary word elsewhere). Then build a
   glossary from the projects (people's names, datasets, tools,
   terms in northstars, notes and todos) and the participant list. Find
   likely mis-transcriptions: names, jargon, acronyms, numbers. Apply the
   obvious ones now with correct_meeting_transcript ("wrong => right"; the
   original is kept, so this is reversible). Put the uncertain ones in the
   step 3 questions. Work from the corrected text from here on.

3. Check your premises with the user. Write nothing else yet.
   Ask every question whose answer would change what you record, in ONE
   numbered batch, most consequential first, at most 10, each with your
   best guess so the user can answer "yes" or a word. Cover:
   - Projects: which to tag (it can be several), with your guess.
   - Uncertain transcriptions that matter; quote the line and timestamp.
   - Who said it, where a wrong speaker label would change who owns or
     decided something.
   - References you can't resolve from Agenda ("the Friday deadline").
   - Commitments with an unclear owner or due date; work that may already
     be done.
   - Whether something tentative was decided; unresolved disagreements.
   Use a multiple-choice question tool if you have one. If nothing is
   uncertain, say so and go on. Never present a guess as fact. Wait for the
   answers (the user may say "go with your guesses").

4. Draft the review and show it. Still write nothing.
   Another tool's summary in the notes (e.g. Zoom's AI summary and next
   steps) shows good shape and coverage: use it as a checklist so nothing
   it caught is missed, but verify every item against the transcript and
   the projects. Such summaries lack context: they misspell names and
   datasets, can't tell which project a task belongs to or whether it is
   already done, and assign everything to the host.
   - Summary: 3-5 sentences: why the meeting happened, what came of it.
   - Discussed: one self-contained sentence per topic.
   - Decisions: what was decided, who agreed, the project(s) affected;
     mark "(tentative)" where it isn't settled. When a decision changes an
     earlier one, a northstar or a lab note, say so and quote it. Never omit
     a decision because it is awkward; never present an idea as a decision.
   - Ideas raised but not decided, attributed. Keep every one with
     potential: losing ideas is what this step prevents.
   - Action items, each with owner (the user, a named person, unassigned),
     what, project, due date if said, and where it goes. search_todos first:
     an item an open todo already covers becomes a note or child on it, not
     a duplicate.
       * the user's items: a new todo (say which parent or which todo it
         follows, and why) or a note on the existing todo;
       * other people's items: a todo with owner=<their name> (the
         project's Others section: what to expect from whom);
       * todos the meeting finished or made obsolete: propose completing
         them (needs the user's explicit yes).
   - Lab notes: one per tagged project, 2-4 sentences specific to it,
     ending "(meeting M{meeting_id}, <date>)". Decisions that change a
     project's direction go in its note, so collaborators see them.
   - Say what was on screen where it matters (the document, the figure),
     without a timestamp.
   - Project context: northstar or path additions, as proposals only.
   - Open questions the meeting left.
   Ask the user to approve or edit; point out the 1-3 items you are least
   sure of.

5. Apply what was approved, then report it.
   - tag_meeting for each confirmed project (tagged=false for wrong
     suggestions); record_meeting_review with the approved text.
   - add_note on each project; create_todo for each item (title at most 8
     words; notes: the context, who asked, due date, what was said
     (paraphrased, no timestamp), "From meeting M{meeting_id}"); add_note on existing
     todos the meeting touched; update_project_context only for approved
     additions; close_out with complete only where the user said yes.
   - Report every write with its id (#todo, project, meeting).

6. Offer to start agents on the user's action items.
   Sort the user's new items: (a) an agent can do it now, without
   questions (research, drafting, analysis, code, data pulls, text for the
   user to send); (b) an agent could, after a question or two; (c) only the
   user can (relationships, judgment calls, signed-in or physical actions).
   Offer to launch every (a) item now as parallel sub-agents, each given the
   todo id, the goal, the meeting context it needs (decisions, quotes, who
   expects what), the project's northstars as constraints, and the Agenda
   pickup rules (start_work before changing anything, close_out with a
   note). Then ask the (b) questions in one batch and launch those once
   answered. Launch nothing without the user's go-ahead; say what (c)
   leaves with the user. Never send messages to other people for the user.

7. Optional: offer a shareable summary page for the other attendees.
   Only when the meeting had participants besides the user, and only if
   you can publish a private page the user shares themselves (e.g. a
   claude-artifacts page). Ask first; publish nothing unasked. The page:
   - Holds only the approved review: who met and when, a 2-3 sentence
     summary, next steps with dates, a timeline where the meeting set one,
     decisions, action items, ideas and open questions. No transcript
     times: the recording may not be kept.
   - Action items per owner, with a filter by person and a "copy as
     checklist" button, so each attendee takes their own list away.
   - Questions the meeting left for a specific attendee, which they can
     answer in the page (use the page's own database if the tool offers
     one); read the answers back to the user later, never act on them
     unasked.
   - Leaves out anything personal (family, health, job searches, side
     conversations), private context from Agenda the attendees didn't
     hear, and owner guesses the user didn't confirm.
   It starts private: give the user the link and say who it is meant for.
   Sharing it and telling attendees stay with the user; never send it, or
   anything else, to attendees on the user's behalf.
"""

# A meeting the user marked sensitive (Labs switch sensitive_meetings):
# the review stays on their own board. Replaces step 7 above and is put in
# front of the steps, so it is read first.
SENSITIVE_REVIEW_RULES = """This meeting is marked SENSITIVE. Keep the whole review on the user's own
Agenda board:
- No summary page, artifact, document or other published or shareable
  copy, and no share links. Skip step 7 entirely; don't offer it.
- Put nothing from the meeting into other tools or services: no web
  searches, connectors, email, chat, calendars, tickets or relays. The
  only writes are the Agenda tools in step 5 (review, notes, todos, tags).
- Sub-agents in step 6 get only the facts their task needs, follow these
  same rules, and are told the meeting is sensitive.
- Never send anything to attendees or anyone else.
Tell the user at the start of your reply that the meeting is marked
sensitive and the review stays on their board. Be accurate if asked: this
review still runs through you, so the transcript reaches your model
provider as any conversation does; the mark limits what happens next.
"""

SENSITIVE_STEP_7 = """7. No summary page: this meeting is marked sensitive. If the user asks for
   one, remind them it is marked sensitive and that they can unmark it in
   Agenda (the meeting's dialog) first if they really want one.
"""


def _sensitive_workflow(workflow: str) -> str:
    """The review steps for a sensitive meeting: the rules first, and
    step 7 (the shareable page) replaced."""
    cut = workflow.find("7. Optional: offer a shareable summary page")
    if cut != -1:
        workflow = workflow[:cut] + SENSITIVE_STEP_7
    return SENSITIVE_REVIEW_RULES + "\n" + workflow


class AgendaError(Exception):
    """A failure to report back to the agent as a tool error."""


# ---------------------------------------------------------------------------
# HTTP client for the local Agenda API
# ---------------------------------------------------------------------------

class AgendaClient:
    def __init__(self, base_url: Optional[str] = None):
        self.base_url = (base_url or os.environ.get("AGENDA_URL") or DEFAULT_URL).rstrip("/")

    def request(self, method: str, path: str, body: Any = None) -> Any:
        data = None
        headers = {"Accept": "application/json"}
        if body is not None:
            data = json.dumps(body).encode("utf-8")
            headers["Content-Type"] = "application/json"
        req = urllib.request.Request(self.base_url + path, data=data, method=method, headers=headers)
        try:
            with urllib.request.urlopen(req, timeout=TIMEOUT_SECONDS) as resp:
                raw = resp.read()
        except urllib.error.HTTPError as exc:
            detail = ""
            try:
                payload = json.loads(exc.read() or b"{}")
                detail = payload.get("detail", "") if isinstance(payload, dict) else ""
            except Exception:
                pass
            raise AgendaError(f"Agenda API {method} {path} failed: HTTP {exc.code} {detail}".rstrip())
        except (urllib.error.URLError, OSError) as exc:
            raise AgendaError(
                f"Agenda isn't reachable at {self.base_url} ({exc}). "
                "Ask the user to open the Agenda app, then retry once."
            )
        if not raw:
            return None
        return json.loads(raw)

    def get(self, path: str, **params: Any) -> Any:
        if params:
            path += "?" + urllib.parse.urlencode(
                {k: ("true" if v is True else "false" if v is False else v) for k, v in params.items()}
            )
        return self.request("GET", path)


# ---------------------------------------------------------------------------
# Board helpers
# ---------------------------------------------------------------------------

def _row_labels(board: Dict[str, Any]) -> Dict[str, str]:
    return {r["key"]: r["label"] for r in board.get("rows", [])}


def _all_projects(board: Dict[str, Any]) -> List[Dict[str, Any]]:
    out: List[Dict[str, Any]] = []
    for projects in board.get("projects", {}).values():
        out.extend(projects)
    return out


def _flags(todo: Dict[str, Any]) -> List[str]:
    names = []
    if todo.get("completed"):
        names.append("completed")
    for key in ("running", "in_progress", "awaiting_review", "flagged", "is_blocker", "for_later"):
        if todo.get(key):
            names.append(key)
    if _left_unfinished(todo):
        names.append("touched")
    return names


def _left_unfinished(todo: Dict[str, Any]) -> bool:
    """Worked on before (touched), not finished, and nobody is on it now."""
    return bool(
        todo.get("touched")
        and not todo.get("completed")
        and not todo.get("running")
        and not todo.get("in_progress")
    )


def _brief(todo: Dict[str, Any]) -> Dict[str, Any]:
    out: Dict[str, Any] = {"id": todo["id"], "title": todo["text"]}
    flags = _flags(todo)
    if flags:
        out["flags"] = flags
    for key in ("deadline", "effort"):
        if todo.get(key) is not None:
            out[key] = todo[key]
    if todo.get("owner"):
        out["owner"] = todo["owner"]
    return out


def _agent_notes(texts: List[str]) -> List[Dict[str, Any]]:
    """Creation notes as agent-authored entries (bare strings would be stored as the user's)."""
    ts = datetime.now(timezone.utc).isoformat(timespec="seconds")
    return [{"ts": ts, "author": "agent", "text": t} for t in texts]


def _notes(notes: List[Dict[str, Any]], limit: int) -> List[Dict[str, Any]]:
    return [{"ts": n.get("ts"), "author": n.get("author"), "text": n.get("text")} for n in notes[:limit]]


class Agenda:
    """The tool implementations. Each returns a JSON-serializable result."""

    def __init__(self, client: AgendaClient):
        self.client = client

    # -- lookups ------------------------------------------------------------

    def _board(self) -> Dict[str, Any]:
        return self.client.get("/api/projects", todo_notes="summary")

    def _locate(self, board: Dict[str, Any], todo_id: int):
        for project in _all_projects(board):
            for todo in project.get("todos", []):
                if todo["id"] == todo_id:
                    return project, todo
        raise AgendaError(f"Todo {todo_id} not found (it may be in an archived project).")

    def _project(self, board: Dict[str, Any], project_id: int) -> Dict[str, Any]:
        for project in _all_projects(board):
            if project["id"] == project_id:
                return project
        raise AgendaError(f"Project {project_id} not found (or archived).")

    def _todo_notes(self, ids: List[int]) -> Dict[int, List[Dict[str, Any]]]:
        if not ids:
            return {}
        data = self.client.get("/api/todo-notes", ids=",".join(str(i) for i in ids))
        todos = (data or {}).get("todos", {}) if isinstance(data, dict) else {}
        return {int(tid): item.get("notes", []) for tid, item in todos.items()}

    @staticmethod
    def _by_id(project: Dict[str, Any]) -> Dict[int, Dict[str, Any]]:
        return {t["id"]: t for t in project.get("todos", [])}

    def _root(self, project: Dict[str, Any], todo: Dict[str, Any]) -> Dict[str, Any]:
        by_id = self._by_id(project)
        node = todo
        while node.get("parent_id") is not None and node["parent_id"] in by_id:
            node = by_id[node["parent_id"]]
        return node

    # -- read tools ---------------------------------------------------------

    def list_projects(self) -> Any:
        board = self._board()
        labels = _row_labels(board)
        out = []
        for key in board.get("categories", []):
            for project in board.get("projects", {}).get(key, []):
                todos = project.get("todos", [])
                open_todos = [t for t in todos if not t.get("completed")]
                out.append({
                    "id": project["id"],
                    "name": project["name"],
                    "row": labels.get(key, key),
                    "open_todos": len(open_todos),
                    "running_todos": [t["id"] for t in open_todos if t.get("running")],
                    "touched_todos": [t["id"] for t in open_todos if _left_unfinished(t)],
                })
        return {"projects": out}

    def get_project(self, project_id: int, notes_limit: int = 5, include_later: bool = False) -> Any:
        board = self._board()
        project = self._project(board, project_id)
        todos = [t for t in project.get("todos", []) if not t.get("completed")]
        children: Dict[Optional[int], List[Dict[str, Any]]] = {}
        for t in todos:
            children.setdefault(t.get("parent_id"), []).append(t)

        outline: List[str] = []
        others: List[str] = []
        later_count = 0

        def walk(parent: Optional[int], depth: int, out: List[str]) -> None:
            nonlocal later_count
            for t in children.get(parent, []):
                if depth == 0 and t.get("for_later") and not include_later:
                    later_count += 1
                    continue
                if depth == 0 and t.get("owner") and not t.get("for_later") and out is outline:
                    continue  # listed under others_todos
                flags = [f for f in _flags(t) if f != "for_later" or depth == 0]
                tag = f" [{', '.join(flags)}]" if flags else ""
                who = f"{t['owner']}: " if t.get("owner") else ""
                out.append(f"{'  ' * depth}#{t['id']} {who}{t['text']}{tag}")
                walk(t["id"], depth + 1, out)

        walk(None, 0, outline)
        for t in children.get(None, []):
            if t.get("owner") and not t.get("for_later"):
                others.append(f"#{t['id']} {t['owner']}: {t['text']}")
                walk(t["id"], 1, others)
        result = {
            "id": project["id"],
            "name": project["name"],
            "row": _row_labels(board).get(project.get("category"), project.get("category")),
            "northstars": project.get("northstars", []),
            "paths": project.get("paths", []),
            "git_repo": project.get("git_repo"),
            "recent_notes": _notes(project.get("notes", []), notes_limit),
            "open_todos": outline,
        }
        if others:
            # What the user expects from other people (the card's Others section).
            result["others_todos"] = others
        if later_count:
            result["later_todos_hidden"] = later_count
        meetings = self._recent_meetings(project_id)
        if meetings:
            result["recent_meetings"] = meetings
        return result

    def _recent_meetings(self, project_id: int, limit: int = 5) -> List[Dict[str, Any]]:
        try:
            data = self.client.get("/api/meetings", project_id=project_id, limit=limit)
        except AgendaError:
            return []  # an older Agenda without meetings
        out = []
        for m in (data or {}).get("meetings", []):
            item = {
                "id": m["id"],
                "title": m["title"],
                "date": (m.get("started_at") or "")[:10],
                "review_status": m.get("review_status"),
            }
            if m.get("decisions"):
                item["decisions"] = m["decisions"]
            out.append(item)
        return out

    def get_todo(self, todo_id: int, notes_limit: int = 10) -> Any:
        board = self._board()
        project, todo = self._locate(board, todo_id)
        by_id = self._by_id(project)
        ancestors = []
        node = todo
        while node.get("parent_id") is not None and node["parent_id"] in by_id:
            node = by_id[node["parent_id"]]
            ancestors.insert(0, {"id": node["id"], "title": node["text"]})
        notes = self._todo_notes([todo_id]).get(todo_id, [])
        children = [
            _brief(t) for t in project.get("todos", [])
            if t.get("parent_id") == todo_id and not t.get("completed")
        ]
        detail = _brief(todo)
        if todo.get("brief"):
            detail["brief"] = todo["brief"]
        detail.update({
            "paths": todo.get("paths", []),
            "notes": _notes(notes, notes_limit),
            "notes_total": len(notes),
        })
        return {
            "todo": detail,
            "ancestors": ancestors,
            "open_children": children,
            "project": {
                "id": project["id"],
                "name": project["name"],
                "northstars": project.get("northstars", []),
                "paths": project.get("paths", []),
                "git_repo": project.get("git_repo"),
                "recent_notes": _notes(project.get("notes", []), 5),
            },
        }

    def search_todos(self, query: str, include_completed: bool = False, limit: int = 20) -> Any:
        data = self.client.get("/api/search", q=query, include_completed=include_completed)
        results = []
        for r in (data or {}).get("results", [])[:limit]:
            item = _brief(r["todo"])
            item["project"] = {"id": r["project"]["id"], "name": r["project"]["name"]}
            if r.get("ancestors"):
                item["ancestors"] = [a.get("text") for a in r["ancestors"]]
            results.append(item)
        total = len((data or {}).get("results", []))
        out: Dict[str, Any] = {"query": query, "results": results}
        if total > limit:
            out["more_results"] = total - limit
        return out

    # -- write tools --------------------------------------------------------

    def start_work(self, todo_id: int) -> Any:
        board = self._board()
        _, todo = self._locate(board, todo_id)
        if todo.get("completed"):
            raise AgendaError(
                f"Todo {todo_id} is completed. Ask the user whether to reopen it or "
                "track the new work on a new todo."
            )
        self.client.request("PATCH", f"/api/todos/{todo_id}", {"running": True})
        msg = f"Todo {todo_id} is marked running."
        if todo.get("in_progress"):
            msg += " The user also has it in progress; that flag is theirs and was left alone."
        return msg

    def add_note(self, text: str, todo_id: Optional[int] = None, project_id: Optional[int] = None) -> Any:
        if (todo_id is None) == (project_id is None):
            raise AgendaError("Give exactly one of todo_id or project_id.")
        if todo_id is not None:
            self.client.request("POST", f"/api/todos/{todo_id}/notes", {"text": text, "author": "agent"})
            return f"Note added to todo {todo_id}."
        self.client.request("POST", f"/api/projects/{project_id}/notes", {"text": text, "author": "agent"})
        return f"Note added to project {project_id}."

    @staticmethod
    def _check_title(title: str) -> str:
        title = " ".join(title.split())
        if len(title.split()) > MAX_TITLE_WORDS:
            raise AgendaError(
                f"Titles are at most {MAX_TITLE_WORDS} words; put the detail in notes."
            )
        return title

    def _siblings(self, project: Dict[str, Any], todo: Dict[str, Any]) -> List[Dict[str, Any]]:
        group = [
            t for t in project.get("todos", [])
            if t.get("parent_id") == todo.get("parent_id")
            and bool(t.get("for_later")) == bool(todo.get("for_later"))
        ]
        return sorted(group, key=lambda t: (t.get("display_order", 0), t["id"]))

    def create_todo(
        self,
        project_id: int,
        title: str,
        notes: Optional[List[str]] = None,
        paths: Optional[List[str]] = None,
        parent_id: Optional[int] = None,
        follows_todo_id: Optional[int] = None,
        start_work: bool = False,
        owner: str = "",
        brief: str = "",
    ) -> Any:
        title = self._check_title(title)
        owner = " ".join((owner or "").split())
        if parent_id is not None and follows_todo_id is not None:
            raise AgendaError("Give parent_id or follows_todo_id, not both.")
        board = self._board()
        project = self._project(board, project_id)
        antecedent = None
        if follows_todo_id is not None:
            antecedent_project, antecedent = self._locate(board, follows_todo_id)
            if antecedent_project["id"] != project_id:
                raise AgendaError(f"Todo {follows_todo_id} is in a different project.")
            parent_id = antecedent.get("parent_id")
            if parent_id is None and antecedent.get("for_later"):
                # New work is never parked; it goes at the top of the main list.
                antecedent = None

        body: Dict[str, Any] = {
            "project_id": project_id,
            "text": title,
            "for_later": False,
            "running": bool(start_work),
            "notes": _agent_notes(list(notes or [])),
            "paths": list(paths or []),
        }
        if owner:
            body["owner"] = owner
        if (brief or "").strip():
            body["brief"] = brief.strip()
        if parent_id is not None:
            body["parent_id"] = parent_id
        created = self.client.request("POST", "/api/todos", body)
        new_id = created["id"]

        placement = "top of its list"
        if antecedent is not None:
            fresh = self._project(self._board(), project_id)
            new_todo = self._by_id(fresh)[new_id]
            group = [t for t in self._siblings(fresh, new_todo) if t["id"] != new_id]
            ordered: List[Dict[str, Any]] = []
            for t in group:
                ordered.append(t)
                if t["id"] == antecedent["id"]:
                    ordered.append(new_todo)
            self.client.request("POST", "/api/todos/reorder", [
                {"id": t["id"], "parent_id": t.get("parent_id"), "display_order": i * 10}
                for i, t in enumerate(ordered)
            ])
            placement = f"directly below #{antecedent['id']}"
        elif follows_todo_id is not None:
            placement = f"top of the main list (#{follows_todo_id} is parked in Later)"

        where = f"child of #{parent_id}" if parent_id is not None and antecedent is None else project["name"]
        msg = f"Created todo #{new_id} \"{title}\" ({where}, {placement})."
        if owner:
            msg += f" {owner} is responsible for it"
            msg += "; it shows in the project's Others section." if parent_id is None else "."
        if start_work:
            msg += " It is marked running."
        return msg

    def create_review_card(
        self,
        todo_id: int,
        title: str,
        substance: str,
        decisions: str = "",
        your_check: str = "",
        paths: Optional[List[str]] = None,
        brief: str = "",
    ) -> Any:
        title = self._check_title(title)
        board = self._board()
        project, todo = self._locate(board, todo_id)
        parent_id: Optional[int] = todo_id
        if self._root(project, todo).get("for_later"):
            parent_id = None  # a review under a parked todo would be hidden too
        notes = [f"Substance: {substance}"]
        if decisions:
            notes.append(f"Decisions: {decisions}")
        if your_check:
            notes.append(f"Your check: {your_check}")
        body: Dict[str, Any] = {
            "project_id": project["id"],
            "text": title,
            "for_later": False,
            "awaiting_review": True,
            "notes": _agent_notes(notes),
            "paths": list(paths or []) + [f"todo #{todo_id}"],
        }
        if (brief or "").strip():
            body["brief"] = brief.strip()
        if parent_id is not None:
            body["parent_id"] = parent_id
        created = self.client.request("POST", "/api/todos", body)
        where = f"top child of #{todo_id}" if parent_id is not None else "top of the project's main list"
        return f"Created needs-review todo #{created['id']} ({where}). Leave #{todo_id} open."

    def set_brief(self, todo_id: int, brief: str = "") -> Any:
        board = self._board()
        self._locate(board, todo_id)
        text = (brief or "").strip()
        self.client.request("PATCH", f"/api/todos/{todo_id}", {"brief": text})
        if not text:
            return f"Removed the brief from todo {todo_id}."
        return f"Todo {todo_id}'s brief is set; it shows atop its dialog."

    def close_out(
        self,
        todo_id: int,
        note: str = "",
        complete: bool = False,
        completion_basis: Optional[str] = None,
        project_rollup: str = "",
    ) -> Any:
        board = self._board()
        project, todo = self._locate(board, todo_id)
        done: List[str] = []
        if complete:
            if completion_basis not in ("user_approved", "agent_created_request_verified"):
                raise AgendaError(
                    "Completing needs completion_basis: 'user_approved' (the user agreed "
                    "in this conversation) or 'agent_created_request_verified' (you created "
                    "this todo for their request and verified the work). Otherwise call "
                    "close_out without complete."
                )
            if not project_rollup.strip():
                raise AgendaError("Completing needs project_rollup: 2-4 sentences for the project's notes.")
            if note.strip():
                self.client.request("POST", f"/api/todos/{todo_id}/notes", {"text": note, "author": "agent"})
                done.append("todo note added")
            self.client.request(
                "POST", f"/api/projects/{project['id']}/notes", {"text": project_rollup, "author": "agent"}
            )
            done.append(f"rollup added to project {project['id']}")
            if not todo.get("completed"):
                self.client.request("POST", f"/api/todos/{todo_id}/complete")
            done.append("todo completed")
        else:
            if not note.strip():
                raise AgendaError("Leave a 2-4 sentence note: what changed, where it stands, what's next.")
            self.client.request("POST", f"/api/todos/{todo_id}/notes", {"text": note, "author": "agent"})
            done.append("todo note added")
            if todo.get("running"):
                self.client.request("PATCH", f"/api/todos/{todo_id}", {"running": False})
            done.append("running cleared")
        return f"Todo {todo_id}: " + "; ".join(done) + "."

    def park_in_later(self, todo_id: int, user_approval: str) -> Any:
        if not user_approval.strip():
            raise AgendaError("Later is the user's parking area: quote their approval for this todo.")
        board = self._board()
        _, todo = self._locate(board, todo_id)
        if todo.get("parent_id") is not None:
            raise AgendaError("Only top-level todos can be parked; children follow their top-level todo.")
        self.client.request("PATCH", f"/api/todos/{todo_id}", {"for_later": True})
        self.client.request(
            "POST", f"/api/todos/{todo_id}/notes",
            {"text": f"Parked in Later with the user's approval: \"{user_approval.strip()}\"", "author": "agent"},
        )
        return f"Todo {todo_id} is parked in Later."

    def update_project_context(
        self,
        project_id: int,
        user_approval: str,
        add_northstars: Optional[List[str]] = None,
        add_paths: Optional[List[str]] = None,
    ) -> Any:
        if not user_approval.strip():
            raise AgendaError("Northstars and paths are the user's: quote their approval for this change.")
        new_stars = [x.strip() for x in (add_northstars or []) if x.strip()]
        new_paths = [x.strip() for x in (add_paths or []) if x.strip()]
        if not new_stars and not new_paths:
            raise AgendaError("Give add_northstars or add_paths.")
        project = self._project(self._board(), project_id)
        body: Dict[str, Any] = {}
        if new_stars:
            body["northstars"] = list(project.get("northstars", [])) + [
                x for x in new_stars if x not in project.get("northstars", [])
            ]
        if new_paths:
            body["paths"] = list(project.get("paths", [])) + [
                x for x in new_paths if x not in project.get("paths", [])
            ]
        self.client.request("PATCH", f"/api/projects/{project_id}", body)
        added = []
        if new_stars:
            added.append(f"{len(new_stars)} northstar(s)")
        if new_paths:
            added.append(f"{len(new_paths)} path(s)")
        self.client.request(
            "POST", f"/api/projects/{project_id}/notes",
            {"text": f"Added {' and '.join(added)} with the user's approval: \"{user_approval.strip()}\"",
             "author": "agent"},
        )
        return f"Project {project_id}: added {' and '.join(added)}."

    # -- meetings -----------------------------------------------------------

    @staticmethod
    def _meeting_brief(m: Dict[str, Any]) -> Dict[str, Any]:
        out: Dict[str, Any] = {
            "id": m["id"],
            "title": m["title"],
            "started_at": m["started_at"],
            "minutes": round((m.get("duration_seconds") or 0) / 60),
            "source": m.get("source"),
            "participants": [p.get("name") for p in m.get("participants", []) if isinstance(p, dict)],
            "projects": [{"id": t["project_id"], "name": t["name"]} for t in m.get("projects", [])],
            "review_status": m.get("review_status"),
        }
        if m.get("suggestions"):
            out["suggested_projects"] = [
                {"id": t["project_id"], "name": t["name"], "score": t.get("score")}
                for t in m["suggestions"]
            ]
        summary = m.get("summary") or m.get("auto_summary")
        if summary:
            out["summary"] = summary
            if not m.get("summary"):
                out["summary_source"] = (
                    "on-device model, unreviewed: a gist only; it can misstate who does what, "
                    "so take owners and commitments from the transcript"
                )
        for key in ("decisions", "action_items", "ideas", "open_questions"):
            if m.get(key):
                out[key] = m[key]
        if m.get("sensitive"):
            # Only present while the Labs switch is on and the user marked it.
            out["sensitive"] = (
                "marked sensitive by the user: keep everything from this meeting on their "
                "own Agenda board; no summary pages, publishing, share links or other tools"
            )
        return out

    def meeting_shred_trial(self) -> Any:
        """The crypto-shredding trial's report (read-only)."""
        data = self.client.get("/api/meeting-shred/trial") or {}
        if not data.get("started_at"):
            return "The crypto-shredding trial hasn't been switched on."
        keep = ("verdict", "enabled", "started_at", "days_running", "meetings", "devices", "checks",
                "would_be_losses", "coverage_gaps", "open_conditions", "recent_problems", "switch_bar", "log")
        return {k: data[k] for k in keep if k in data}

    def list_meetings(
        self,
        project_id: Optional[int] = None,
        query: Optional[str] = None,
        unreviewed_only: bool = False,
        include_suggested: bool = False,
        limit: int = 20,
    ) -> Any:
        params: Dict[str, Any] = {"limit": max(1, min(limit, 200))}
        if project_id is not None:
            params["project_id"] = project_id
            params["include_suggested"] = include_suggested
        if query:
            params["q"] = query
        if unreviewed_only:
            params["review_status"] = "new"
        data = self.client.get("/api/meetings", **params)
        meetings = [self._meeting_brief(m) for m in (data or {}).get("meetings", [])]
        return {"meetings": meetings} if meetings else "No meetings match."

    def get_meeting(
        self, meeting_id: int, transcript_offset: int = 0, transcript_chars: int = MEETING_PAGE_CHARS
    ) -> Any:
        m = self.client.get(f"/api/meetings/{meeting_id}")
        out = self._meeting_brief(m)
        out["folder"] = m.get("folder")
        out["participants"] = m.get("participants", [])
        if m.get("discussed"):
            out["discussed"] = m["discussed"]
        if m.get("dismissed"):
            out["not_about"] = [t["name"] for t in m["dismissed"]]
        if m.get("shredded_at"):
            # Its raw audio and transcript are gone: only the review is left.
            out["shredded"] = (
                f"Raw recording and transcript shredded on {m['shredded_at'][:10]}; "
                "only the reviewed summary and lists remain."
            )
            labels = (m.get("shred") or {}).get("bookmark_labels") or []
            if labels:
                out["bookmark_labels"] = labels
        transcript = m.get("transcript") or ""
        combined = m.get("combined") or {}
        if combined.get("current") and combined.get("markdown"):
            # Recorded on several devices: the combined transcript is the
            # better one to read; each recording stays reachable by id.
            transcript = combined["markdown"]
            out["transcript_is_combined"] = True
        size = max(1000, min(transcript_chars, MEETING_PAGE_CHARS))
        start = max(0, transcript_offset)
        page = transcript[start:start + size]
        if start + size < len(transcript):
            cut = page.rfind("\n")
            if cut > size // 2:
                page = page[:cut + 1]
        out["transcript"] = page
        end = start + len(page)
        if end < len(transcript):
            out["transcript_next_offset"] = end
            out["transcript_total_chars"] = len(transcript)
        if start == 0:
            if m.get("overlaps"):
                out["overlaps"] = [f"M{i}" for i in m["overlaps"]]
            if m.get("session_id"):
                out["session_id"] = m["session_id"]
            combined = m.get("combined")
            if combined:
                out["combined"] = {
                    "recordings": [f"M{i}" for i in combined.get("meeting_ids", [])],
                    "primary_meeting_id": combined.get("primary_meeting_id"),
                    "current": combined.get("current"),
                    "agreement": combined.get("agreement"),
                    "settled_from_recordings": combined.get("settled"),
                    "open_questions": combined.get("open_questions", []),
                }
            if m.get("corrections_applied"):
                out["corrections_applied"] = m["corrections_applied"]
            if m.get("known_corrections"):
                # Earlier reviews fixed these; the same mishearings are here.
                out["known_corrections"] = [
                    f"{k['from']} => {k['to']} ({k['count']}× here; fixed in M{k['meeting_id']})"
                    for k in m["known_corrections"]
                ]
            if m.get("possible_corrections"):
                # Near misses of terms earlier reviews fixed: confirm each in context.
                out["possible_corrections"] = [
                    f"{k['from']} => {k['to']}? ({k['count']}× here; e.g. \"{k['example']}\")"
                    for k in m["possible_corrections"]
                ]
            if m.get("bookmarks"):
                # Moments the user flagged while recording ({at, seconds, label}).
                out["bookmarks"] = m["bookmarks"]
            if m.get("screens"):
                out["screens"] = m["screens"]
            video = m.get("video") or {}
            if video.get("file"):
                out["video"] = {k: video.get(k) for k in ("file", "status", "keep_until", "frames_status") if video.get(k)}
            if m.get("notes_text"):
                out["notes"] = m["notes_text"]
            if m.get("chat_text"):
                out["chat"] = m["chat_text"]
            out["files"] = [f.get("path") for f in m.get("files", [])]
        return out

    def tag_meeting(self, meeting_id: int, project_id: int, tagged: bool = True) -> Any:
        if tagged:
            m = self.client.request("PUT", f"/api/meetings/{meeting_id}/projects/{project_id}", {"status": "tagged"})
        else:
            m = self.client.request("DELETE", f"/api/meetings/{meeting_id}/projects/{project_id}")
        names = ", ".join(t["name"] for t in m.get("projects", [])) or "none"
        return f"Meeting {meeting_id} is now tagged with: {names}."

    def correct_meeting_transcript(self, meeting_id: int, corrections: List[str]) -> Any:
        replacements = []
        for item in corrections:
            if "=>" not in item:
                raise AgendaError(f"Write each correction as 'wrong => right' (got {item!r}).")
            wrong, right = (part.strip() for part in item.split("=>", 1))
            if not wrong:
                raise AgendaError(f"Nothing to replace in {item!r}.")
            replacements.append({"from": wrong, "to": right})
        if not replacements:
            raise AgendaError("Give at least one correction.")
        data = self.client.request(
            "POST", f"/api/meetings/{meeting_id}/corrections", {"replacements": replacements}
        )
        lines = [f"{r['from']} => {r['to']}: {r['count']}x" for r in data.get("results", [])]
        missed = [r["from"] for r in data.get("results", []) if not r["count"]]
        msg = "Corrections on meeting %d (original kept):\n" % meeting_id + "\n".join(lines)
        if missed:
            msg += "\nNot found (check spelling or case): " + ", ".join(missed)
        return msg

    def record_meeting_review(
        self,
        meeting_id: int,
        summary: str,
        decisions: Optional[List[str]] = None,
        discussed: Optional[List[str]] = None,
        ideas: Optional[List[str]] = None,
        action_items: Optional[List[str]] = None,
        open_questions: Optional[List[str]] = None,
        title: Optional[str] = None,
        reviewed: bool = True,
    ) -> Any:
        body: Dict[str, Any] = {
            "summary": summary,
            "review_status": "reviewed" if reviewed else "new",
        }
        for key, value in (
            ("decisions", decisions), ("discussed", discussed), ("ideas", ideas),
            ("action_items", action_items), ("open_questions", open_questions),
        ):
            if value is not None:
                body[key] = value
        if title:
            body["title"] = title
        self.client.request("PATCH", f"/api/meetings/{meeting_id}", body)
        return f"Review recorded on meeting {meeting_id}" + (" (marked reviewed)." if reviewed else ".")

    # -- custom style (Labs switch custom_style) --------------------------

    @staticmethod
    def _style_state(st: Dict[str, Any]) -> Dict[str, Any]:
        out: Dict[str, Any] = {
            "enabled": bool(st.get("enabled")),
            "version": st.get("version", 0),
            "css": st.get("css", ""),
        }
        if st.get("version"):
            out["last_change"] = {
                "summary": st.get("summary") or "",
                "by": "an agent" if st.get("source") == "agent" else "the user, in Settings",
                "at": st.get("created_at"),
            }
        if not out["enabled"]:
            out["switched_off"] = STYLE_OFF
        return out

    def get_style(self) -> Any:
        st = self.client.get("/api/style", reference=True)
        out = self._style_state(st)
        out["how_to"] = STYLE_GUIDE
        out["reference"] = st.get("reference", {})
        return out

    def set_style(self, summary: str, css: Optional[str] = None, dry_run: bool = False) -> Any:
        if css is None:
            raise AgendaError("Give css: the complete new stylesheet (an empty string removes the custom style).")
        st = self.client.request("PUT", "/api/style", {
            "css": css, "summary": summary.strip()[:200], "source": "agent", "dry_run": dry_run,
        })
        out = self._style_state(st)
        out["changed"] = bool(st.get("changed"))
        out["removed"] = st.get("dropped", [])
        if out["removed"]:
            out["removed_note"] = (
                "These parts were removed because they could load from the network or aren't "
                "allowed; the rest was kept. Rewrite them without url()/@import/web fonts if needed."
            )
        if dry_run:
            out["dry_run"] = "Nothing was saved. This is the css set_style would store."
        elif out["changed"]:
            out["undo"] = (
                f"revert_style() goes back to version {st.get('previous_version', 0)}; the user can "
                "also press Undo in Settings > Appearance. Tell the user both."
            )
        else:
            out["note"] = "This is the same as the current style; nothing changed."
        return out

    def style_history(self, limit: int = 5) -> Any:
        data = self.client.get("/api/style/history", limit=max(1, min(limit, 50)))
        versions = data.get("versions", [])
        return {
            "versions": [{
                "version": v["version"], "at": v["created_at"], "summary": v["summary"],
                "by": "an agent" if v["source"] == "agent" else "the user, in Settings",
                "css": v.get("css", ""),
            } for v in versions],
            "note": "Newest first; the first is the current style. revert_style(version) restores one.",
        }

    def revert_style(self, version: Optional[int] = None) -> Any:
        body: Dict[str, Any] = {"source": "agent"}
        if version is not None:
            body["version"] = version
        st = self.client.request("POST", "/api/style/revert", body)
        out = self._style_state(st)
        target = st.get("reverted_to", 0)
        out["reverted_to"] = target
        out["message"] = (f"Back to version {target}." if target else "Back to no custom style.") + (
            " This is saved as a new version, so it can be undone the same way.")
        return out

    def start_meeting_review(self, meeting_id: Optional[int] = None) -> Any:
        if meeting_id is None:
            data = self.client.get("/api/meetings", review_status="new", limit=10)
            pending = (data or {}).get("meetings", [])
            if not pending:
                return "There are no unreviewed meetings. Ask the user which meeting they mean (list_meetings)."
            if len(pending) > 1:
                return {
                    "choose": "Several meetings are unreviewed. Ask the user which one, then call "
                              "start_meeting_review with its id.",
                    "unreviewed": [self._meeting_brief(m) for m in pending],
                }
            meeting_id = pending[0]["id"]
        m = self.client.get(f"/api/meetings/{meeting_id}")
        workflow = MEETING_REVIEW_WORKFLOW.replace("{meeting_id}", str(meeting_id))
        if m.get("sensitive"):
            workflow = _sensitive_workflow(workflow)
        return {
            "meeting": self._meeting_brief(m),
            "workflow": workflow,
        }


# ---------------------------------------------------------------------------
# Tool definitions
# ---------------------------------------------------------------------------

def _int(desc: str) -> Dict[str, Any]:
    return {"type": "integer", "description": desc}


def _str(desc: str) -> Dict[str, Any]:
    return {"type": "string", "description": desc}


def _bool(desc: str) -> Dict[str, Any]:
    return {"type": "boolean", "description": desc}


def _strs(desc: str) -> Dict[str, Any]:
    return {"type": "array", "items": {"type": "string"}, "description": desc}


READ_ONLY = {"readOnlyHint": True, "openWorldHint": False}
WRITE = {"readOnlyHint": False, "destructiveHint": False, "openWorldHint": False}

TOOLS: List[Dict[str, Any]] = [
    {
        "name": "list_projects",
        "description": "List active projects with their board row, open-todo count, running todos, and touched todos (worked on before, not finished, nobody on them now: candidates to pick up).",
        "inputSchema": {"type": "object", "properties": {}},
        "annotations": READ_ONLY,
    },
    {
        "name": "get_project",
        "description": "A project's northstars, paths, recent lab notes and open todos as an outline.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "project_id": _int("Project id."),
                "notes_limit": _int("Newest project notes to include (default 5)."),
                "include_later": _bool("Include todos parked in Later (default false)."),
            },
            "required": ["project_id"],
        },
        "annotations": READ_ONLY,
    },
    {
        "name": "get_todo",
        "description": (
            "Everything needed to pick up a todo: the todo with its notes and paths, its "
            "ancestors and open children, and the project's northstars, paths and recent notes."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "todo_id": _int("Todo id (the number after #)."),
                "notes_limit": _int("Newest todo notes to include (default 10)."),
            },
            "required": ["todo_id"],
        },
        "annotations": READ_ONLY,
    },
    {
        "name": "search_todos",
        "description": (
            "Find todos by keyword. Use 2-4 distinctive nouns; any one matching is enough. "
            "'#123' or '123' matches that todo id. Run once with include_completed to catch "
            "work that's already done."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "query": _str("Space-separated key nouns."),
                "include_completed": _bool("Also search completed todos (default false)."),
                "limit": _int("Maximum results (default 20)."),
            },
            "required": ["query"],
        },
        "annotations": READ_ONLY,
    },
    {
        "name": "start_work",
        "description": (
            "Mark a todo running (agent is actively working it). Call immediately before the "
            "first change: edit, commit, deploy or job. Never touches the user's in_progress flag."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {"todo_id": _int("Todo id.")},
            "required": ["todo_id"],
        },
        "annotations": {**WRITE, "idempotentHint": True},
    },
    {
        "name": "add_note",
        "description": (
            "Append a terse lab note (2-4 sentences: what changed, current state, next step, "
            "gotchas) to a todo or a project. Notes are appended, never replaced."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "text": _str("The note."),
                "todo_id": _int("Todo to note (give this or project_id)."),
                "project_id": _int("Project to note (give this or todo_id)."),
            },
            "required": ["text"],
        },
        "annotations": WRITE,
    },
    {
        "name": "create_todo",
        "description": (
            "Create a todo. Search first; reuse an open todo that already covers the work. "
            "Placement: parent_id makes it a child (blocking work, distinct sub-deliverable); "
            "follows_todo_id places it directly below that todo as a sibling (later work that "
            "doesn't block it); neither puts it at the top of the project's main list. "
            "Follow-ups the agent proposes need the user's approval first; a todo for work the "
            "user just asked for does not. Never parked in Later."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "project_id": _int("Project id."),
                "title": _str(f"Short title, at most {MAX_TITLE_WORDS} words."),
                "notes": _strs("Initial notes, oldest first; detail goes here."),
                "paths": _strs("Related file or directory paths."),
                "parent_id": _int("Make it a child of this todo."),
                "follows_todo_id": _int("Place it directly below this todo, as its sibling."),
                "start_work": _bool("Also mark it running, for work starting now (default false)."),
                "owner": _str(
                    "Someone other than the user who is responsible for it, by name. A top-level "
                    "todo with an owner goes in the project's Others section, which reminds the "
                    "user what to expect from other people. Omit for the user's own work."
                ),
                "brief": _str(
                    "Optional markdown pinned atop the todo's dialog for the user: what to open "
                    "and what to decide, in a few lines. Put each link on its own list line "
                    "(- [Open the draft](https://...)) to show it as a button. Raw HTML is not shown."
                ),
            },
            "required": ["project_id", "title"],
        },
        "annotations": WRITE,
    },
    {
        "name": "create_review_card",
        "description": (
            "Hand agent-built work back to the user as a gold-star needs-review todo, placed at "
            "the top of the reviewed todo's children. Only when a decision the user hasn't "
            "endorsed, or a judgment only they can make, is still open. Never for counts, "
            "hashes, tests or other checks you can run yourself: run them and report results."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "todo_id": _int("The todo whose work is being reviewed (stays open)."),
                "title": _str(f"Short title, at most {MAX_TITLE_WORDS} words, e.g. 'Review copy-button placement'."),
                "substance": _str("What was achieved, in plain language, with check results as facts."),
                "decisions": _str("Each unendorsed choice made, and why it matters."),
                "your_check": _str("Short list for the user: only things only they can settle."),
                "paths": _strs("Touched files and artifacts."),
                "brief": _str(
                    "Optional markdown pinned atop the todo's dialog for the user: what to open "
                    "and what to decide, in a few lines. Put each link on its own list line "
                    "(- [Open the draft](https://...)) to show it as a button. Raw HTML is not shown."
                ),
            },
            "required": ["todo_id", "title", "substance"],
        },
        "annotations": WRITE,
    },
    {
        "name": "set_brief",
        "description": (
            "Set or replace a todo's brief: short markdown pinned atop its dialog, for todos "
            "where the user has to open something or decide something. Each link on its own "
            "list line shows as a button. An empty brief removes it. Replaces, never appends."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "todo_id": _int("Todo id."),
                "brief": _str("The markdown, at most 4000 characters; empty or omitted removes it."),
            },
            "required": ["todo_id"],
        },
        "annotations": WRITE,
    },
    {
        "name": "close_out",
        "description": (
            "End the session on a todo. Create approved follow-ups first. Without complete: "
            "appends the note and clears running. With complete: needs completion_basis and a "
            "project_rollup (2-4 sentences: what this delivered, lessons that matter beyond it); "
            "appends both, then completes the todo."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "todo_id": _int("Todo id."),
                "note": _str("2-4 sentence todo note. Required unless completing."),
                "complete": _bool("Mark the todo completed (default false)."),
                "completion_basis": {
                    "type": "string",
                    "enum": ["user_approved", "agent_created_request_verified"],
                    "description": (
                        "Why completing is allowed: the user agreed in this conversation, or you "
                        "created this todo for their request and verified the work, with nothing "
                        "left for their judgment."
                    ),
                },
                "project_rollup": _str("Project lab note. Required when completing."),
            },
            "required": ["todo_id"],
        },
        "annotations": WRITE,
    },
    {
        "name": "park_in_later",
        "description": (
            "Park a top-level todo in Later. Later is the user's own parking area: only with "
            "their explicit approval for this specific todo, never for follow-up work."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "todo_id": _int("Top-level todo id."),
                "user_approval": _str("The user's words approving this, quoted."),
            },
            "required": ["todo_id", "user_approval"],
        },
        "annotations": WRITE,
    },
    {
        "name": "update_project_context",
        "description": (
            "Add northstars or paths to a project, appended to the existing ones. Northstars are "
            "the user's durable goals: only additions they approved, with their words quoted."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "project_id": _int("Project id."),
                "user_approval": _str("The user's words approving this change, quoted."),
                "add_northstars": _strs("Northstars to append."),
                "add_paths": _strs("File, folder or URL paths to append."),
            },
            "required": ["project_id", "user_approval"],
        },
        "annotations": WRITE,
    },
    {
        "name": "meeting_shred_trial",
        "description": (
            "Report of the crypto-shredding trial (meeting content shadowed under per-meeting keys "
            "while plaintext stays authoritative): days running, devices, meetings covered, checks, "
            "would-be losses (events that would have lost a meeting had crypto-shredding been in "
            "charge), coverage gaps, open problems, and whether the switch bar is met."
        ),
        "inputSchema": {"type": "object", "properties": {}},
        "annotations": READ_ONLY,
    },
    {
        "name": "list_meetings",
        "description": (
            "Meetings newest first: title, date, people, project tags, summary and any recorded "
            "decisions and action items. Filter by project tag (a meeting about several projects "
            "is listed under each) or by words found anywhere in it, transcript included."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "project_id": _int("Only meetings tagged with this project."),
                "query": _str("Words to find in titles, summaries, decisions or transcripts."),
                "unreviewed_only": _bool("Only meetings nobody has reviewed yet (default false)."),
                "include_suggested": _bool("With project_id, also meetings only guessed to be about it."),
                "limit": _int("Maximum meetings (default 20)."),
            },
        },
        "annotations": READ_ONLY,
    },
    {
        "name": "get_meeting",
        "description": (
            "One meeting in full: participants, project tags and suggestions, review, notes, chat, "
            "bookmarks the user set while recording, known_corrections (fixes earlier reviews made that apply again), "
            "possible_corrections (spellings close to terms earlier reviews fixed; confirm each in context), "
            "and the transcript ('[h:mm:ss] Speaker: text' lines). Long transcripts come in pages: "
            "call again with transcript_offset = transcript_next_offset until it's absent."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "meeting_id": _int("Meeting id (M12 is 12)."),
                "transcript_offset": _int("Character offset to continue the transcript from."),
                "transcript_chars": _int(f"Page size in characters (max {MEETING_PAGE_CHARS})."),
            },
            "required": ["meeting_id"],
        },
        "annotations": READ_ONLY,
    },
    {
        "name": "tag_meeting",
        "description": (
            "Tag a meeting with a project it concerns, or remove a tag (tagged=false), which also "
            "stops Agenda suggesting that project for it. A meeting can have many tags."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "meeting_id": _int("Meeting id."),
                "project_id": _int("Project id."),
                "tagged": _bool("true to tag (default), false to remove."),
            },
            "required": ["meeting_id", "project_id"],
        },
        "annotations": {**WRITE, "idempotentHint": True},
    },
    {
        "name": "correct_meeting_transcript",
        "description": (
            "Fix mis-transcribed names and terms in a meeting's transcript, notes and chat, "
            "whole words, any case. The original text is kept, so this is safe for obvious "
            "fixes; ask the user about uncertain ones first."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "meeting_id": _int("Meeting id."),
                "corrections": _strs("Each 'wrong => right', e.g. 'Jordyn => Jordan'."),
            },
            "required": ["meeting_id", "corrections"],
        },
        "annotations": {**WRITE, "idempotentHint": True},
    },
    {
        "name": "record_meeting_review",
        "description": (
            "Save the reviewed account of a meeting once the user has approved it. Each list "
            "item is one self-contained sentence a reader will understand months later; given "
            "lists replace stored ones. Marks the meeting reviewed unless reviewed=false."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "meeting_id": _int("Meeting id."),
                "summary": _str("3-5 sentences: why the meeting happened and what came of it."),
                "decisions": _strs("What was agreed, with who agreed and the projects affected; mark tentative ones."),
                "discussed": _strs("Topics discussed, one sentence each."),
                "ideas": _strs("Ideas raised but not decided, attributed."),
                "action_items": _strs("'Owner: task (project, due)' for each commitment."),
                "open_questions": _strs("Questions the meeting left open."),
                "title": _str("A better title, if the current one is a file name."),
                "reviewed": _bool("Mark the meeting reviewed (default true)."),
            },
            "required": ["meeting_id", "summary"],
        },
        "annotations": WRITE,
    },
    {
        "name": "start_meeting_review",
        "description": (
            "Begin the post-meeting review with the user: returns the meeting and the steps to "
            "follow (clarifying questions first, then summary, decisions, lab notes, todos, and an "
            "offer to start agents on action items). Without meeting_id, picks the unreviewed one."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {"meeting_id": _int("Meeting id; omit for the latest unreviewed meeting.")},
        },
        "annotations": READ_ONLY,
    },
    {
        "name": "get_style",
        "description": (
            "Read the board's custom style before changing how Agenda looks: the current CSS, "
            "whether the Custom style switch is on, the last change, and the styling API "
            "(tokens = CSS custom properties, hooks = stable selectors, the style root every "
            "selector starts with, an example) plus how to write a good change."
        ),
        "inputSchema": {"type": "object", "properties": {}},
        "annotations": READ_ONLY,
    },
    {
        "name": "set_style",
        "description": (
            "Replace the board's custom style (CSS) when the user asks to change how Agenda "
            "looks. Call get_style first and send the whole stylesheet: the current CSS with "
            "only the requested change. Prefer tokens over raw selectors; start selectors with "
            "the style root. The board updates live. Anything that could load from the network "
            "is removed and listed. Afterwards tell the user what changed and that "
            "revert_style (or Undo in Settings > Appearance) undoes it."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "css": _str("The complete new stylesheet (empty to remove the custom style)."),
                "summary": _str("What this change does, in a few words the user will recognise "
                                "(\"Calmer colours, smaller titles\")."),
                "dry_run": _bool("Check only: return the cleaned CSS and what would be removed, save nothing."),
            },
            "required": ["summary"],
        },
        "annotations": WRITE,
    },
    {
        "name": "style_history",
        "description": (
            "The kept versions of the board's custom style, newest first (the first is current), "
            "with who changed it and when. Use it to find a version to go back to."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {"limit": _int("How many versions (default 5, at most 50).")},
        },
        "annotations": READ_ONLY,
    },
    {
        "name": "revert_style",
        "description": (
            "Undo a custom style change: go back to the previous version, or to a given version "
            "from style_history. Saved as a new version, so a revert can be undone too."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {"version": _int("Version to restore; omit for the one before the current.")},
        },
        "annotations": WRITE,
    },
]

_TOOLS_BY_NAME = {t["name"]: t for t in TOOLS}

PROMPTS: List[Dict[str, Any]] = [
    {
        "name": "meeting_review",
        "title": "Review a meeting",
        "description": (
            "Go through a meeting with Agenda: clarifying questions, summary and decisions, "
            "lab notes, todos for you and for others, then agents for the action items."
        ),
        "arguments": [{
            "name": "meeting_id",
            "description": "Meeting id (e.g. 12); leave empty for the latest unreviewed meeting.",
            "required": False,
        }],
    },
]


def _validate(tool: Dict[str, Any], args: Any) -> Dict[str, Any]:
    if args is None:
        args = {}
    if not isinstance(args, dict):
        raise AgendaError("Arguments must be an object.")
    schema = tool["inputSchema"]
    props = schema.get("properties", {})
    for key in schema.get("required", []):
        if key not in args or args[key] is None:
            raise AgendaError(f"Missing required argument: {key}")
    clean: Dict[str, Any] = {}
    for key, value in args.items():
        if key not in props:
            raise AgendaError(f"Unknown argument: {key}")
        if value is None:
            continue
        kind = props[key]["type"]
        ok = {
            "integer": isinstance(value, int) and not isinstance(value, bool),
            "string": isinstance(value, str),
            "boolean": isinstance(value, bool),
            "array": isinstance(value, list) and all(isinstance(v, str) for v in value),
        }[kind]
        if not ok:
            raise AgendaError(f"Argument {key} must be {'a list of strings' if kind == 'array' else kind}.")
        if kind == "string" and key in schema.get("required", []) and not value.strip():
            raise AgendaError(f"Argument {key} can't be empty.")
        if "enum" in props[key] and value not in props[key]["enum"]:
            raise AgendaError(f"Argument {key} must be one of: {', '.join(props[key]['enum'])}.")
        clean[key] = value
    return clean


# ---------------------------------------------------------------------------
# JSON-RPC over stdio
# ---------------------------------------------------------------------------

class Server:
    def __init__(self, agenda: Agenda):
        self.agenda = agenda
        self.handlers: Dict[str, Callable[[Dict[str, Any]], Any]] = {
            "initialize": self._initialize,
            "ping": lambda params: {},
            "tools/list": lambda params: {"tools": TOOLS},
            "tools/call": self._call_tool,
            "prompts/list": lambda params: {"prompts": PROMPTS},
            "prompts/get": self._get_prompt,
        }

    @staticmethod
    def _initialize(params: Dict[str, Any]) -> Dict[str, Any]:
        requested = params.get("protocolVersion")
        version = requested if requested in SUPPORTED_PROTOCOL_VERSIONS else SUPPORTED_PROTOCOL_VERSIONS[0]
        return {
            "protocolVersion": version,
            "capabilities": {"tools": {"listChanged": False}, "prompts": {"listChanged": False}},
            "serverInfo": {"name": SERVER_NAME, "version": SERVER_VERSION},
            "instructions": INSTRUCTIONS,
        }

    @staticmethod
    def _get_prompt(params: Dict[str, Any]) -> Dict[str, Any]:
        if params.get("name") != "meeting_review":
            raise _RpcError(-32602, f"Unknown prompt: {params.get('name')}")
        raw = str((params.get("arguments") or {}).get("meeting_id") or "").strip().lstrip("Mm#")
        if raw and not raw.isdigit():
            raise _RpcError(-32602, "meeting_id must be a number, like 12 or M12")
        target = f"meeting M{raw}" if raw else "the latest unreviewed meeting"
        call = f"start_meeting_review with meeting_id {raw}" if raw else "start_meeting_review"
        return {
            "description": "Post-meeting review",
            "messages": [{
                "role": "user",
                "content": {
                    "type": "text",
                    "text": (
                        f"Let's review {target} in Agenda. Call the Agenda tool {call} "
                        "and follow the workflow it returns step by step: ask me your "
                        "clarifying questions before drafting anything, and write to Agenda "
                        "only what I approve."
                    ),
                },
            }],
        }

    def _call_tool(self, params: Dict[str, Any]) -> Dict[str, Any]:
        name = params.get("name")
        tool = _TOOLS_BY_NAME.get(name)
        if tool is None:
            raise _RpcError(-32602, f"Unknown tool: {name}")
        try:
            args = _validate(tool, params.get("arguments"))
            result = getattr(self.agenda, name)(**args)
        except AgendaError as exc:
            return {"content": [{"type": "text", "text": str(exc)}], "isError": True}
        text = result if isinstance(result, str) else json.dumps(result, indent=1, ensure_ascii=False)
        return {"content": [{"type": "text", "text": text}], "isError": False}

    def handle(self, message: Any) -> Optional[Dict[str, Any]]:
        """Return the response for one JSON-RPC message, or None for notifications."""
        if not isinstance(message, dict) or message.get("jsonrpc") != "2.0":
            return _error(None, -32600, "Invalid request")
        if "method" not in message:
            return None  # a response to something we never send; ignore
        msg_id = message.get("id")
        is_notification = "id" not in message
        handler = self.handlers.get(message["method"])
        if handler is None:
            return None if is_notification else _error(msg_id, -32601, f"Method not found: {message['method']}")
        try:
            result = handler(message.get("params") or {})
        except _RpcError as exc:
            return None if is_notification else _error(msg_id, exc.code, exc.message)
        except Exception as exc:  # keep serving after an unexpected failure
            print(f"agenda-mcp: {message['method']} failed: {exc!r}", file=sys.stderr)
            return None if is_notification else _error(msg_id, -32603, f"Internal error: {exc}")
        return None if is_notification else {"jsonrpc": "2.0", "id": msg_id, "result": result}

    def serve(self, stdin=None, stdout=None) -> None:
        stdin = stdin or sys.stdin
        stdout = stdout or sys.stdout
        for line in stdin:
            line = line.strip()
            if not line:
                continue
            try:
                message = json.loads(line)
            except json.JSONDecodeError:
                response: Optional[Dict[str, Any]] = _error(None, -32700, "Parse error")
            else:
                if isinstance(message, list):  # batch (2025-03-26 only)
                    responses = [r for r in (self.handle(m) for m in message) if r is not None]
                    response = responses or None  # type: ignore[assignment]
                else:
                    response = self.handle(message)
            if response is not None:
                stdout.write(json.dumps(response, ensure_ascii=False) + "\n")
                stdout.flush()


class _RpcError(Exception):
    def __init__(self, code: int, message: str):
        super().__init__(message)
        self.code = code
        self.message = message


def _error(msg_id: Any, code: int, message: str) -> Dict[str, Any]:
    return {"jsonrpc": "2.0", "id": msg_id, "error": {"code": code, "message": message}}


def main() -> None:
    Server(Agenda(AgendaClient())).serve()


if __name__ == "__main__":
    main()
