# Contributing to Agenda

Thanks for helping build Agenda. This guide covers the development workflow
and the few rules that keep the project healthy.

## New to this? Building a feature with an AI agent

You don't need to know Python, Swift, or git to contribute. An AI coding
agent does the work, and this repository tells it how. If you haven't set
Agenda up yet, start with [docs/START.md](docs/START.md).

1. **Install the official Agenda** from the
   [download page](https://willschulz.github.io/agenda-releases/) and use it
   as usual.
2. **Tell your agent once:** "When I ask you to change Agenda, follow
   https://github.com/willschulz/agenda/blob/main/AGENTS.md". (Claude Code,
   Codex, Cursor and others all read that file.)
3. **Ask for what you want,** the way you'd describe it to a colleague:
   what you want to see, and why.
4. **Look at it in your own Agenda.** When the change works, your agent
   switches your everyday Agenda to run it, with iCloud sync and the iPhone
   app still working. The **Your own code** label in the bottom-right
   corner shows it. Keep asking for changes until it's right.
5. **It comes back to everyone.** Your agent sends the change to the
   project as a pull request (you'll need a free GitHub account, and to sign
   in once when it asks). Once the maintainer accepts it, it arrives in
   everyone's Agenda, yours included, through the next automatic update.

If something looks wrong, click the label and choose **Use built-in code**,
or ask your agent to switch back.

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
- **Fixes aren't features.** A bug fix, or a change the maintainer decides
  on to fix something confusing (for example, keeping all settings in one
  place), ships to everyone without a switch. Making a fix optional would
  leave people unsure how their app behaves. If you aren't sure whether
  your change is a fix or a feature, ask in the issue or PR.
- **Features the maintainer adds directly may ship without a switch.**
  Contributions arrive as switches.

### Build into what's there

A feature should feel like part of Agenda, not something bolted on beside
it. Before you add a field, a button, a menu or a panel, look for the part
of Agenda that already does something close, and build on that.

- **Extend before adding.** If a todo already has a control for a similar
  job, add your option to that control (a new choice in its menu, a new
  mode of its setting) instead of putting a second control next to it. A
  todo row should have one control per idea: one for dates, one for
  effort, one for context.
- **Reuse data before adding data.** If an existing field means what you
  need, use it. Add a new field only when it means something different,
  and say why in the PR. For example, a day you plan to do a todo isn't its
  deadline: storing it as the deadline would make the todo overdue the day
  after. So it gets its own field, but it shares the deadline's button.
- **Look at it with the switch on.** Check that the board doesn't show two
  ways to do the same thing, and that the old way still works when the
  switch is off.
- **The PR says what it builds on.** The template asks which existing
  controls and data your change uses or extends, and why anything new was
  needed. The maintainer checks this in review.

### Does it belong on the iPhone too?

Agenda is one app on a Mac and an iPhone. For every feature or fix, ask
whether it has a natural counterpart on the iPhone: usually yes for
anything about todos, projects, progress or meetings, usually no for
things that only make sense on a Mac. If it does, build and test the
iPhone side as part of the same job (a second PR is fine): a switch in the
iPhone's own Labs, an iPhone tutorial chapter, and the iPhone tests run in
a simulator. Data the iPhone needs that doesn't sync yet is the
maintainer's part: say in the PR what needs to sync. If you don't use an
iPhone or can't build the iPhone app, say in the PR what the counterpart
would be, and the maintainer builds it. If there's no natural counterpart,
say why.

### Where switches live

Every switch is one entry in `features.py`, plus a short page about it in
`docs/features/`. That's all it takes for the switch to appear in Settings
with your name on it and a "Learn more" link to your page. New ideas
appear under **Labs** at first; the maintainer moves the ones that settle
in to **Features**.

Your page has two halves. The top half is for people, in plain words: what
the feature does, how to turn it on, and what happens when you turn it off.
The bottom half, the "Agent appendix", is for agents and reviewers: the
files it touches, what it stores, and the test that proves "off" changes
nothing. Start from `docs/features/_template.md`.

For agents, the rules in detail:

