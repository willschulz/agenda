# Calendar

## What it does

Puts a month calendar above the board, so you can plan which day you'll
work on each todo and see how each day went.

- **The calendar.** Each day turns greener as you finish things, and is
  bolder once you reach your daily goal. A short bar under a date means
  todos are planned for it: red if some were left undone on a day that has
  passed, green once they're all done. Weekends and the days you mark as
  days off are greyed.
- **The day's circle.** Click a day and the big circle shows what you
  finished that day against your daily goal (in points, or in todos if
  you've switched points off). A paler arc shows what's still planned for
  that day, so you can see whether the plan fits.
- **The day's list.** Next to the circle are the todos planned for the
  selected day, with a box to tick each one off, and below them anything
  else you finished that day. Clicking a todo's name takes you to it on its
  card. **Mark as day off** works like clicking a dot did.
- **Planning a todo.** Hover a todo and click its calendar icon to pick
  **Today**, **Tomorrow**, the selected day or any date. You can also drag
  a todo by its circle onto a day, or onto the day's list. Once planned, the
  todo shows its day on its card ("Today", "Thu", "Oct 21"). A todo's
  context window has a **Day** field too.
- **One date button.** The same calendar button sets the todo's deadline,
  under **Deadline** in its menu, so while the calendar is on it takes the
  place of the deadline clock. The card shows both dates on one button,
  such as "Thu · due Fri". A planned day and a deadline stay separate:
  planning a todo for Thursday never makes it overdue on Friday.

While it's on, the calendar takes the place of the row of dots at the top
of the board.

## How to turn it on

Open **Settings** and switch on **Calendar** under **Labs**. The choice
applies to your board on this Mac, in every window.

## Turning it off

Switch it off in the same place. The row of dots comes back, the calendar
icons and the Day field go away, and Agenda looks and works exactly as it
did before. The days you planned are kept: turn the calendar back on and
they're all there again.

## Agent appendix

- **Setting key:** `calendar` (in `FEATURES`, `features.py`)
- **Kind and default:** `bool`, default `False`
- **Scope:** `board` (stored in the `feature_flags` table)
- **Stage:** `labs`
- **Reading it:** `agendaFeature('calendar')` in `static/index.html`;
  `main._calendar_on(conn)` (which calls `features.effective_value`) on the
  server
- **API:** `scheduled_date` (`"YYYY-MM-DD"` or `null`) on
  `POST /api/todos`, and `scheduled_date` with `scheduled_date_set: true`
  on `PATCH /api/todos/{id}` (`null` clears it). Setting a day while the
  switch is off is refused with 409; clearing one always works. A date
  that isn't a real day is refused with 422. While on, every todo from
  `GET /api/projects`, `GET /api/projects/{id}`, search and the single-todo
  routes carries `scheduled_date`; while off the key is absent, as before
  the feature. The calendar reads `/api/stats` (`by_day`,
  `accomplishments_by_day`) and `/api/day-overrides/toggle`, both
  unchanged; `since` reaches back to the first cell of the month on screen.
- **Files touched:** `features.py`, `db.py`, `main.py`, `static/index.html`,
  `static/tutorial/tutorial.json`, `static/tutorial/tutorial.js` (the day
  menu joins `OPEN_UI`), `tests/browser/tutorial_walkthrough.mjs`,
  `tests/test_calendar.py`, this page
- **Data it stores:** `todos.scheduled_date` (TEXT, NULL unless planned),
  added by `db._migrate_add_todo_scheduled_date` only if missing, so a board
  that already has the column (from an earlier personal build) keeps its
  values. A nullable column rewrites no data, so like the touched columns
  (#91) it doesn't bump `SCHEMA_VERSION`. It isn't in
  `SYNC_TRACKED_TODO_FIELDS` or the sync snapshot:
  the day stays on this Mac and never bumps `sync_revision`, and the iPhone
  doesn't see it. Turning the switch off never clears it.
- **Invariants:** with the switch off, the board renders as before (the
  header dots, no panel, no day buttons, no Day field), todo API responses
  have no `scheduled_date` key, and no write can set a day. Planning a day
  never changes a todo's other fields or its sync revision. The ring counts
  exactly what the header dots counted (`/api/stats`, unpointed todos at
  `DEFAULT_UNPOINTED_EFFORT`), plus planned open todos for the paler arc.
- **Off test:** `test_calendar_off_unchanged` in `tests/test_calendar.py`
- **Tutorial:** `web:calendar`, a four-step Learn Agenda chapter
  (`static/tutorial/tutorial.json`) that **Show me** opens from the
  switch's row in Settings once it's on: the month, the day's circle,
  planning a todo with its calendar icon (`.todo-day-btn`, the menu's
  `[data-day]` buttons), and the day's list. In the main tour, the
  `todos.dot` step is skipped while the calendar is on and `todos.ring`
  points at the circle instead.
