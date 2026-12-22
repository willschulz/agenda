# Local API quick reference

Agenda serves its API at `http://127.0.0.1:8552` while the app is running.
Use an eight-second timeout for reads so a closed app fails quickly.
Address it as `127.0.0.1` or `localhost`: requests naming any other host are
refused (403), and so are changes sent with an `Origin` header other than
Agenda's own page, so other websites can't use the API through a browser.
Scripts and agents send no `Origin` header and are unaffected.

| Method | Path | Purpose |
|---|---|---|
| `GET` | `/api/projects` | Read projects and todos |
| `GET` | `/api/projects?todo_notes=summary` | Same, but each todo carries `notes_count`, `notes_latest_ts` and `notes_rev` instead of note text |
| `GET` | `/api/todo-notes?ids=<id>,<id>` | Note text and `rev` per todo (up to 500 ids; no `ids` returns every todo with notes) |
| `GET` | `/api/search?q=<terms>&include_completed=true` | Find related work |
| `PATCH` | `/api/todos/<id>` | Update `running` or ordinary todo fields |
| `POST` | `/api/todos/<id>/notes` | Append a todo lab note |
| `POST` | `/api/projects/<id>/notes` | Append a project lab-note rollup |
| `POST` | `/api/meetings/import` | Store a meeting from Agenda for iPhone (used by the Mac app) |
| `GET` | `/api/meetings?project_id=&q=&review_status=new&include_suggested=true&limit=` | Meetings newest first, without transcripts; `project_id` filters by tag |
| `GET` | `/api/meeting-reviews/pending?limit=` | Meetings waiting for their post-meeting review, newest first, each once (recordings of one meeting grouped), with `prompt`: the text that starts the review in an agent |
| `GET` | `/api/meetings/<id>` | One meeting: transcript, notes, chat, files, tags, suggestions, review |
| `PATCH` | `/api/meetings/<id>` | Title, or the review: `summary`, `discussed`, `decisions`, `ideas`, `action_items`, `open_questions`, `review_status` (`new`/`reviewed`; applies to every recording of the same session) |
| `POST` | `/api/meetings/<id>/trash` | Move a meeting to Agenda's trash: hidden from every list, restorable for 30 days, then removed and its folder moved to the macOS Trash (deleted for good instead while meeting shredding is on) |
| `POST` | `/api/meetings/<id>/restore` | Take a meeting back out of the trash |
| `GET` | `/api/meeting-trash` | Meetings in the trash, each with `days_left` and `removed_after` |
| `GET` / `PATCH` | `/api/meeting-shred/settings` | Shredding of raw meeting content: `enabled`, `days_after_review` (unreviewed meetings go `max(30, days_after_review)` days after they took place) |
| `GET` | `/api/meeting-shred/preview` | Dry run: every meeting with `status` and the `shred_on` date, under the current settings or the `enabled` / `days_after_review` given |
| `POST` | `/api/meetings/<id>/shred` | Shred one meeting's raw recording and transcript now (`{"confirm": true}`); the review stays. Can't be undone |
| `GET` / `PATCH` | `/api/meeting-shred/trial` | Crypto-shredding trial: report (`verdict`, meetings, devices, `would_be_losses`, `coverage_gaps`, `switch_bar`); `PATCH {"enabled": true}` switches it on. `/trial/work`, `/trial/member` and `/trial/report` are for the Mac app's shadow worker |
| `DELETE` | `/api/meetings/<id>` | Remove a meeting from Agenda now (its files stay on disk) |
| `PUT` | `/api/meetings/<id>/projects/<project_id>` | Tag with a project (`{"status": "tagged"}`) or dismiss a suggestion (`"dismissed"`) |
| `DELETE` | `/api/meetings/<id>/projects/<project_id>` | Remove a tag (not suggested again) |
| `POST` | `/api/meetings/<id>/suggestions` | Recompute the ranked project guesses |
| `POST` | `/api/meetings/<id>/reveal` | Show the meeting's folder in Finder |
| `POST` | `/api/meetings/<id>/corrections` | Fix mis-transcribed words: `{"replacements": [{"from": "Jordyn", "to": "Jordan", "whole_word": true, "case_sensitive": false}]}`; returns counts; the original text is kept |
| `GET` | `/api/meetings/<id>/original` | Transcript, notes and chat as first stored, before corrections |
| `GET` | `/api/meetings/<id>/files?path=<relative path>` | An image from the meeting's folder (screen frames); nothing else is served |
| `POST` | `/api/meetings/<id>/video` | `{"action": "keep"}` keeps the video for good; `"remove"` moves it to the Trash now |
| `POST` | `/api/meetings/backfill` | Store meetings filed on disk before Agenda kept them in its database (also runs at startup) |
| `POST` | `/api/meeting-drop` | Start filing dropped files (`{"names": [...], "last_modified": ms, "project_id": optional}`); returns `drop_id` |
| `PUT` | `/api/meeting-drop/<drop_id>/files?path=<relative path>` | Upload one dropped file as the raw request body |
| `POST` | `/api/meeting-drop/<drop_id>/finish` | Store the meeting, tag it, return it with suggestions; the on-device summary follows |
| `POST` | `/api/todos` | Create a todo or review handoff |
| `POST` | `/api/todos/reorder` | Reorder or reparent todos |
| `PATCH` | `/api/projects/<id>` | Update project northstars or paths |
| `POST` | `/api/todos/<id>/complete` | Complete a todo |
| `POST` | `/api/todos/<id>/uncomplete` | Reopen a todo |
| `POST` | `/api/usage/events` | Submit AI usage (see [`USAGE_EVENTS.md`](USAGE_EVENTS.md)) |
| `GET` | `/api/rows` | Read the board's rows (priority tiers), top to bottom |
| `GET` | `/api/features` | Every feature switch: `key`, `label`, `summary`, `kind` (`bool`/`mode`), `modes`, `default`, `scope`, `stage`, `doc`, `contributors`, and the current `value` |
| `PATCH` | `/api/features` | Set board-scope switches: `{"<key>": <value>, ...}`; unknown keys, device-scope keys, or invalid values are a 400 and nothing is written |
| `GET` | `/api/features/<key>/doc` | The plain-language half of the switch's `docs/features/` page, as `markdown` |