- Add a `Feature(...)` to `FEATURES` in `features.py` with `key`
  (snake_case, never renamed after release), `label`, `summary` (one
  plain-language sentence), `kind` (`"bool"` or a tuple of modes),
  `default`, `scope` (`"board"`: stored in the board's database;
  `"device"`: stored per browser), `stage` (`"labs"` or `"stable"`), `doc`
  (`<key>.md`), and `contributors` (the GitHub handle of each person who
  built it, once each, for example `("octocat",)`).
- Read it with `agendaFeature('<key>')` in `static/index.html`, or
  `features.effective_value(conn, '<key>')` on the server. The Settings
  rows and `GET`/`PATCH /api/features` come from the registry, so don't add
  controls or API fields by hand.
- No migration or `SCHEMA_VERSION` bump is needed for the switch itself.
  If the feature stores its own data, add that in `db.py` as an additive
  migration, and keep it when the switch is off.
- Add a test named `test_<key>_off_unchanged`. `tests/test_features.py`
  fails if any registered switch lacks its doc page or that test.
- Set `tutorial="web:<chapter>"` to the Learn Agenda chapter that teaches
  it (see [Every change comes with its tutorial](#every-change-comes-with-its-tutorial)),
  or `no_tutorial="<why>"` if nothing on screen changes, and say the same on
  the doc page's `**Tutorial:**` line. `tests/test_tutorial_sync.py` fails
  if neither is set or the chapter doesn't exist.
- Older settings (`points_enabled`, `board_sort`, and the rest of the
  `settings` table) stay where they are, because the iPhone app syncs
  them. Board-scope switches in `features.py` don't reach the iPhone yet.

If you're not sure whether your idea is a new feature or a change to
Agenda's core behavior, ask in an issue first.

## Every change comes with its tutorial

Agenda teaches itself with **Learn Agenda**, a hands-on tutorial that rings
the real control and waits for you to use it, on the board and on the
iPhone. It only helps if it matches the app, so it changes with the app:

- **Every change someone can see ships with its tutorial, in the same pull
  request.** A new feature switch gets a short chapter of its own (two to
  five steps) that Settings opens with **Show me** next to **Learn more**.
  A fix or any other visible change (a control, label, shortcut or flow
  added, moved, renamed or removed) adds or updates the steps it touches,
  in the words the screen uses.
- **Changing something a tutorial step points at updates that step in the
  same pull request.** CI fails when a step points at an element, an
  iPhone anchor or a server request that's gone. It can't tell whether the
  words still match the screen, so play the tutorial and look.
- **Nothing visible?** Tests, tooling and internal fixes need no tutorial.
  Say so in the PR ("No tutorial needed: tests only").
- **Not sure how to write one?** Say so in the PR. The maintainer's agent
  writes the tutorial before merging, so no change lands without one.

[`docs/tutorial.md`](docs/tutorial.md) shows how to write a step, run the
walkthrough that plays every step in a browser, and check its screenshots.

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

### Before it reaches Labs: the maintainer's pass

Every contribution gets a refinement pass from the maintainer (with their
agent) before it's released, even in Labs. The pass checks correctness and
security, fits the feature into what's already there, builds or finishes
its iPhone counterpart and its tutorials, and tries it on a copy of a real
board. Small, clear fixes are made by the maintainer in a follow-up PR
rather than sent back to you. So a merged PR may look a little different
by the time it ships.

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
   [Every feature is a switch](#every-feature-is-a-switch)), with its
   tutorial (see [Every change comes with its tutorial](#every-change-comes-with-its-tutorial))
   and tests where practical:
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
light and dark mode. For anything visible, include the tutorial step that
teaches it (see [Every change comes with its tutorial](#every-change-comes-with-its-tutorial)).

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
neither can touch your real board.

`scripts/dev.sh --my-board` runs the same development server on a **copy**
of your board (`data/my-board.db`). The copy is made from Agenda's newest
automatic backup, so the live database is never opened. Meetings are left
out, because their rows point at your real meeting folders, and AI usage
tracking is switched off in the copy. Change the copy as much as you like;
`scripts/dev.sh --my-board --fresh` makes a new one.

`./install.sh` is different: it replaces `~/Applications/Agenda.app`, and the
new build uses the same database as your installed copy. It refuses to
replace a signed release unless you pass `--replace-signed`. Before testing a
migration or anything destructive against real data, back up first with
**Settings → Reveal Backups in Finder**. Agenda also keeps automatic
snapshots.

## Your change in your everyday Agenda

Vibe-coding needs a fast loop, and a feature waiting for review shouldn't
keep you from using it. `scripts/use-my-code.sh` runs your installed,
official Agenda on your own copy of its code:

```bash
scripts/use-my-code.sh on       # run this checkout's code (backs up your board first)
scripts/use-my-code.sh reload   # restart Agenda after more edits
scripts/use-my-code.sh status   # which code is running, and why
scripts/use-my-code.sh off      # back to the app's built-in code
```

Only the Python server and the board (`main.py`, `db.py`, `static/`, ...)
come from your copy. The app itself stays the signed release, so iCloud sync,
the iPhone app, meetings from the phone and automatic updates all keep
working. A small label in the board's bottom-right corner shows **Your own
code** while it runs.

Two safety checks protect your board and your sync:

- **Sync code must match.** Before using a copy, Agenda checks that its sync
  code (`sync_*.py` and the `/api/sync` routes in `main.py`) is exactly the
  installed app's (`own_code_check.py`). If not, it keeps its built-in code
  and `status` says why. Bring your copy to the same version as your app
  (update from `main`, or base it on the `v<version>` tag of your installed
  release), or update the app.
- **A broken copy falls back.** If your copy doesn't start, Agenda runs its
  built-in code instead and shows an orange **Built-in code** label;
  `status` prints your copy's error.

Changes to the native Mac app (`mac/Agenda/Sources/`) can't run this way; try
them in the Agenda Sandbox and they arrive with a release. To try the whole
flow without touching your real Agenda, build the Sandbox
(`mac/Agenda/scripts/try-first-run.sh`) and run
`AGENDA_SANDBOX=1 scripts/use-my-code.sh on`.

Once everything you run is merged and released, `scripts/use-my-code.sh off`.
Database migrations only ever add, so the release still opens your board.

`scripts/install-my-build.sh` and `mac/Agenda/install.sh` replace the signed
app with your own build instead. Those builds have no iCloud sync and don't
update themselves, so they're for the maintainer, not for everyday use.

## Updating the Python packages

The Mac app bundles its Python packages, so their versions are pinned:
`requirements.in` lists the ones Agenda uses directly, and `requirements.txt`
is generated from it with an exact version for each of those and everything
they depend on. Don't edit `requirements.txt` by hand. To move to newer
versions, with [uv](https://docs.astral.sh/uv/) installed:

```bash
uv pip compile requirements.in -o requirements.txt --universal \
    --python-version 3.12 --upgrade --exclude-newer "7 days" \
    --custom-compile-command 'see CONTRIBUTING.md, "Updating the Python packages"'
mac/Agenda/scripts/vendor-python.sh   # reinstall them into the bundled Python
scripts/check.sh
```

`--exclude-newer "7 days"` skips releases less than a week old, so a bad one
has time to be noticed and withdrawn. For an urgent security fix, use a
shorter time. To move one package only, replace `--upgrade` with
`--upgrade-package <name>`.

Always run `vendor-python.sh` after `requirements.txt` changes, before
building the app. `scripts/dev.sh` notices the change by itself, but
`assemble-app.sh` and `scripts/check.sh` reuse the Python that is already in
`mac/Agenda/vendor`, with whatever versions it has. Commit both files in
their own pull request.

## Signing, releases, and iCloud sync

iCloud sync needs CloudKit entitlements tied to the official Apple Developer
team, so only the signed release syncs. Your changes still run inside it
(above). Signed releases, notarization, and the Sparkle update feed are
handled by the maintainer ([`mac/Agenda/RELEASE.md`](mac/Agenda/RELEASE.md)).
A merged change ships in the next release.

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
