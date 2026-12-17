<!--
Copy this file to docs/features/<key>.md (the key from features.py) and
fill it in. The top half is for people: Agenda shows it when someone clicks
"Learn more" in Settings, so write it in plain words, as if to a friend who
uses Agenda but doesn't write code. Everything from "## Agent appendix" down
is for AI agents and reviewers and isn't shown in the app.
-->

# Feature name, as it appears in Settings

## What it does

One or two short paragraphs. What you see when it's on, and why someone
would want it. A screenshot is welcome.

## How to turn it on

Open **Settings** and switch on **Feature name** under **Features** (or
**Labs**, for experimental features). Say whether the choice is shared by
every window on this Mac (board) or made separately on each device.

## Turning it off

Switch it off in the same place. Agenda goes back to exactly how it was.
Anything the feature saved is kept, and it's there again if you turn the
feature back on.

## Agent appendix

- **Setting key:** `feature_key` (in `FEATURES`, `features.py`)
- **Kind and default:** `bool`, default `False` (or the modes, with the
  current behavior as the default)
- **Scope:** `board` (stored in the `feature_flags` table) or `device`
  (browser `localStorage`, key `agenda.features`)
- **Stage:** `labs` or `stable`
- **Reading it:** `agendaFeature('feature_key')` in `static/index.html`;
  `features.effective_value(conn, 'feature_key')` on the server (board scope
  only)
- **API:** `GET /api/features`, `PATCH /api/features {"feature_key": true}`
  (board scope only)
- **Files touched:** list every file this feature changes
- **Data it stores:** tables, columns, or localStorage keys, all added
  additively; turning it off never deletes them
- **Invariants:** what must stay true, for example "with the switch off,
  the board renders exactly as before"
- **Off test:** `test_feature_key_off_unchanged` in `tests/test_<...>.py`
  shows that with the switch off nothing changes
- **Tutorial:** `web:feature-key`, the Learn Agenda chapter that teaches it
  (the same reference as `tutorial=` in `features.py`), or
  `none: <why it needs none>` (the same reason as `no_tutorial=`). See
  `docs/tutorial.md`.