Todo placement fields:

- `parent_id` and `display_order` express relationships to antecedent work.
- `for_later: true` parks a root and its descendants in `Later…`. It is a
  human-owned choice, not a synonym for follow-up.
- `is_followup` is accepted temporarily as a deprecated input alias for
  `for_later`; new integrations must use `for_later`.
- `owner` names someone other than the user who is responsible (at most 60
  characters; `""`, the default, means the user). A root todo with an owner,
  and its sub-items, show in the card's `Others…` section, open by default,
  as a reminder of what to expect from other people. Set it on
  `POST /api/todos` or `PATCH /api/todos/<id>`; `PATCH` with `""` returns the
  todo to the user's own list. Parking (`for_later`) still wins: an owned todo
  in `Later…` stays there.
- `brief` is short markdown pinned atop the todo's dialog (at most 4000
  characters; `""`, the default, means none): what the user should open and
  what to decide. A list item that is a single link shows as a button. Raw
  HTML is not rendered, links must be `http(s)`, `mailto`, or a `file:` path
  to a document or folder, and images show as links. Set it on
  `POST /api/todos` or `PATCH /api/todos/<id>`; `PATCH` with `""` removes it.

A tool on this Mac can attach the pages it keeps to todos, without touching
the todos: `PUT /api/todo-links/<source>` with
`{"links": [{"todo": 12, "url": "https://example.com/report", "title": "June report"}]}`
replaces that tool's whole list (an empty list removes it; one bad link
refuses the list with 400). They show as buttons atop the todo's dialog, after
the brief's own, and `GET /api/todo-notes?ids=12` returns them as `links`.
`GET /api/todo-links` lists the sources. For one link on one todo, use the
`brief` instead.

Rows are user-defined. A project's `category` is a row `key` from
`GET /api/rows` (or the `rows` list in `GET /api/projects`). Show users the
row's `label`, never the key. Agents shouldn't rename, add, or delete rows;
people do that in **Settings → Edit Rows**.

## Feature switches

Optional features are switches listed in `features.py`; Settings shows them
under **Features**, and experimental ones under **Labs**. A `board`-scope
switch is stored in the board's database (`value` is current). A
`device`-scope switch is each device's own choice, kept in the browser's
`localStorage` key `agenda.features`, so the API reports its `default` with
`device_scoped: true` and refuses to set it. Change a user's switches only
when they ask.

## Custom style

The board applies its own CSS (Settings › Appearance),
which agents can change when the user asks (the MCP tools `get_style`,
`set_style`, `style_history` and `revert_style` wrap these):

```bash
curl -sS 'http://127.0.0.1:8552/api/style?reference=true'   # css, version, styling API
curl -sS -X PUT http://127.0.0.1:8552/api/style -H 'Content-Type: application/json' \
  -d '{"css": ":root[data-custom-style][data-scheme] { --radius: 4px; }", "summary": "Square corners", "source": "agent"}'
curl -sS 'http://127.0.0.1:8552/api/style/history?limit=5'
curl -sS -X POST http://127.0.0.1:8552/api/style/revert -H 'Content-Type: application/json' -d '{}'
```

`PUT` replaces the whole stylesheet and returns the cleaned CSS plus
`dropped` (anything that could load from the network is removed); add
`"dry_run": true` to check without saving. CSS too malformed to check is
refused with 400. Revert goes back one version (or to `{"version": N}`) and
is itself saved as a version, so it can be undone. The styling API (tokens,
hooks, the selector prefix) is in `docs/custom_style.md`.

## Health check

```bash
curl -sS --max-time 8 http://127.0.0.1:8552/api/projects >/dev/null
```

If this fails, launch Agenda and retry after the board appears.

## Status ownership

- `in_progress` is human-owned. Agents must never set or clear it.
- `running` is agent-owned. Set it immediately before substantive work and
  clear it whenever the agent session ends.
- Completing a todo clears all status flags automatically.

## Notes

Append notes; never replace the existing notes array:

```bash
curl -sS -X POST -H 'Content-Type: application/json' \
  -d '{"text":"A concise 2–4 sentence update.","author":"agent"}' \
  http://127.0.0.1:8552/api/todos/<id>/notes
```
