# Working on Agenda's source code (for AI coding agents)

This file is for an agent changing Agenda itself: Claude Code reads it as
`CLAUDE.md`, and Cursor, Codex and others read the same file as `AGENTS.md`.
The person you're working with may be an experienced developer or someone
building their first feature. Explain what you're doing in plain language,
show them the result in a browser before calling anything done, and never
assume they know git, Swift, or this codebase.

`agent-integration/claude/CLAUDE.md` is a different thing: a file Agenda
ships so users' agents can track work on their board. It is product content,
not instructions for this repository.

**Maintainers:** these instructions are written for contributors. If you're
working with the project's maintainer and their own workspace has rules for
Agenda (for example, about merging PRs or deploying to their installed app),
follow those rules where they differ from this file.

## When the user asks you to change their Agenda

Most people sending you here aren't developers. They've told you something
like "follow AGENTS.md when I ask for changes to Agenda" and then asked for
a feature. Do the whole job below without asking them to learn any of it:
they should see their change appear in their everyday Agenda, and hear from
you in plain words what you did. Ask them only for decisions (what the
feature should do, whether it looks right) and for the one-time GitHub
sign-in.

1. **Set up once.** Check the installed app:
   `scripts/use-my-code.sh status` (from a checkout) tells you whether their
   Agenda can run their own code; if it says it's too old, ask them to
   choose **Agenda → Check for Updates…**. Work in a fork kept in one
   stable folder (for example `~/agenda`):
   `gh repo fork willschulz/agenda --clone` (the user may need to run
   `gh auth login` once; let them do the sign-in themselves). The fork's
   `upstream` remote is this repository.
2. **Plan the switch** (see "Every feature is a switch") and tell the user
   in a sentence what you'll build, which existing part of Agenda it builds
   on, and how it's turned on.
3. **Build it on its own branch from upstream:**
   `git fetch upstream && git switch -c <short-name> upstream/main`. Write
   tests, run `scripts/check.sh`, and look at it yourself in
   `scripts/dev.sh` (port 8551, a throwaway board) until it works. Don't
   make the user test half-finished work.
4. **Put it in their Agenda:** run `scripts/use-my-code.sh on` from the
   folder whose code should run. It backs up their board, restarts Agenda on
   that code and reports what's running. Agenda keeps its signature, so
   iCloud sync, the iPhone app and meetings keep working. Restarting stops
   a meeting recording on this Mac, so ask first if they might be in one.
   Then tell them it's in their Agenda, and that the **Your own code** label
   in the board's bottom-right corner shows it. After further edits:
   `scripts/use-my-code.sh reload`.
5. **More than one unmerged feature?** Keep a local branch `my-agenda` that
   merges `upstream/main` and each of their feature branches, and run their
   Agenda from that (`git switch my-agenda && git merge <branch>`, then
   `reload`). Never put `my-agenda` in a PR.
6. **Send it back.** Open one PR per feature (see "Sharing the change").
   Tell the user it's waiting for review, and that when it's accepted it
   reaches everyone, them included, in a normal update.
7. **After their Agenda updates,** run `scripts/use-my-code.sh status`. If
   everything they're running is in the release, `scripts/use-my-code.sh off`
   returns them to the built-in code. Otherwise rebuild `my-agenda` on the
   new `upstream/main` and `reload`.

If `use-my-code.sh` refuses because the copy's **sync code** differs from
the installed app's, the two are on different versions. If their copy is
older, update it from `upstream/main`. If `upstream/main` is newer than
their app on sync, base the copy on their installed version instead
(`git fetch upstream --tags`, then the `v<version>` tag that matches
**Agenda → About**), or wait for the update. Never edit sync code to get
past the check. If their copy fails to start, `status` prints its error;
Agenda itself falls back to its built-in code (an orange **Built-in code**
label), so their board is never out of reach.

Changes to the native Mac app (`mac/Agenda/Sources/`: windows, menus,
Settings panes, sync) can't run this way. Build and try those in the
Agenda Sandbox (below), send the PR, and tell the user it arrives with an
update.

## The one rule that protects the user's data

