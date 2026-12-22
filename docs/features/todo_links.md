# Open todos from links

## What it does

Lets a link open a todo in Agenda. Every todo has a number: hover it to see
it. Put `agenda://todo/` in front, as in `agenda://todo/12`, and you have a
link you can put in a note, an email, a document or a web page. Clicking it
brings Agenda forward with that todo's window open.

If you use the board in a browser on this Mac, add `#todo=12` to the board's
own address instead: `http://127.0.0.1:8552/#todo=12`.

A link only shows the todo. It can't tick, edit or delete anything, whoever
wrote it. If you're in the middle of an edit in Agenda, the link leaves it
alone and asks you to finish first. If there's no todo with that number,
Agenda says so.

Your browser may ask before it opens Agenda from a web page. That's the
browser checking with you, and Chrome can remember your answer for a site.

## How to turn it on

Open **Settings**, then **Labs**, and switch on **Open todos from links**.
The choice applies to your board on this Mac.

Links work on the Mac your board is on. Todo numbers belong to one board, so
a link you send to someone else would open whatever has that number on
theirs, or nothing. The iPhone app doesn't open these links yet.

## Turning it off

Switch it off in the same place. The board ignores `#todo=` addresses again.
macOS still brings Agenda forward when you click an `agenda://` link, because
the app stays registered for them, but Agenda only tells you the switch is
off.

## Agent appendix

- **Setting key:** `todo_links` (in `FEATURES`, `features.py`)
- **Kind and default:** `bool`, default `False`
- **Scope:** `board` (stored in the `feature_flags` table)
- **Stage:** `labs`
- **Reading it:** `agendaFeature('todo_links')` in `static/index.html`. The
  server and the Swift code don't read it.
- **The scheme:** `agenda://todo/<number>`, registered in the Mac app's
  `Info.plist` (`CFBundleURLTypes`). `TodoLink.todoNumber` accepts exactly
  that (no query, fragment, user, port or further path) and passes only the
  integer to the page's `agendaOpenTodo(number)`. A link that arrives while
  the board loads waits for it. `agenda://` links of any other shape are
  reserved: the page says the link doesn't name a todo.
- **The Agenda Sandbox** uses `agenda-sandbox://` (`try-first-run.sh`), so it
  never takes a click meant for the installed app.
- **The hash:** `#todo=<number>` on load or on `hashchange`; it's removed from
  the address once followed.
- **Files touched:** `features.py`, `static/index.html`,
  `static/tutorial/tutorial.json`, `mac/Agenda/Sources/Agenda/TodoLink.swift`,
  `WebView.swift`, `AgendaApp.swift`, `AgendaRuntime.swift`, `Info.plist`,
  `mac/Agenda/scripts/try-first-run.sh`, `tests/test_todo_links.py`,
  `tests/browser/todo_links.mjs`, `tests/browser/tutorial_walkthrough.mjs`,
  `mac/Agenda/Tests/AgendaTests/TodoLinkTests.swift`, this page
- **Data it stores:** nothing
- **Invariants:** following a link sends no writes. It never replaces a
  dialog that holds unsaved edits, nor the rows editor.
- **Off test:** `test_todo_links_off_unchanged` in `tests/test_todo_links.py`;
  `tests/browser/todo_links.mjs` checks the same in Chrome
- **Tutorial:** `web:todo-links`
