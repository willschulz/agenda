# Links from other tools

## What it does

If something on your Mac keeps pages about your todos, such as reports, papers
or tickets, it can tell Agenda which page belongs to which todo. When you open
that todo, the pages are buttons at the top of its window, next to the links in
its brief. A page the brief already links to isn't shown twice. With more than
four, the first three show and **N more** opens the rest.

Your todos don't change: nothing is written into a brief or a note.

There's nothing to turn on in Agenda. Until a tool sends links, everything
looks and works as before. Agenda never asks for them, and never opens or
checks the pages by itself.

Ask your agent if you'd like this for something you use. For a single link on
a single todo, put it in the brief.

The links stay on this Mac. The iPhone app doesn't show them; links in a brief
do show there.

## Agent appendix

- **No switch:** a maintainer feature. It does nothing until a program on this
  Mac calls the API.
- **API:** `PUT /api/todo-links/<source>` with `{"links": [{"todo", "url",
  "title"}]}` replaces that source's whole list, in display order. Send the
  full list each time; sending the same one again changes nothing. `[]` removes
  it. One bad link refuses the whole list (400) and keeps the old one. At most
  5,000 links; `http` and `https` only, with no user name or password in the
  address. `GET /api/todo-links` lists sources.
- **Reading:** `GET /api/todo-notes?ids=...`, which a todo's window already
  asks for when it opens, adds `links` to todos that have some. MCP `get_todo`
  returns them too.
- **Data it stores:** table `todo_links` (additive; not synced; not part of the
  board, search or usage). Links to a number that isn't on the board are kept
  and unused; deleting a todo or project leaves its links until the tool's
  next list (todo numbers are never reused). Completed and Later todos keep
  theirs.
- **Invariants:** no request leaves the Mac and none is added to the page.
  Titles are drawn as text. Paired devices can't reach the API.
- **Files touched:** `todo_links.py`, `main.py`, `db.py`, `static/index.html`,
  `static/tutorial/tutorial.json`, `mac/Agenda/scripts/assemble-app.sh`,
  `agent-integration/mcp/agenda_mcp.py`, `agent-integration/docs/API.md`,
  `tests/test_links_from_tools.py`, `tests/test_agenda_mcp.py`,
  `tests/browser/links_from_tools.mjs`, `README.md`, this page
- **Tests:** `tests/test_links_from_tools.py` and
  `tests/browser/links_from_tools.mjs` (Chrome, not run in CI)
- **Tutorial:** `web:context.todo-links`, shown only on a todo that has some
