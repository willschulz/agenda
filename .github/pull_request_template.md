## What does this change?


## The switch

<!-- The switch's key in features.py, its default, its scope (board or device), and
     labs or stable. Link its docs/features/<key>.md page.
     A bug fix with nothing to switch: say so. See CONTRIBUTING.md, "Every feature is a switch". -->

## What it builds on

<!-- Which existing controls, settings and data this change uses or extends
     (for example "adds a choice to the todo's date menu" or "a new mode of
     Effort points"). If it adds a new button, menu, panel or database field,
     say why an existing one couldn't do the job. See CONTRIBUTING.md,
     "Build into what's there". -->

## Tutorial

<!-- Every change someone can see is taught in Learn Agenda, in this PR. Name the
     chapter or steps you added or updated (a switch's own chapter opens from
     Settings > Show me), or write "No tutorial needed: <reason>" (tests, tooling,
     an internal fix). Can't write it? Say so: the maintainer's agent writes it
     before merging. See docs/tutorial.md. -->

## Why?

<!-- Link the issue if there is one: "Closes #123" -->

## How was it tested?

- [ ] `scripts/check.sh` passes (or the steps it skipped are noted here)
- [ ] Tried it in `scripts/dev.sh` or the Agenda Sandbox app
- [ ] With the switch off, Agenda behaves as before (a test shows it)
- [ ] Screenshots for UI changes (light and dark mode)
- [ ] Tutorial: steps added or updated, the walkthrough run and its screenshots checked
      (`node tests/browser/tutorial_walkthrough.mjs <dir>`), or no tutorial needed (reason above)

## Checklist

- [ ] No personal paths, hostnames, project names, or credentials (`scripts/verify-public.sh` passes)
- [ ] Schema changes, if any, are additive and idempotent migrations in `db.py`
- [ ] No new network requests, or they're documented and a no-op when unused
