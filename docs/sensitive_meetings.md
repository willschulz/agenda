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
- A mark made on the Mac stays on the Mac: your iPhone doesn't see it.
  You can also mark a meeting on the iPhone (below); that mark comes to the
  Mac with the recording.
- **Shared meetings** (the iPhone Labs feature for recording with someone
  else in the room) happen on the phones while you record, before the Mac
  knows about the meeting, so a mark made on the Mac can't stop a meeting
  from being shared. If a meeting is sensitive, don't invite anyone to
  share it, or mark it on the iPhone before you do (below). Marking it
  later doesn't take back a transcript the other person already has.

## How to turn it on

Open **Settings** and switch on **Sensitive meetings** under **Labs**. The
choice applies to your board on this Mac. Then open a meeting (the
Meetings button on the board, or a project's meetings) and click **Mark
sensitive** next to its date. Click **Unmark sensitive** to undo it.

## On your iPhone

The iPhone has its own switch: **Meetings › Settings (gear) › Labs ›
Sensitive meetings**. Each iPhone chooses for itself, and it doesn't need
the Mac's switch to be on. With it on, a **Sensitive** switch joins the
meeting's details:

- **before you record**, under Title, Project and Participants on the
  Meetings screen;
- **while recording**, in the details you open from the recording screen;
- **afterwards**, on the meeting itself, whether or not it has gone to
  your Mac yet.

A marked meeting shows a small grey **Sensitive** label in the list. The
mark goes to your Mac with the transcript, and your Mac treats it exactly
as if you had marked the meeting there, **even if the Mac's own switch is
off**: a mark is your decision about that meeting, and on the Mac a mark
always holds whatever the switch says. Marking a meeting that's already on
your Mac sends it again with the mark; unmarking it on the iPhone unmarks
it on the Mac the next time it's sent.

Each side only changes what it changed itself. If you unmark a meeting on
the Mac, sending it again from the iPhone (after renaming it, say) doesn't
mark it again, and unmarking on the iPhone only lifts a mark the iPhone
made. The iPhone doesn't see marks made or removed on the Mac.

**Shared meetings.** It's one mark. A meeting you marked sensitive is
shared as **Sensitive** when you invite people in the room (the invite's
Sensitive switch is on and stays on), and if you're joining someone
else's meeting, your request asks for Sensitive. A shared meeting that is
Sensitive shows as sensitive, and that can't be undone, as before.
Recordings other people shared into your meeting follow your mark.
Marking your own meeting after the others have joined marks it on your
Mac only; it doesn't change what the others get.

Turning the iPhone's switch off hides the Sensitive switch for new
meetings. Meetings you marked stay marked, keep their label and their
Sensitive switch (so you can unmark them), and still go to your Mac
marked.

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
- **Files touched:** `features.py`, `meeting_store.py`, `main.py`, `meetings.py`,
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
- **iPhone:** its own Labs switch, `UserDefaults` key
  `agenda.labs.sensitiveMeetings` (`SensitiveMeetingsLab` in
  `ios/Sources/Meetings/SensitiveMeetings.swift`), device scope, default
  off; not in `FEATURES` (board switches don't reach the iPhone), and not
  synced with the Mac's. The mark is `StoredMeeting.sensitive` (`Bool?`:
  nil never marked, true marked, false unmarked after marking), copied into
  `MeetingTranscript.sensitive` by `MeetingLibrary.edit` and `assemble`.
  `StoredMeeting.isSensitive` is true for that mark or a shared meeting's
  `sharedSensitivity == "sensitive"` (one notion); the latter locks the
  row. Controls: `MeetingSensitiveToggle` in `MeetingDraftFields` (New
  meeting, recording details) and `MeetingDetailView`'s header;
  `MeetingSensitiveLabel` in `MeetingRow`. The shared host sheet starts
  Sensitive (locked on) for a marked meeting; the join sheet's "Ask for a
  Sensitive meeting" starts on when the draft is marked;
  `followSharedRecordings` and `addSharedRecording` copy the mark onto
  received recordings. `assemble` now also keeps `sharedSensitivity`
  across relabelling and redoing speakers.
- **Payload:** `transcript.sensitive` (optional bool) in the iCloud meeting
  payload (`MeetingCloudRecord.Payload`), absent unless the meeting was
  ever marked on the device. The Mac's inbox passes the transcript through
  as a dictionary, and `POST /api/meetings/import` takes
  `transcript: dict[str, Any]`, so Macs from 0.11.0 accept it (and
  ignore it); a new Mac files payloads without it as before.
  `meetings.device_sensitive` reads it (booleans only);
  `meetings.sensitive_change(previous, current)` compares it with what
  this Mac last applied (`filing.sensitive` in the meeting's
  `meeting.json`, written by `file_meeting` and returned as
  `previous_sensitive`, popped before the response): marks when it turns
  true, unmarks when it turns from true to false, otherwise leaves the
  Mac's mark alone. A copy filed by an older Mac has no
  `filing.sensitive`, so the mark applies when the meeting is next sent. Applied with `meeting_store.set_sensitive` regardless
  of the Mac's switch (marks hold whatever the switch says), before the
  shared-meeting mark. `backfill_meetings` marks a `meeting.json` with
  `sensitive: true`.
- **Not covered (by design, for now):** the iPhone doesn't see marks made
  or lifted on the Mac (meetings don't sync back); marking a shared meeting
  after people joined doesn't raise its sensitivity for them (the roster's
  sensitivity is the host's and joiners' choice when joining); the mark
  can't stop someone in a shared meeting ignoring it.
- **Off test:** `test_sensitive_meetings_off_unchanged` in
  `tests/test_sensitive_meetings.py`
- **Tutorial:** `web:sensitive-meetings`, a four-step Learn Agenda chapter
  (`static/tutorial/tutorial.json`) that **Show me** opens from the
  switch's row in Settings once it's on: open a meeting, mark it, the
  label, what it can't do. The toggle carries the class
  `meeting-sensitive-toggle` for it.
- **iPhone tutorial:** `ios:sensitive-meetings`, a Labs chapter
  (`"labs": "agenda.labs.sensitiveMeetings"` in
  `ios/Sources/Tutorial/tutorial-chapters.json`) that **Show me** under the
  iPhone switch starts: open Meetings, turn on Sensitive on the New meeting
  screen (anchor `meetings.sensitive`, event `meetingMarkedSensitive`),
  what happens on the Mac, close. Played by `testSensitiveMeetingsChapter`
  in `ios/UITests/TutorialWalkthroughUITests.swift`.
- **iPhone tests:** `ios/Tests/SensitiveMeetingsTests.swift`
  (`test_sensitive_meetings_off_unchanged`: off by default, no key in the
  payload, old stored meetings decode), `ios/UITests/SensitiveMeetingsUITests.swift`;
  Mac side of the payload in `tests/test_sensitive_meetings_iphone.py`.
