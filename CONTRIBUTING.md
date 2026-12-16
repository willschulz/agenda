# Contributing to Agenda

Thanks for helping build Agenda. This guide covers the development workflow
and the few rules that keep the project healthy.

## New to this? Building a feature with an AI agent

You don't need to know Python, Swift, or git to contribute. An AI coding
agent can do the typing, and this repository tells it how to work here
safely. A first feature usually looks like this:

1. **Keep using the release app** for your real work. Your experiments
   never touch it or its data.
2. **Get the code:** `gh repo clone willschulz/agenda` (or `git clone`), then
   `cd agenda`. You need the [GitHub CLI](https://cli.github.com) signed in
   (`gh auth login`) to open pull requests.
3. **Start your agent in that folder** (for example, run `claude`) and
   describe the feature the way you'd describe it to a colleague: what you
   want to see, and why.
4. **Look at it.** The agent runs a private copy of Agenda at
   `http://127.0.0.1:8551` with its own starter board. Click around, and keep
   asking for changes until it's right.
5. **Optional: connect your agent to your own board.** Agenda's
   [MCP server](agent-integration/docs/MCP.md) lets the agent track the work
   on your real board (the practice copy stays separate). In Agenda, open
   **Settings → Agent tools (MCP)** and copy the Claude Code command (or the
   JSON for other clients). If your Agenda doesn't have that section yet,
   it arrives with the next update; until then, from this folder:
   `claude mcp add --scope user agenda -- python3 "$PWD/agent-integration/mcp/agenda_mcp.py"`.
6. **Ask the agent to open a pull request.** It runs the checks and writes up
   the change. The maintainer reviews it, and once it's merged, it arrives
   in everyone's Agenda, yours included, through the next automatic update.

Why not just run your own build? A build you make yourself can't use iCloud
sync (that needs the official signing identity) and doesn't update itself,
so you'd be stuck on a private copy. Sending changes back is how you get
your feature *and* keep sync and updates.

Small, single-purpose pull requests are easiest to review and ship fastest.
If you have an idea but don't want to build it, open a
[feature request](https://github.com/willschulz/agenda/issues/new/choose)
instead.

## Ground rules

- **Discuss larger changes first.** For anything bigger than a bug fix or a
  small UI tweak, open an issue (or comment on an existing one) describing
  what you want to build, so we can agree on the approach before you write
  much code.
- **Local-first and private by design.** Agenda keeps user data on the user's
  Mac. New features must not send board content, notes, or paths over the
  network, and must not add analytics or third-party model calls. If a
  feature needs a network request, document exactly what is sent and where,
  and make it a no-op when the tool isn't in use.
- **The database is user data.** Schema changes go in `db.py` as additive,
  idempotent migrations. Never drop or rewrite columns that existing
  installs depend on.
- **Keep the stack simple.** The web UI is one file of vanilla HTML, CSS,
  and JS with no build step, so please don't add a bundler or framework. New
  Python dependencies need a good reason, because every one ships inside the
  app.

## Every feature is a switch

People use Agenda in different ways, and we want everyone's improvements in
one app instead of in private copies that each bundle several
customizations. So each contribution should be a discrete piece that every
user can choose to turn on or off.

- **A new feature or widget** (a calendar, a panel, a new view) comes with
  an on/off switch in Settings. It starts **off** unless the maintainer
  decides otherwise, so existing users see no change until they turn it on.
- **A different take on something Agenda already does** (another way to
  track progress or deadlines, another ordering) becomes a new *mode* of a
  setting. The current behavior stays as the default mode. Don't replace or
  remove it.
- **One switch per pull request.** If your change has several parts that
  someone might want separately, open one PR for each part.
- **Turning a feature off hides it. It never deletes anything.** Any data
  the feature stores is kept, and it's still there when the feature is
  turned back on.
- **With the switch off, Agenda behaves exactly as before.** Add a test
  showing that, plus tests of the feature with the switch on.
- **Name the switch after what the user sees**, for example "Show
  calendar", not the name of a function in the code.

Use the existing settings as your model. `points_enabled` is an on/off
switch and `board_sort` has two modes. Each is a column in the `settings`
table, added by an additive migration in `db.py` along with a
`SCHEMA_VERSION` bump. Both appear in `get_settings()` and
`patch_settings()`, in `SettingsUpdate` in `main.py`, and as a control in the
Settings pane in `static/index.html`.

If you're not sure whether your idea is a new feature or a change to
Agenda's core behavior, ask in an issue first.

### Already changed your own copy?

If you or your agent changed an installed Agenda directly, for example by
editing the files inside `Agenda.app`, or keep a fork with several changes:

1. Write down your Agenda version (Agenda → About) and make a list of the
   separate features in your copy.
2. Compare your copy with current `main`. In an installed app, the server
   and web UI files are in `Agenda.app/Contents/Resources/server/`.
3. For each feature, start a new branch from current `main` and rebuild
   only that feature there, behind its own switch. Don't try to merge your
   whole copy at once.
4. Open one PR per feature. Once they're merged, reinstall the official
   release so you get iCloud sync and automatic updates back, with your
   features included.

### The maintainer may tidy a PR before merging

To fit a contribution into the app, the maintainer (or their agent) may
change it before merging: rename a switch, change its default, move it
under an existing setting, or split a PR into smaller ones. These changes
are pushed to your branch, so leave "Allow edits by maintainers" ticked when
you open the PR. Your authorship stays in the history.

## Workflow

1. Fork the repository (or create a branch if you have write access).
2. Set up the dev environment as described in
   [README → Getting started](README.md#getting-started-development). In
   short: `scripts/dev.sh`.
3. Make your change on a feature branch, behind its own switch (see
   [Every feature is a switch](#every-feature-is-a-switch)), with tests
   where practical:
   - Python behavior → `tests/test_*.py` (`unittest`)
   - Swift app or sync behavior → `mac/Agenda/Tests/` or
     `apple/AgendaSyncCore/Tests/`
4. Run the checks locally with `scripts/check.sh`. It runs the same steps
   as CI: Python tests, Swift tests, the agent-pack verifier, and the privacy
   gate.

5. Open a pull request against `main` and fill in the template. CI runs the
   same checks, and `main` requires a passing CI run and one approving
   review.

For UI changes, include a before/after screenshot in the PR. Check both
light and dark mode.

## The privacy gate

`scripts/verify-public.sh` scans every tracked file for personal paths
(`/Users/<name>/`), private network addresses, personal email addresses, and
credential-shaped strings. CI fails if anything matches. Use placeholders
such as `~/Projects/example` or `<your-apple-id>` in code, tests, and docs.

If you have your own private terms you never want to commit (hostnames,
project names), list them one regex per line in `.privacy-patterns.local` at
the repo root. That file is gitignored, and both verifiers pick it up.

Never commit `.env` files, databases (`*.db`), signing identities,
provisioning profiles, or API keys.

## Testing against real data safely

`scripts/dev.sh` and the Agenda Sandbox app
(`mac/Agenda/scripts/try-first-run.sh`) each use their own database, so
neither can touch your real board. `./install.sh` is different: it replaces
`~/Applications/Agenda.app`, and the new build uses the same database as your
installed copy. It refuses to replace a signed release unless you pass
`--replace-signed`. Before testing a migration or anything destructive
against real data, back up first with **Settings → Reveal Backups in
Finder**. Agenda also keeps automatic snapshots.

## Signing, releases, and iCloud sync

Contributors build ad-hoc signed copies with `install.sh`. Those builds run
fully but skip iCloud sync, which needs CloudKit entitlements tied to the
official Apple Developer team. Signed releases, notarization, and the
Sparkle update feed are handled by the maintainer
([`mac/Agenda/RELEASE.md`](mac/Agenda/RELEASE.md)). A merged change ships in
the next release.

## Code style

- Python: standard library first, type hints on new functions, `from
  __future__ import annotations`, and small pure helpers that are easy to
  unit-test.
- Swift: Swift 5 language mode (set in `Package.swift`). Follow the existing
  file structure.
- JS/CSS: follow the patterns in `static/index.html`. Colors come from the
  existing CSS variables, and every change has to work in light and dark
  mode.
- Comments explain *why*, not *what*.

## License

By contributing, you agree that your contributions are licensed under the
GNU General Public License v3.0 or later, the same license as the project.
