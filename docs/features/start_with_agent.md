# Start with Claude or Codex

## What it does

Puts a button on each todo for every agent installed on this Mac: Claude,
Claude in Terminal, Claude in VS Code and Codex. They show when you hover the
todo, each with its app's own icon. Click one for a short form, already
filled in:

- **Folder:** where the agent should work, taken from the todo or its
  project. If there's none, type one, and Agenda can save it to the project.
- **How to start:** make a plan and wait for your go-ahead, or start right
  away.
- **Instructions:** anything the todo doesn't say.

**Start** opens the agent's own app with the first message written. You read
it there and send it. **Show prompt** shows the exact message beforehand, and
**Copy prompt** lets you paste it into any other agent.

Claude in VS Code takes two clicks: **Open the folder**, then **Open the
chat** once VS Code shows it. The first time, VS Code asks whether to allow
the link. The Claude app asks you to confirm the folder each time. Codex asks
the first time you use a folder, and your message appears once you answer.

The message names the todo and tells the agent to read the rest from Agenda,
so connect your agent first, under **Agent tools (MCP)** in Settings. Agenda
itself sends nothing over the internet. Once you press send, the message and
whatever the agent reads go to the company that runs it (Anthropic or
OpenAI).

## How to turn it on

Open **Settings** and switch on **Start with Claude or Codex** under
**Labs**. The choice is shared by every window on this Mac.

## Turning it off

Switch it off in the same place. The buttons go away and Agenda is exactly
as it was. Folders and notes you saved stay.

## Agent appendix

- **Setting key:** `start_with_agent` (in `FEATURES`, `features.py`)
- **Kind and default:** `bool`, default `False`
- **Scope:** `board` (stored in the `feature_flags` table)
- **Stage:** `labs`
- **Reading it:** `agendaFeature('start_with_agent')` in `static/index.html`;
  `features.effective_value(conn, 'start_with_agent')` in `main.py`
- **API:** `GET /api/agent-start/agents` (installed agents),
  `GET /api/agent-start/icons/<key>` (the app's icon as PNG),
  `GET /api/todos/<id>/agent-start` (folders and warnings),
  `POST /api/todos/<id>/agent-start/prompt` (the message; opens nothing),
  `POST /api/todos/<id>/agent-start` (opens the app). All are 404 while the
  switch is off.
- **Files touched:** `agent_start.py` (new), `main.py`, `features.py`,
  `static/index.html`, `static/tutorial/tutorial.json`,
  `mac/Agenda/scripts/assemble-app.sh` (bundles `agent_start.py`),
  `tests/test_agent_start.py`, `tests/browser/tutorial_walkthrough.mjs`
- **Data it stores:** nothing new in the database. The last folder per
  project and the note checkbox are in `localStorage`, key
  `agenda.agentStart`.
- **Icons:** read from the installed app and converted with macOS `sips`, so
  the repository holds no other company's logo. Without an icon the button
  shows a plain terminal symbol, and so does the single button shown when no
  agent is installed, where the form only offers **Copy prompt**.
- **Invariants:** the server writes the message and the link, accepts only
  agents in `AGENTS` and folders that exist (with paths up to
  `MAX_FOLDER` characters, so the longest prompt fits a `claude-cli://`
  link), and runs macOS `open` with an
  argument list, never a shell. Agenda never sends the message and never
  marks the todo running: the agent does that when it begins.
- **Off test:** `test_start_with_agent_off_unchanged` in
  `tests/test_agent_start.py`
- **Tutorial:** `web:start-with-agent`
