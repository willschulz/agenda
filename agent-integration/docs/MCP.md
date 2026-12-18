# MCP server

`mcp/agenda_mcp.py` exposes the local Agenda API as
[Model Context Protocol](https://modelcontextprotocol.io) tools, so any MCP
client (Claude Code, Claude Desktop, Cursor and others) can work with Agenda
without `curl` or a shell. It is one file, uses only the Python standard
library (3.9 or newer), and runs locally over stdio. It talks to the Agenda
app at `http://127.0.0.1:8552`; set `AGENDA_URL` to point elsewhere.

The workflow instructions (`claude/CLAUDE.md`, the Cursor rules) still apply:
they cover judgment, such as reading northstars first or deciding whether to
reuse a todo. The MCP server makes the mechanical parts hard to get wrong:

- No tool can set or clear `in_progress`; that flag stays the user's.
- `start_work` sets `running`. `close_out` always leaves a lab note, then
  clears `running` or completes the todo.
- Completing needs a stated basis (the user approved, or the agent created
  the todo for the user's request and verified the work) and a project
  rollup note.
- New todos are never parked in `Later…`. `park_in_later` needs the user's
  approval, quoted, which is saved as a note.
- Titles are at most eight words. Notes are appended, never replaced.
- Review handoffs are placed as the top child of the reviewed todo, or at the
  top of the main list when that todo is parked.

## Tools

| Tool | Writes | Purpose |
|---|---|---|
| `list_projects` | no | Projects with row, open-todo count, running todos |
| `get_project` | no | Northstars, paths, recent notes, open-todo outline; `others_todos` lists what other people are responsible for |
| `get_todo` | no | Pickup context: todo, notes, ancestors, children, project context |
| `search_todos` | no | Keyword search, optionally including completed todos |
| `start_work` | yes | Mark a todo `running` before the first change |
| `add_note` | yes | Append a lab note to a todo or project |
| `create_todo` | yes | New todo: top of list, child (`parent_id`), or directly below another (`follows_todo_id`); `owner` names someone else who is responsible (it goes in the card's `Others…` section); optional `brief` |
| `create_review_card` | yes | Needs-review handoff for decisions only the user can make; optional `brief` |
| `set_brief` | yes | Set, replace, or remove a todo's brief (markdown pinned atop its dialog) |
| `close_out` | yes | Note plus clear `running`, or rollup plus complete |
| `park_in_later` | yes | Park a top-level todo in `Later…` with the user's approval |
| `update_project_context` | yes | Append northstars or paths the user approved (quoted) |
| `meeting_shred_trial` | no | Report of the crypto-shredding trial: meetings, devices, would-be losses, coverage gaps, switch bar |
| `list_meetings` | no | Meetings newest first: tags, summary, decisions, action items; filter by project or words |
| `get_meeting` | no | One meeting in full, transcript paged |
| `tag_meeting` | yes | Tag a meeting with a project, or remove a tag |
| `correct_meeting_transcript` | yes | Fix mis-transcribed names and terms (`"wrong => right"`); the original is kept |
| `record_meeting_review` | yes | Save the approved summary, decisions, ideas, action items |
| `start_meeting_review` | no | The post-meeting review steps for a meeting (see below) |
| `get_style` | no | The board's custom style: CSS, whether **Custom style** is on, the last change, and the styling API (tokens, hooks, how to write a change) |
| `set_style` | yes | Replace the custom style; returns what was removed (anything that could load from the network); `dry_run` checks without saving |
| `style_history` | no | Kept versions of the style, newest first |
| `revert_style` | yes | Undo: back to the previous version, or a given one (itself undoable) |

Reordering and other edits are not tools; use the [local API](API.md) for
those, with the user's approval.

## Prompt: meeting review

The server also offers one MCP prompt, `meeting_review` (in Claude Code:
`/mcp__agenda__meeting_review [meeting id]`). It, or asking an agent to
"review meeting M12", runs the post-meeting review that
`start_meeting_review` returns:

1. Read the whole transcript, notes, chat and shared-screen text, other
   recordings of the same meeting, the tagged and suggested projects, and
   earlier meetings about them.
2. Fix obvious mis-transcriptions (names, datasets, terms) against the
   projects' context, keeping the original.
3. Ask the user every question that would change what gets recorded
   (projects, mis-heard names or numbers, unclear references, owners,
   whether something tentative was decided), in one batch, before writing.
4. Draft the summary, topics, decisions, ideas, action items (the user's,
   other people's, finished or obsolete todos), a lab note per project and
   any proposed northstars, for the user to approve. Another tool's summary
   (Zoom's, dropped as notes) serves as a checklist, verified against the
   transcript.
5. Write what was approved: the meeting's review, project notes, todos,
   notes on touched todos.
6. Offer to start sub-agents on the user's action items: first those that
   need no questions, then the rest once the user answers.

With the Labs switch **Sensitive meetings** on, a meeting the user marked
sensitive comes with stricter steps: everything stays on the user's board,
with no summary page, publishing, share links or other tools, and the agent
says so up front ([sensitive_meetings](../../docs/features/sensitive_meetings.md)).

## Changing how Agenda looks

With the Labs switch **Custom style** on, users can ask their agent to
restyle the board ("calmer colours", "smaller titles", "make it look like
a terminal"). The agent calls `get_style`, which returns the current CSS
and the styling API: CSS custom properties (tokens) such as `--accent` or
`--card-title-size`, stable selectors (hooks) such as `.card-title` or
`.todo.flagged`, and the prefix every selector starts with so it wins in
both looks and both colour schemes. It then calls `set_style` with the
whole stylesheet, changed only as asked, and a short summary. The board
updates live. The agent tells the user what changed and that
`revert_style`, or **Undo** in Settings › Appearance, takes it back; the
last 50 versions are kept.

A style can't load anything from the network: `set_style` removes web
fonts, `@import`, remote `url()`s and backslash escapes, and lists what it
removed. A style that hides Settings is paused by pressing Esc three times.
Details: [custom_style](../../docs/features/custom_style.md).

## Setup

The server ships inside Agenda.app. Keep Agenda running, open **Settings**,
and under **Agent tools (MCP)**:

- **Copy Claude Code command** and run it in a terminal. It registers the
  server for all your Claude Code projects (`--scope user`).
- **Copy JSON config** for any other MCP client (Claude Desktop, Cursor) and
  add it to that client's MCP settings.

Both run the server with the Python bundled in Agenda, so nothing else needs
to be installed. They use `-I -B`, which keeps Python from writing into the
app bundle (that would break its code signature). The copied command already
contains the paths for your install; it looks like this:

```bash
claude mcp add --scope user agenda -- \
  /Applications/Agenda.app/Contents/Resources/python/bin/python3 -I -B \
  /Applications/Agenda.app/Contents/Resources/agent-integration/mcp/agenda_mcp.py
```

From a source checkout instead, run `agent-integration/mcp/agenda_mcp.py`
with any Python 3.9 or newer.

If you move Agenda.app, copy the command again and re-register.

## Check it

Ask the agent to list your Agenda projects. If Agenda isn't running, the tools
say so and ask you to open it.