There are two Agendas on this Mac. You test only against the second; the
first runs their code only through `scripts/use-my-code.sh`, once a change
works.

| | Installed Agenda | Your development copy |
|---|---|---|
| What | `~/Applications/Agenda.app`, the user's daily app | this checkout |
| Data | `~/Library/Application Support/Agenda/agenda.db`, their real board | `data/dev.db`, or `data/my-board.db` (a copy of their board), gitignored |
| Port | `127.0.0.1:8552` | `127.0.0.1:8551` (`scripts/dev.sh`) or 8562 (Agenda Sandbox) |

- **Never** read from, write to, copy, migrate, or delete the real database,
  and never send test requests to port 8552. To try a feature on the user's
  own data, use `scripts/dev.sh --my-board`: it copies Agenda's newest
  backup (never the live database) into `data/my-board.db`, leaves meetings
  out, and switches off usage tracking in the copy.
- **Never** run `mac/Agenda/install.sh` or `scripts/install-my-build.sh`.
  Either one replaces their signed app with an unsigned build that has no
  iCloud sync (so no iPhone and no meetings from the phone) and doesn't
  update itself. `scripts/use-my-code.sh` is how their changes reach their
  everyday Agenda. Those two scripts are for the maintainer.
- If the user's agent setup includes Agenda's pickup/closeout workflow or
  its MCP server (tools such as `start_work` and `close_out`), using them to
  track *this* work on their board is fine. That's using Agenda, not testing
  it.
- The MCP server (`agent-integration/mcp/agenda_mcp.py`) talks to port 8552
  unless `AGENDA_URL` says otherwise. When you change or try it, run it
  against the dev server, `AGENDA_URL=http://127.0.0.1:8551`, never the real
  board. If you register it with a client for testing, use a different name
  so the user's own `agenda` server stays as it is, for example
  `claude mcp add agenda-dev --env AGENDA_URL=http://127.0.0.1:8551 -- python3 "$PWD/agent-integration/mcp/agenda_mcp.py"`,
  and remove it afterwards (`claude mcp remove agenda-dev`). Its tests
  (`tests/test_agenda_mcp.py`) already use a temporary database.

## Run it

```bash
scripts/dev.sh            # server + web UI at http://127.0.0.1:8551, data/dev.db
scripts/dev.sh --fresh    # start over from the starter board
scripts/dev.sh --my-board # the same, on a copy of the user's own board
```

Suggest `--my-board` when a feature is easier to judge on real projects
(deadlines, calendars, progress views). Say first that it copies their
latest backup into this folder, where it stays out of git.

The first run downloads the pinned Python the app bundles (no Xcode needed).
Python edits reload on their own; after editing `static/index.html`, reload
the page. Most features (anything in the board, dialogs, the API) can be
built and checked entirely this way.

Changes to the native Mac app (`mac/Agenda/Sources/`: windows, menus,
Settings panes, sync) need Xcode or the Command Line Tools. Try them in the
separate sandbox app, which has its own data and port and runs beside the
real one:

```bash
mac/Agenda/scripts/try-first-run.sh          # build + launch with a fresh board
mac/Agenda/scripts/try-first-run.sh --keep   # relaunch, keeping its data
```

## Where things live

| To change… | Edit |
|---|---|
| Anything you see on the board | `static/index.html` (one file of vanilla HTML/CSS/JS, no build step) |
| The HTTP API | `main.py` |
| Stored data | `db.py`: additive, idempotent migrations only |
| A feature's on/off switch | `features.py` plus `docs/features/<key>.md` |
| The Learn Agenda tutorial | `static/tutorial/tutorial.json` (board), `ios/Sources/Tutorial/tutorial-chapters.json` (iPhone); how-to in `docs/tutorial.md` |
| Board ordering / todo hierarchy | `board_order.py`, `todo_structure.py` |
| The Mac app shell | `mac/Agenda/Sources/Agenda/` (SwiftUI) |
| Agent setup files users install | `agent-integration/` (rules, docs, API reference) |
| The MCP server for agents | `agent-integration/mcp/agenda_mcp.py`, docs in `agent-integration/docs/MCP.md` |

`README.md` has the architecture and data model; `CONTRIBUTING.md` has the
project's ground rules.

