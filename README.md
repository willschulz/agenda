# Agenda

A calm, local-first project tracker for macOS, designed to make active work
visible without adding friction. Agenda keeps projects and todos on one board
with a clean, ADHD-friendly layout. It works offline, and it's built to be
picked up and driven by local coding agents such as Claude Code and Cursor.

- **Native macOS app** with a bundled Python runtime. No Homebrew, Python
  install, account, or server needed.
- **Your data stays on your Mac**: one SQLite database, with optional private
  iCloud sync to the companion iOS app on signed builds (turn on Settings →
  This Mac → Sync with iPhone and iPad; setup in [docs/IPHONE.md](docs/IPHONE.md)).
- **Agent-ready**: a local HTTP API plus a portable pickup/closeout workflow
  for Claude Code and Cursor.
- **On-device intelligence only**: optional Apple Foundation Models titles and
  insights. No third-party model calls.

> **Just want the app?** Download the latest signed, notarized DMG from
> [agenda-releases](https://github.com/willschulz/agenda-releases/releases).
> Installed copies update themselves through Sparkle. This repository is the
> source code.
>
> **New here?** [Start here](docs/START.md): install, put it on your iPhone,
> and change Agenda by asking your own AI agent.

## Contents

- [Features](#features)
- [Getting started (development)](#getting-started-development)
- [Project layout](#project-layout)
- [Architecture](#architecture)
- [Data model](#data-model)
- [API](#api)
- [AI and usage tracking](#ai-and-usage-tracking)
- [Agent integration](#agent-integration)
- [iOS app](#ios-app)
- [Backups and restore](#backups-and-restore)
- [Contributing](#contributing)
- [License](#license)

## Features

- **Rows as priority tiers**: portrait-aspect project cards arranged in rows,
  highest priority at the top. A new board starts with Top of Mind, Nearly
  Done, In Development, Early Stage, and Future Ideas.
  **Settings → Edit Rows** zooms the board out and turns it into the row
  editor: rename, add, reorder, and delete rows in place; a deleted row's
  projects move to the row above.
- **Learn Agenda**: a hands-on, guided tutorial on the user's own board. A
  new board offers it first: the user adds a real todo to Correspondence and
  Life Stuff (Top of Mind starts with those and Work Miscellany), shapes the
  rows, and adds a project to each. Later chapters cover todos, organizing,
  context, search, agents, Pulse, and settings. Replay any chapter from
  **Settings → Learn Agenda**. A feature switch has a short chapter of its
  own, opened by **Show me** next to the switch once it's on. Every visible
  change ships with its steps ([docs/tutorial.md](docs/tutorial.md)).
- **Project cards**: name, optional deadline badge, and an ordered todo list
  with blockers marked by a red edge, an "Others…" list
  (open by default) of tasks other people are responsible for, and a
  "Later…" disclosure for parked `for_later` items.
- **Nested todos**: drag to reorder, nest, and move todos between projects.
- **`in_progress` status**: a purple left bar with a play marker, toggled from
  each todo's hover controls. Completing a todo clears it.
- **Daily progress**: completed todos fill the daily-goal heatmap in the
  header. Hovering a past day shows per-project counts, and each project
  expands to the exact completed tasks.
- **Effort points (optional)**: **Settings → Effort points** gives each todo a
  weight (1, 2, 3, 5, 8, 13) for the heatmap and velocity.
  Unpointed completed todos count as 0.25. When it's off, the default for new
  boards, every task counts as 1 and point badges are hidden. Points already
  set are kept and return when it's switched back on.
- **Two-tier project context**:
  - **Northstars** (per project): durable goals and principles, pinned above
    the notes and read first by agents.
  - **Lab notes** (on projects and todos): reverse-chronological
    `{ ts, author, text }` entries that humans and agents append to.
- **On-device title shortening**: a long todo keeps its original text in
  `notes[0]` and gets a concise title, at most one line, eight words, and 60
  characters. Titles come from Apple's Foundation Models framework on
  supported Macs, with a deterministic fallback everywhere else.
- **Agenda Pulse**: *Plan today* and *Stale work* suggestions derived
  deterministically from the database. On supported Macs the on-device model
  can pick and rephrase up to three candidates, but it can't change tasks.
- **Recent activity**: a header list of recently created, edited, noted, or
  completed todos. Selecting one jumps to it on the board.
- **Live updates**: every open window or tab stays current through a
  Server-Sent Events stream.
- **Board zoom**: pinch the trackpad (or press ⌘− / ⌘= / ⌘0) to step the
  board between 100% and 40%, an optical zoom that shrinks everything
  together, so more of it fits on screen. The header stays
  full size, a small pill shows the level (click it to reset), and each
  device remembers its zoom.
- **Usage-limit pace dials**: optional gauges for your Claude subscription
  limits (see [AI and usage tracking](#ai-and-usage-tracking)).
- **Custom style**: **Settings → Appearance** starts from Classic or
  Alternate; then ask your agent (through the MCP server) or write CSS to
  make the board your own. Every change can be undone, and nothing in a
  style can load from the internet ([docs/custom_style.md](docs/custom_style.md)).
- **Other devices**: **Settings → Other devices** pairs a phone running
  Agenda for Android, which reaches this Mac's board privately over
  Tailscale. Nothing remote is accepted until you save the Mac's Tailscale
  name and pair a device ([docs/remote_devices.md](docs/remote_devices.md),
  [docs/ANDROID.md](docs/ANDROID.md)).
- **Links to todos**: `agenda://todo/<number>` in a note, an email or a web
  page opens that todo on this Mac. A link only shows the todo
  ([docs/todo_links.md](docs/todo_links.md)).
- **Links in their own app**: links in briefs and notes open in your browser;
  **Settings → This Mac → Open links in** sends one site's links to its Mac app
  instead ([docs/link_apps.md](docs/link_apps.md)).
- **Links from other tools**: a tool on this Mac can attach the pages it keeps
  to your todos, and they show as buttons in the todo's window
  ([docs/links_from_tools.md](docs/links_from_tools.md)).

## Getting started (development)

Requirements: an Apple Silicon Mac running macOS 13 or later. The web UI and
server need nothing else: `scripts/dev.sh` downloads the same pinned Python
the app bundles. Building the native app needs Xcode 16 or later (or the
matching Command Line Tools). On-device AI features need macOS 26 with Apple
Intelligence enabled. Everything else works without it.

**Building features with an AI agent?** Open the repo in Claude Code, Cursor,
or Codex and describe what you want. `CLAUDE.md` (also `AGENTS.md`) tells the
agent how to work here safely. See also
[CONTRIBUTING → New to this?](CONTRIBUTING.md#new-to-this-building-a-feature-with-an-ai-agent).

### 1. Run the server and web UI directly (fastest loop)

```bash
git clone https://github.com/willschulz/agenda.git
cd agenda
scripts/dev.sh            # http://127.0.0.1:8551, data in ./data/dev.db
scripts/dev.sh --fresh    # start again from the starter board
```

Python changes reload automatically; reload the browser after editing
`static/index.html`. The development board lives at `./data/dev.db`
(gitignored), and the server uses port 8551, so it never touches an
installed Agenda (port 8552, its own database). To manage your own Python
instead, `pip install -r requirements.txt` into a Python 3.12+ virtualenv and
run `AGENDA_DB_PATH=./data/dev.db uvicorn main:app --reload --port 8551`. See
`.env.example` for the other settings.

### 2. Build the native app

To try Mac-app changes beside your installed Agenda, without touching it:

```bash
cd mac/Agenda
./scripts/try-first-run.sh   # separate "Agenda Sandbox" app, own data and port
```

To replace your installed app with your build:

```bash
cd mac/Agenda
./scripts/vendor-python.sh   # first run only: pinned, checksum-verified CPython
./install.sh                 # swift build, assemble, ad-hoc sign, install, launch
```

`install.sh` installs to `~/Applications/Agenda.app` and launches it. The
build is ad-hoc signed, so it runs only on your Mac and has **no iCloud
sync** (that needs a signed build with CloudKit entitlements) and no
automatic updates. It also opens the same database as the release app,
`~/Library/Application Support/Agenda/agenda.db`. Because of that, it refuses
to replace a signed release unless you pass `--replace-signed`. Back up
first, and reinstall the release DMG afterwards to get sync and updates
back.

See [`mac/Agenda/README.md`](mac/Agenda/README.md) for details on the app.
Signed, notarized releases are covered in
[`mac/Agenda/RELEASE.md`](mac/Agenda/RELEASE.md) and are made by the
maintainer.

### 3. Run the tests

`scripts/check.sh` runs everything CI runs (`--quick` for just the Python
tests and privacy gate). Individually:

```bash
# Python (server, sync contract, usage ledger, insights)
PYTHONPATH=. python -m unittest discover -s tests

# Swift (macOS app and local-AI contract)
(cd mac/Agenda && swift test)

# Swift (shared CloudKit sync core)
(cd apple/AgendaSyncCore && swift test)

# Agent-integration pack and privacy gate
agent-integration/scripts/verify-pack.sh
scripts/verify-public.sh
```

CI runs all of these on every pull request.

## Project layout

```
main.py                 FastAPI app: routes, SSE, background tasks
db.py                   SQLite connection, schema, additive migrations
seed.py                 Generic starter board for fresh installs
board_order.py          Ordering and nesting rules
todo_structure.py       Todo hierarchy helpers
insights.py             Agenda Pulse (deterministic candidates + local AI)
sync_*.py               CloudKit sync contract, tombstones, recovery
usage_*.py              AI usage ledger and usage-limit pacing
pricing.json            Price table for API-equivalent cost estimates
static/                 The single-file web UI (vanilla HTML/CSS/JS, no build)
tests/                  Python tests (unittest)
mac/Agenda/             Native macOS app (SwiftUI + SwiftPM), packaging scripts
apple/AgendaSyncCore/   Swift package shared by the Mac and iOS sync code
apple/AgendaMeetingCore/      Meeting transcript model, speaker alignment, Markdown, iCloud record
apple/AgendaMeetingPipeline/  On-device transcription + speaker separation (iOS; harness for Mac)
meetings.py             Files iPhone meeting transcripts (folders on disk)
meeting_drop.py         Reads meeting files dropped on the board (Zoom VTT, chat, notes)
meeting_store.py        Meetings in the database, project tags, project guessing
ios/                    iOS companion app (XcodeGen project)
agent-integration/      Claude Code / Cursor setup guides, API reference, rules
public-release/         Files published to the agenda-releases repository
scripts/                Repository tooling (privacy gate)
```

## Architecture

```text
Agenda.app (SwiftUI)
  ├─ WKWebView ─────────────► http://127.0.0.1:8552  (static/index.html)
  ├─ PythonSupervisor ──────► bundled CPython 3.13 + FastAPI (main.py)
  │                             └─ ~/Library/Application Support/Agenda/agenda.db
  ├─ AgendaAIHelper ────────► Apple Foundation Models (one-shot JSON process)
  ├─ CloudKitCoordinator ───► private iCloud database (signed builds only)
  └─ Sparkle ───────────────► agenda-releases appcast (updates)
```

FastAPI plus a single-file SPA keeps the whole stack readable end to end:
one Python service, one HTML file of vanilla JS, SQLite for state, no build
step, and no `node_modules`. The server binds only to `127.0.0.1`, and that
is the auth perimeter. There is no app-level login.

## Data model

`parent_id` on `todos` supports nesting.

```sql
projects (
  id, name, category, display_order,
  deadline,                        -- ISO date string or NULL
  northstars,                      -- JSON array of strings (durable goals + principles)
  notes,                           -- JSON array of {ts,author,text} lab-note entries (newest first)
  paths_json,                      -- JSON array of filesystem paths
  git_repo,                        -- optional path to a git checkout
  archived,                        -- 0/1; archived cards are hidden
  created_at, updated_at
)

todos (
  id, project_id, parent_id,
  text,                            -- display title (may be shortened on-device)
  is_blocker, for_later,           -- for_later is human-owned Later parking
  in_progress, running, awaiting_review, flagged, display_order,
  owner,                           -- '' = the user; else who else is responsible (Others…)
  brief,                           -- '' or short markdown pinned atop the todo dialog
  completed, completed_at,
  effort,                          -- optional integer effort weight
  notes,                           -- JSON array of {ts,author,text} lab-note entries (newest first)
  paths_json,                      -- JSON array of filesystem paths
  title_status,                    -- '' | 'pending' | 'generated' | 'failed'
  suggestions_json,                -- retained legacy data; no active feature
  suggestions_status,              -- retained legacy data; no active feature
  created_at, updated_at
)

day_overrides (
  date TEXT PRIMARY KEY            -- ISO YYYY-MM-DD; presence = flipped from natural workday state
)

board_rows (                       -- the user's rows ("priority tiers")
  key PRIMARY KEY,                 -- stable id stored in projects.category
  label,                           -- display name; renaming changes only this
  position,                        -- top to bottom; top_of_mind is always 0
  created_at, updated_at
)

feature_flags (                    -- values of the switches in features.py
  key TEXT PRIMARY KEY,            -- the switch's key; rows are never deleted
  value TEXT                       -- JSON: true/false or a mode name
)
```

The full schema and migrations live in `db.py` (`SCHEMA_SQL` plus the
`_migrate_*` functions). Migrations are additive and idempotent. Usage-ledger
and quota tables are created by `usage_ledger.py` and `usage_quota.py`. They
stay on the Mac and are never synced.

## API

| Method | Path | Purpose |
|--------|------|---------|
| `GET` | `/` | Serve `static/index.html` |
| `GET` | `/api/health` | Liveness check |
| `GET` | `/api/capabilities` | Report on-device and deterministic capabilities |
| `GET` | `/api/events` | SSE stream: board version on every write |
| `GET` | `/api/projects` | All projects and their todos, grouped by category |
| `POST` | `/api/projects` | Create a project |
| `PATCH` | `/api/projects/{id}` | Edit name, category, deadline, notes, northstars, paths, git_repo, order, archived |
| `DELETE` | `/api/projects/{id}` | Delete (cascades to todos) |
| `POST` | `/api/projects/{id}/notes` | Prepend a lab note `{text, author}` |
| `POST` | `/api/todos` | Create a todo (long text → on-device title) |
| `PATCH` | `/api/todos/{id}` | Edit text, flags, order, completed, notes, paths, effort, … |
| `DELETE` | `/api/todos/{id}` | Delete |
| `POST` | `/api/todos/{id}/notes` | Prepend a lab note `{text, author}` |
| `POST` | `/api/todos/{id}/complete` | Complete (`completed_at=now()`, clears `in_progress`) |
| `POST` | `/api/todos/{id}/uncomplete` | Clear completion |
| `POST` | `/api/todos/{id}/retry-title` | Retry on-device title generation |
| `POST` | `/api/todos/reorder` | Atomically update `project_id`, `parent_id`, `display_order` |
| `GET` | `/api/insights?mode=…` | Cached or deterministic Pulse insights |
| `POST` | `/api/insights/refresh` | Refine a Pulse mode with the local model |
| `PATCH` | `/api/insights/{id}` | Dismiss, snooze, or clear an insight |
| `GET` | `/api/stats` | Completed effort and per-day accomplishment details |
| `GET` | `/api/day-overrides` | List overridden dates |
| `POST` | `/api/day-overrides/toggle` | Flip a date's workday/holiday status |
| `GET` | `/api/rows` | The board's rows (priority tiers) with project counts |
| `PUT` | `/api/rows` | Apply a row-editor session: rename, add, reorder, delete + move projects |
| `POST` | `/api/onboarding/complete` | Clear the first-run Learn Agenda offer |
| `POST` | `/api/onboarding/restart` | Offer first-run setup again on next load |
| `GET`/`PATCH` | `/api/usage/config` | Opt-in AI usage ledger settings |
| `POST` | `/api/usage/scan` | Scan this Mac's Claude Code logs now |
| `POST` | `/api/usage/events` | Ingest usage in the open event format |
| `GET` | `/api/usage/summary` | Token totals and API-equivalent estimates |
| `GET` | `/api/usage/sessions` | Per-session totals and todo markers |
| `GET` | `/api/usage/by-project` | Estimates per project and day |
| `GET` | `/api/usage/todos/{id}` | Usage attributed to a todo and its subtasks |
| `GET` | `/api/usage/unattributed` | Sessions no rule could attribute |
| `PUT`/`DELETE` | `/api/usage/sessions/{source}/{session_id}/assignment` | Manually attribute a session |
| `GET` | `/api/usage/pricing` | The price table in effect |
| `GET` | `/api/usage/colors` | Each project's chart color |
| `PUT`/`DELETE` | `/api/usage/colors/<project_id>` | Set a project's color (`{"color": "#rrggbb"}`), or clear it |
| `GET` | `/api/quota` | Usage-limit windows with pace |
| `PATCH` | `/api/quota/config` | Pace target and tolerance |
| `GET` | `/api/quota/history` | Raw usage-limit observations |
| `GET`/`POST` | `/api/quota/claude-setup` | Connect or disconnect Claude Code's status line |

[`agent-integration/docs/API.md`](agent-integration/docs/API.md) is the
agent-facing reference.

### Live updates (SSE)

`GET /api/events` holds a `text/event-stream` connection open. Every write
calls `_notify_change()`, which increments a monotonic `_board_version` and
wakes all waiters through an `asyncio.Event`. Each tab opens one
`EventSource` and calls `reload()` only when the version increases, and
never while the user is mid-entry. A 25-second keepalive comment keeps idle
connections open.

## AI and usage tracking

Agenda stores no model-provider credentials and makes no third-party model
calls.

- **Titles and Pulse** use Apple Foundation Models on eligible Macs, through
  the bundled `AgendaAIHelper`, with deterministic fallbacks. Model output can
  only reference candidate IDs that Python supplies; targets, actions, and
  evidence stay deterministic. `GET /api/capabilities` reports which provider
  is active.
- **AI usage ledger (opt-in)** reads the token counts that local coding agents
  already log (Claude Code today) and accepts an
  [open event format](agent-integration/docs/USAGE_EVENTS.md) from any other
  tool. It stores no prompt text. Costs are API-equivalent estimates from
  `pricing.json`, which you can override per install.
- **Usage-limit pace dials** show how fast you're using your Claude 5-hour
  and weekly limits. Turn them on in **Settings → Claude usage limits →
  Connect Claude Code**, which points Claude Code's status line at the bundled
  `usage_statusline.py` bridge. The bridge makes no network calls, and a
  status line you already had keeps showing. The dials appear after Claude
  Code next reports usage. Details are in
  [`USAGE_EVENTS.md`](agent-integration/docs/USAGE_EVENTS.md#usage-limit-pacing-claude).

## Agent integration

[`agent-integration/`](agent-integration/) is a portable pack for Claude Code,
Cursor, and other local agents. It has setup guides, the local API
reference, and pickup/closeout rules. Release builds bundle it (**Agenda →
Settings → Reveal Agent Integration Pack…**), and each GitHub release
attaches it as a ZIP.

The workflow: an agent reads a project's northstars and recent lab notes,
proposes a plan, and waits for confirmation. Humans own `in_progress`, while
agents set `running` only while they're actively working. At closeout the
agent appends a concise lab note and asks before creating follow-ups or
completing work.

Hovering a todo's number copies `Task #<id> "title"`. Paste that into an
agent session to have the pickup rule resolve the todo through the API.

## iOS app

`ios/` contains a companion iPhone/iPad app that syncs with the Mac through
the user's **private** CloudKit database, once they turn on **Sync with
iPhone and iPad** in Agenda for Mac's Settings. It uses the shared
`apple/AgendaSyncCore` package. Generate the Xcode project with
[XcodeGen](https://github.com/yonaskolb/XcodeGen):

```bash
cd ios
xcodegen generate
open AgendaMobile.xcodeproj
```

To run on a device or use CloudKit, change `DEVELOPMENT_TEAM`, the bundle IDs,
and the iCloud container (in `project.yml`, the entitlements, and
`apple/AgendaSyncCore/Sources/AgendaSyncCore/Models.swift`) to ones your Apple
Developer account owns. Unit tests run with `AGENDA_DISABLE_CLOUDKIT=1` and
don't need iCloud. TestFlight distribution notes for the official build are
in [`ios/TESTFLIGHT.md`](ios/TESTFLIGHT.md).

### Meeting transcripts

The iOS app records in-person meetings, transcribes them on the device, works
out who spoke when (and which voice is yours, from a short voice sample), and
sends the transcript to Agenda for Mac. Meeting files from elsewhere (a
Zoom recording folder, a transcript, notes) can be dragged onto the board.
Either way the meeting is stored in Agenda, tagged with the projects it
concerns (Agenda suggests them, ranked), and its files go to one folder per
meeting under `~/Documents/Agenda Meetings/`. The Meetings button lists them;
agents read and review them through the MCP server. A meeting marked
**Sensitive** (on the Mac or the iPhone) keeps an agent's review on your own
board ([docs/sensitive_meetings.md](docs/sensitive_meetings.md)); several
iPhones in the room can record one meeting together
([docs/shared_meetings.md](docs/shared_meetings.md)). Dropped videos are
read for shared screens (stills and their text are kept) and moved to the
Trash after 30 days. Nothing is sent to a transcription
service. See [`ios/MEETINGS.md`](ios/MEETINGS.md) for how it works, where
files go, and how to test it.

## Backups and restore

Every installation backs up its database on startup and every six hours,
using SQLite's Online Backup API. It keeps 30 self-contained, integrity-checked
snapshots in `~/Library/Application Support/Agenda/backups/`. Use **Agenda →
Settings → Reveal Backups in Finder** to see them.

Before an update changes the database's structure, Agenda also saves a
`pre-migration-v<old>-to-v<new>-<time>.db` snapshot in the same folder. These
are kept separately from the rolling backups (the last five are kept). If
that snapshot can't be written, Agenda doesn't start and leaves the database
untouched.

To restore a snapshot:

1. Quit Agenda completely.
2. In `~/Library/Application Support/Agenda/`, rename `agenda.db` to
   `agenda.db.before-restore`, and move `agenda.db-wal` and `agenda.db-shm`
   aside if they exist.
3. Copy the chosen `backups/agenda-*.db` to `agenda.db`.
4. Launch Agenda and check that your projects and todos are there.

Never replace the live database while Agenda is running.

## Contributing

Contributions are welcome. See [CONTRIBUTING.md](CONTRIBUTING.md) for the
development workflow, coding conventions, and the privacy gate every PR must
pass.

## License

Agenda is free software: you can redistribute it and/or modify it under the
terms of the [GNU General Public License](LICENSE), version 3 or (at your
option) any later version. Copyright © 2026 Will Schulz and contributors.

Bundled third-party components keep their own licenses. See
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
