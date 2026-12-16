## What does this change?


## The switch

<!-- Which setting turns this on or off (or which new mode it adds), and its default.
     A bug fix with nothing to switch: say so. See CONTRIBUTING.md, "Every feature is a switch". -->

## Why?

<!-- Link the issue if there is one: "Closes #123" -->

## How was it tested?

- [ ] `scripts/check.sh` passes (or the steps it skipped are noted here)
- [ ] Tried it in `scripts/dev.sh` or the Agenda Sandbox app
- [ ] With the switch off, Agenda behaves as before (a test shows it)
- [ ] Screenshots for UI changes (light and dark mode)

## Checklist

- [ ] No personal paths, hostnames, project names, or credentials (`scripts/verify-public.sh` passes)
- [ ] Schema changes, if any, are additive and idempotent migrations in `db.py`
- [ ] No new network requests, or they're documented and a no-op when unused