## Ground rules (from CONTRIBUTING.md)

- **Local-first.** No new network requests, analytics, or third-party model
  calls. Board content never leaves the Mac.
- **Keep the stack simple.** No frameworks, bundlers, or `node_modules`. New
  Python dependencies need a strong reason, because each one ships in the app.
- **The database is user data.** Never drop, rename, or rewrite columns.
- **Light and dark mode.** Use the existing CSS variables; check both.
- **Maintainer-only areas.** Don't change signing, entitlements, bundle IDs,
  release scripts, the Sparkle update feed, or CloudKit sync behavior
  (`sync_*.py`, `apple/AgendaSyncCore`, `CloudKit*` files). If a feature
  seems to need that, stop and explain why to the user so they can raise it
  in an issue.

## Every feature is a switch

Contributions land in the one shared app, not in personal copies, so build
each one as a discrete piece that users can turn on or off. Plan the switch
before you write the feature, and tell the user about it in plain words.
Details are in CONTRIBUTING.md under "Every feature is a switch".

- A new feature or widget gets an on/off setting, **off** by default.
- An alternative to existing behavior (progress tracking, deadlines,
  ordering) becomes a new mode of a setting. The current behavior stays as
  the default; never replace or remove it.
- **Build into what's there.** Before adding a field, button, menu or
  panel, find the existing part of Agenda that does something close
  (search `static/index.html` and `main.py` for it) and extend it: a new
  choice in its menu or a new mode of its setting, not a second control
  beside it. A todo row has one control per idea. Reuse an existing field
  when it means what you need; add a new one only when it means something
  different, and say why in the PR (CONTRIBUTING.md, "Build into what's
  there"). Tell the user, in the plan, what you'll build on.
- **Ask whether it belongs on the iPhone too.** For every feature or fix,
  ask: would this have a natural counterpart in the iPhone app (`ios/`)?
  Usually yes for anything about todos, projects, progress or meetings;
  usually no for things that only make sense on a Mac (opening Mac apps,
  styling the web board). If yes, building and testing the iPhone side is
  part of the job, in the same PR or a second one: its switch goes in the
  iPhone's own Labs (Meetings › Settings › Labs), it gets an iPhone
  tutorial chapter, and you run the iPhone tests in a simulator
  (`docs/IPHONE.md`). If the iPhone side needs new synced data, that sync
  change is maintainer-only: build the rest and say in the PR exactly
  what needs to sync. If the user doesn't use an iPhone or can't build the
  iPhone app, don't build it; say in the PR what the counterpart would be,
  and the maintainer builds it. If there's no natural counterpart, say why
  in the PR.
- With the switch off, the app behaves exactly as before. Test that.
  Turning a feature off hides it and never deletes its data.
- Fixes are not features: a bug fix, or a change the maintainer decides on
  to fix something confusing (one place for all settings, say), ships to
  everyone with no switch. Don't wrap those in `features.py`. If you can't
  tell whether a change is a fix or a feature, ask the user.
- Features the maintainer adds directly may ship without a switch;
  contributions arrive as switches.
- Register the switch in `features.py`, nowhere else. That one entry gives
  it a row in Settings (under **Features**, or **Labs** while it's
  experimental), storage, and `GET`/`PATCH /api/features`. No migration,
  no `SCHEMA_VERSION` bump, no edits to `get_settings` or `SettingsUpdate`.
  Read it with `agendaFeature('<key>')` in `static/index.html`, or
  `features.effective_value(conn, '<key>')` on the server.
- Choose its scope: `board` (one choice for the board on this Mac, stored
  in its database) or `device` (each device chooses, stored in the
  browser). New ideas start with `stage="labs"` and default off; the
  maintainer moves them to `stable`.
- Write its page: copy `docs/features/_template.md` to
  `docs/features/<key>.md`. The top half is for people and appears behind
  "Learn more" in Settings, so use plain words. The "Agent appendix" below
  it lists files, data, invariants, and the off test.
- Name the off test `test_<key>_off_unchanged`. `tests/test_features.py`
  fails if a registered switch has no doc page or no such test.
- Give it a tutorial: a short Learn Agenda chapter marked
  `"feature": "<key>"`, named in `tutorial="web:<chapter>"`, which
  Settings opens with **Show me** once the switch is on (see "Before you
  say it's done" and `docs/tutorial.md`).
- Older settings (`points_enabled`, `board_sort`, ...) stay in the
  `settings` table because the iPhone app syncs them. Don't move them,
  and don't add new switches there.
- If the user's request bundles several ideas, suggest one switch, and one
  PR, for each.
- If the user already changed their installed app or a fork, don't port the
  whole copy at once. Follow "Already changed your own copy?" in
  CONTRIBUTING.md: rebuild one feature at a time on a fresh branch of `main`.

## Before you say it's done

1. Check the change yourself in `scripts/dev.sh` (or the sandbox app), then
   show it to the user in their own Agenda (`scripts/use-my-code.sh on`).
2. Add or update a test where practical: Python in `tests/test_*.py`
   (`unittest`), Swift in `mac/Agenda/Tests/` or `apple/AgendaSyncCore/Tests/`.
3. **Teach it in Learn Agenda, or say why not.** Every change someone can
   see ships with its tutorial in the same PR (`docs/tutorial.md`):
   - A new feature switch: a short chapter marked `"feature": "<key>"`
     (two to five steps), named in the switch's `tutorial=` and on its doc
     page's `**Tutorial:**` line. Settings opens it with **Show me**.
   - Any other visible change (a fix, a new or renamed control, label,
     shortcut or flow): add or update the steps it touches, word for word
     with the screen, on the board and on the iPhone.
   - Changing or removing something a step points at? Search both step
     files for its id, class and on-screen words, and update those steps
     now, not later.
   - Nothing visible changed (tests, tooling, an internal fix)? Write
     "No tutorial needed: <reason>" in the PR; for a switch, put the reason
     in `no_tutorial=`.
   Then play it: `node tests/browser/tutorial_walkthrough.mjs <shots-dir>`
   (its own port and throwaway board), and look at the screenshot of every
   step you added or changed: the card mustn't cover what the step teaches,
   only the thing to use should pulse, and the words must match the screen.
   Fix what you see before calling it done. If you can't finish a tutorial,
   say so in the PR: the maintainer's agent writes it before merging.
4. **The iPhone side** (see "Ask whether it belongs on the iPhone too"):
   built and tested in a simulator, or the PR says why not.
5. Run `scripts/check.sh` (the same checks as CI) and fix what fails. Never
   weaken a test or the privacy gate to get it passing. It includes
   `tests/test_tutorial_sync.py`, which fails when a tutorial step points at
   an element, anchor or request that's gone, or a switch names no tutorial.

## Sharing the change

The repository is public, and `main` is protected: changes arrive by pull
request and need the maintainer's review.

1. Work on a branch, never on `main`:
   `git switch -c <short-description>`.
2. Keep each pull request to one feature or fix, behind one switch. Small
   PRs get reviewed and released fastest.
3. Commit, push, and open the PR with `gh pr create`. Fill in the template in
   plain English: what changed, why, the switch that turns it on and its
   default, its tutorial (or why it needs none), how it was tested, and a
   screenshot for anything visible. Leave maintainer edits allowed: the
   maintainer may tidy the PR before merging.
4. Don't merge it yourself. Tell the user it's waiting for review and that,
   once merged, it reaches every installed Agenda, theirs included, through
   the next automatic update.

Everything in this repo is public, including commit messages and PR text.
Never include the user's real projects, todos, names, file paths, hostnames,
or credentials. `scripts/verify-public.sh` catches some of this, not all of
it. A user can list extra private words in `.privacy-patterns.local`
(gitignored), one regex per line.

## Personal tweaks without changing the app

If the user wants something only for themselves, such as a script that
files todos from email or a weekly report, it may not need a code change at
all. While Agenda is running, its local API at `http://127.0.0.1:8552` reads
and updates their board (`agent-integration/docs/API.md`), and the MCP
server gives any MCP-capable agent the same access as tools
(`agent-integration/docs/MCP.md`). Suggest those routes when they fit, and
say so before writing to their real board.
