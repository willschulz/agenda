# Sensitive meetings

## What it does

Some meetings shouldn't go anywhere but your own board: a personnel
conversation, a health matter, research data you promised to keep close.
This switch lets you mark a single meeting **Sensitive**. Nothing is marked
unless you mark it, one meeting at a time.

**What changes when you mark a meeting sensitive**

- The meeting shows a small grey **Sensitive** label in the Meetings list,
  in a project's meetings, and in the meeting's own window.
- When you ask an agent (Claude, for example) to review it, Agenda gives the
  agent stricter instructions: keep the whole review on your board. The
  summary, decisions, action items, notes and todos go into Agenda as
  usual, but the agent is told not to make a summary page for the other
  attendees, not to publish or make share links, not to put the meeting
  into other tools (web searches, email, chat, documents), and to say at
  the start that the meeting is marked sensitive.
- The "review this meeting" prompt the Mac app offers after a recording
  says the same thing.
- If the same meeting was recorded on more than one device, marking one
  recording marks the meeting.

**What doesn't change**

- **The review still goes through your agent.** Reviewing a meeting means
  your agent reads the transcript, and your agent's AI runs at its
  provider (Anthropic, for Claude). Marking a meeting sensitive doesn't
  change that, and Agenda can't technically stop an agent from ignoring its
  instructions. What it changes is what Agenda asks the agent to do with
  the meeting afterwards. If a meeting must not reach any AI service at
  all, don't review it with an agent: read it yourself in Agenda.
- Recording, transcription, speaker labels and the on-device summary work
  exactly as before. They already happen on your iPhone or Mac.
- Nothing is deleted. Marking or unmarking only changes the label and the
  instructions; shredding and the trash work as before.
- The mark lives on your Mac. Your iPhone doesn't see it.
- **Shared meetings** (the iPhone Labs feature for recording with someone
  else in the room) happen on the phones while you record, before the Mac
  knows about the meeting, so this mark can't stop a meeting from being
  shared. If a meeting is sensitive, don't invite anyone to share it.
  Marking it later doesn't take back a transcript the other person already
  has.

## How to turn it on

Open **Settings** and switch on **Sensitive meetings** under **Labs**. The
choice applies to your board on this Mac. Then open a meeting (the
Meetings button on the board, or a project's meetings) and click **Mark
sensitive** next to its date. Click **Unmark sensitive** to undo it.

## Turning it off

Switch it off in the same place. You can no longer mark new meetings,
and meetings you never marked look and work exactly as before.

**Meetings you already marked stay sensitive.** Marking a meeting is a
decision about that meeting, so the switch doesn't undo it: the label
stays, agents still get the stricter instructions, and the meeting keeps
its **Unmark sensitive** button. To make a meeting ordinary again, unmark
it there, one meeting at a time.

## Agent appendix

- **Setting key:** `sensitive_meetings` (in `FEATURES`, `features.py`)
- **Kind and default:** `bool`, default `False`
- **Scope:** `board` (stored in the `feature_flags` table)
- **Stage:** `labs`
- **Reading it:** `agendaFeature('sensitive_meetings')` in
  `static/index.html`; `meeting_store.sensitive_enabled(conn)` (which calls
  `features.effective_value`) on the server
- **API:** `PUT /api/meetings/{id}/sensitive {"sensitive": true|false}`
  (marks or unmarks the meeting and every recording `meeting_store.overlaps`
  links to it; marking is refused with 409 while the switch is off,
  unmarking always works). While on, meeting objects from
  `GET /api/meetings`, `GET /api/meetings/{id}` and
  `GET /api/meeting-reviews/pending` carry `sensitive: bool`; a meeting
  counts as sensitive when it, or a recording linked to it, is marked.
  While off, only sensitive meetings carry it (`sensitive: true`); for the
  others the key is absent, as before the feature.
- **MCP:** `start_meeting_review` on a sensitive meeting puts
  `SENSITIVE_REVIEW_RULES` before the workflow and replaces step 7 (the
  shareable summary page) with `SENSITIVE_STEP_7`
  (`agent-integration/mcp/agenda_mcp.py`). `get_meeting`, `list_meetings`
  and `start_meeting_review`'s meeting brief carry a `sensitive` string.
  `review_prompt` (the Mac app's "review this meeting" prompt) adds one
  sentence.
- **Files touched:** `features.py`, `meeting_store.py`, `main.py`,
  `static/index.html`, `agent-integration/mcp/agenda_mcp.py`,
  `agent-integration/docs/MCP.md`, `tests/test_sensitive_meetings.py`, this
  page
- **Data it stores:** `meetings.sensitive_at` (TEXT, NULL unless marked:
  when it was marked), added by `meeting_store.migrate` like the other
  `LATER_COLUMNS`. Meetings aren't part of iCloud sync, so the column
  stays on the Mac. Unmarking sets it back to NULL; turning the switch off
  leaves it, and its effect, alone.
- **Invariants:** a mark is a per-meeting decision (maintainer's call): the
  switch only offers marking, and turning it off never lifts a mark. With
  the switch off and no marks, meeting API responses, the pending review
  prompt and the MCP review workflow are byte-for-byte what they were; a
  marked meeting is still treated as sensitive everywhere and can still be
  unmarked. Marking never deletes or rewrites meeting content. No project
  defaults: a meeting is sensitive only when the user marks it.
- **Not covered (by design, for now):** the iPhone doesn't see the mark,
  and the mark can't block shared meetings, which happen on the phones
  before filing. Blocking would need a field in the iPhone-to-Mac meeting
  payload and a toggle on the phone before recording.
- **Off test:** `test_sensitive_meetings_off_unchanged` in
  `tests/test_sensitive_meetings.py`
- **Tutorial:** `web:sensitive-meetings`, a four-step Learn Agenda chapter
  (`static/tutorial/tutorial.json`) that **Show me** opens from the
  switch's row in Settings once it's on: open a meeting, mark it, the
  label, what it can't do. The toggle carries the class
  `meeting-sensitive-toggle` for it.
