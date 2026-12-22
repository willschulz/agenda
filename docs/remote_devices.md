# Use Agenda on your other devices

## What it does

Agenda keeps your board on your Mac, and normally only programs on that Mac
can reach it. **Settings › Other devices** lets a phone you choose, such as
Agenda for Android, reach your board from anywhere, privately, through
[Tailscale](https://tailscale.com): a free app that connects your own
devices to each other over an encrypted private network (your "tailnet").
Your Mac stays the only copy of your board; the phone reads it and sends its
changes back.

Nothing can reach your Mac from another device until you have done two
things there yourself: saved this Mac's Tailscale name, and paired a
device. Each paired device gets its own key, shown once as a QR code, and
you can remove any device at once. Removing the last one closes your Mac to
other devices again. A paired device can only read and change your
projects and todos the way the iPhone app does, and send meeting
recordings in. It can't open Settings, pair more devices or see anything
else on your Mac, including your other meetings and transcripts.

**Meetings from the phone.** Agenda for Android can record a meeting and
send the audio here. Your Mac files it in your meetings folder like an
iPhone recording, tagged to the project chosen on the phone, and
transcribes it on this Mac (Agenda checks for new ones every few minutes
while it's open). The audio isn't sent anywhere else. The phone keeps its
copy until the transcript is done, then deletes it unless you chose to keep
it there; this Mac keeps its copy like any other recording. A recording
arrives in pieces, so a dropped connection picks up where it left off;
pieces of one that never finished are deleted after 30 days.

The iPhone app doesn't need this: it reaches your Mac through your own
iCloud.

## How to set it up

1. Install Tailscale on your Mac and on your phone, and sign in to the same
   account on both.
2. Open **Settings**, find **Other devices** and click **Set up…**.
3. Agenda fills in your Mac's Tailscale name (it ends in `ts.net`) if it
   can find it. Otherwise copy it from the Tailscale app and type it in,
   then click **Save**.
4. Run the command Agenda shows in Terminal, once. It's
   `tailscale serve --bg http://127.0.0.1:8552`, which makes Agenda
   reachable from your own devices on your tailnet, and only from them.
   Never use `tailscale funnel`, which would put it on the internet.
5. Type a name for your phone and click **Add device**. Scan the QR code
   with Agenda on the phone, or copy the code and paste it there. The code
   is shown only once: if you close it before pairing, remove the device
   and add it again.

Your Mac has to be awake and Agenda open for the phone to reach it. While it
can't, the phone keeps your changes and sends them when it can.

## Shutting devices out

Click **Remove** next to a device: from that moment it can't reach your
board. When no paired device is left, Agenda answers only programs on this
Mac again, exactly as on a Mac that never set this up. To stop Tailscale
sharing Agenda as well, run `tailscale serve reset` in Terminal.

## Agent appendix

- **History:** a Labs switch (`remote_devices`) until the maintainer made it
  a Settings section for everyone. The key is in `features.RETIRED_KEYS`: a
  stored value is ignored, and a PATCH that sends it changes nothing. The
  switch's role as the explicit gate passed to the two steps below.
- **The gate:** `remote_devices.enabled(conn)` is true only when
  `remote_settings.tailscale_name` is set **and** at least one
  `remote_devices` row has `revoked_at IS NULL`. A fresh board has neither,
  so it accepts nothing remote; revoking the last device closes it again.
  Only Settings on this Mac can set the name or pair (those routes aren't
  in `REMOTE_ROUTES`, and `request_refusal` keeps other sites out).
- **The guard:** `_refuse_other_sites` in `main.py` runs the unchanged
  `request_refusal` for every local request. A request is handed to
  `remote_devices.remote_refusal` only when the gate is open and either its
  Host isn't local or (with a local Host) it carries a reverse-proxy header
  (`X-Forwarded-For`, `X-Forwarded-Host`, `Tailscale-User-*`). It is
  accepted only if: the peer is loopback (`request.client.host`); the Host
  equals the configured ts.net name; there's no `Origin`; `Authorization:
  Bearer <token>` matches an unrevoked device (SHA-256 of the token,
  `hmac.compare_digest` against every stored hash); and `(method, path)` is
  in `remote_devices.REMOTE_ROUTES`. Otherwise 403 with a plain `detail`.
  More than 20 wrong tokens a minute: further wrong ones get 429 after a
  one-second delay (valid tokens are never delayed). An accepted request
  updates `last_seen_at` (at most every 30 s) and carries
  `scope["agenda_remote_device"]` = `{id, name}`.
- **Remote allowlist v1:** `GET /api/remote/hello`, `GET
  /api/sync/canonical-v2`, `GET /api/sync/board-order`, `POST
  /api/sync/mutations`, `GET /api/sync/results`, `GET /api/sync/conflicts`.
  Feedback: `POST /api/remote/feedback` (a tester's note and screenshot from
  Agenda for Android, `android_feedback.py`: JSON `{id, note, screen,
  app_version, device_model, android_version, created_at,
  screenshot_base64}`, capped at 6 MB (413 past it, refused before reading),
  403 unless from a paired device, the same id kept once, 507 past 500
  items). The local, read-only `GET /api/feedback` → `{folder, items:[…]}`
  newest first, `GET /api/feedback/{id}` and `GET
  /api/feedback/{id}/screenshot` are never on the remote allowlist;
  `scripts/android-feedback.sh list|show <id>` reads the same folder without
  the server.
  Meetings (`remote_meetings.py`): `POST /api/remote/meetings/upload`,
  `PUT /api/remote/meetings/audio`, `POST /api/remote/meetings/finish`,
  `GET /api/remote/meetings/status`, `POST /api/remote/meetings/details`.
- **Meeting routes** (404 while the gate is closed; JSON bodies need
  `Content-Type: application/json` and are capped at 256 KB; ids are the
  phone's UUIDs):
  - `upload {meeting_id, size, sha256, content_type, resend?}` declares a
    recording. Types: `audio/aac` (ADTS), `audio/mp4`/`audio/x-m4a`,
    `audio/wav` (else 415); at most 1 GiB (413); 507 if the disk lacks
    room. Answers the meeting's `state`: `uploading` with `received`,
    `filed`, `transcribed`, or `removed` (trashed or shredded on the Mac;
    `resend: true` sends it again). A changed size or hash restarts it.
  - `PUT audio?meeting_id=…&offset=…` with `application/octet-stream`, at
    most 8 MB a chunk, appends at `offset`; a wrong offset is 409 with the
    `received` count to resume from; one writer per meeting (409 while
    another is sending).
  - `finish {meeting_id, details…}` checks size, SHA-256 and the audio's
    magic bytes (a mismatch discards the upload: 409, `received: 0`), then
    makes a folder with `meeting_drop.create_folder`, moves the audio to
    `audio.aac` (or `.m4a`/`.wav`), writes `android.json` (the phone's
    details, pauses and hash), adds a `meetings` row with `source =
    'android'`, `external_id` = the phone's id and `notes_text` = one line
    per pause, tags the project (`source = 'phone'`), and sets sensitive.
    Repeating it returns the same meeting.
  - `status?ids=a,b` (≤ 200) → `{meetings: {id: state…}}`.
  - `details {meeting_id, title, attendees, expected_speakers,
    project_stable_id, sensitive}` updates a filed meeting (and `android.json`).
  - Staged uploads live in `<data dir>/remote-uploads/` (`<id>.part`,
    `<id>.json`; `AGENDA_REMOTE_UPLOADS_DIR` overrides); ones idle for 30
    days are swept at startup.
  - Transcription: `meeting_store.pending_transcriptions` lists `android`
    meetings with audio and no transcript (as for dropped files), with
    `expected_speakers` from `android.json` and the phone's id as
    `recording_id`; `MeetingCombineQueue.swift` runs the meeting helper on
    them and `PUT`s `/api/meeting-transcriptions/{id}`.
- **API (local only):**
  - `GET /api/remote/hello` → `{"ok":true,"mac":…,"agenda_version":…,
    "sync_schema":2,"device":<name or null locally>}`; 404 while the gate
    is closed.
  - `GET /api/remote` → `{enabled, tailscale_name, detected:{cli,name,error},
    serve_command, devices:[{id,name,created_at,last_seen_at}]}`, where
    `enabled` is the gate. Detection runs `tailscale status --json` unless
    `?detect=false` (read only; the CLI on PATH, or inside
    `/Applications/Tailscale.app` for the Mac App Store app; the environment
    variable `AGENDA_TAILSCALE_CLI` names another path, or `none` to never
    ask, which tests and the tutorial walkthrough use) and never changes
    Tailscale settings. Settings asks with `detect=false` until the user
    presses **Set up…**.
  - `PUT /api/remote/config {"tailscale_name": …}` (must end in `ts.net`;
    a pasted URL is trimmed to the name).
  - `POST /api/remote/devices {"name": …}` → `{device, pairing, qr_text,
    code}` with `Cache-Control: no-store`; 400 without a configured name.
    `pairing` is `{"v":1,"url":"https://<name>","token":
    <32 random bytes, base64url, no padding>,"mac":<Computer Name>}`;
    `qr_text` is that JSON; `code` is the same JSON base64url-encoded
    without padding. The token is never returned again.
  - `DELETE /api/remote/devices/{id}` revokes (sets `revoked_at`).
- **Files:** `remote_devices.py`, `remote_meetings.py`, `meeting_store.py`,
  `mac/Agenda/Sources/Agenda/MeetingCombineQueue.swift`, `main.py`, `db.py`,
  `mac/Agenda/scripts/assemble-app.sh`, `static/index.html` (the Other
  devices group in Settings), `static/remote_devices.js`,
  `static/vendor/qrcode-generator.js` (MIT, Kazuhiko Arase, 1.4.4,
  unmodified; listed in `THIRD_PARTY_NOTICES.md`), `tests/test_remote_devices.py`,
  `android_feedback.py`, `scripts/android-feedback.sh`, `tests/test_android_feedback.py`.
- **Data it stores:** tables `remote_devices` (id, name, token_hash,
  created_at, last_seen_at, revoked_at) and `remote_settings` (key, value;
  `tailscale_name`), added by `db._migrate_add_remote_devices`. Neither is
  part of iCloud sync. Revoking keeps the row. Feedback from paired phones
  is kept as files in `feedback/` next to the board's database
  (`AGENDA_FEEDBACK_DIR` overrides), one folder per item (`feedback.json`,
  `screenshot.png`); never synced or sent anywhere.
- **Invariants:** while the gate is closed, every request is decided by
  `request_refusal` exactly as before (same status, same message) and
  `remote_refusal` never runs; local requests are unaffected either way,
  except that while open, a local-Host request carrying a proxy header is
  treated as remote. No route outside `REMOTE_ROUTES` is ever reachable
  through the proxy. Tokens are stored only as hashes and never logged
  (refusals log method, path and status).
- **Tests:** `tests/test_remote_devices.py`: `ClosedTests` (a fresh board
  refuses everything remote; the retired switch's value opens nothing; a
  name without a device, or a device without a name, stays closed;
  revoking the last device closes it), `RemoteRequestTests` (every
  refusal), `PairingTests`; `tests/test_remote_meetings.py` (the meeting
  routes, on a real server).
- **Tutorial:** `web:settings.other-devices`, a step in the main "Make it
  yours" chapter. It shows the section without pairing anything, so
  playing the tour never opens remote access.
