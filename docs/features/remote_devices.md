# Use Agenda on your other devices

## What it does

Agenda keeps your board on your Mac, and normally only programs on that Mac
can reach it. This switch lets a phone you choose, such as Agenda for
Android, reach your board from anywhere, privately, through
[Tailscale](https://tailscale.com): a free app that connects your own
devices to each other over an encrypted private network (your "tailnet").
Your Mac stays the only copy of your board; the phone reads it and sends its
changes back.

Nothing is reachable until you pair a device. Each paired device gets its
own key, shown once as a QR code, and you can remove any device at once.
A paired device can only read and change your projects and todos the way
the iPhone app does. It can't open Settings, change switches, pair more
devices or see anything else on your Mac.

The iPhone app doesn't need this: it reaches your Mac through your own
iCloud.

## How to turn it on

1. Install Tailscale on your Mac and on your phone, and sign in to the same
   account on both.
2. Open **Settings › Labs** and switch on **Use Agenda on your other
   devices**. The choice applies to the board on this Mac.
3. Below the switch, Agenda fills in your Mac's Tailscale name (it ends in
   `ts.net`) if it can find it. Otherwise copy it from the Tailscale app
   and type it in, then click **Save**.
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

## Turning it off

Switch it off in the same place. From that moment no device can reach your
board, and Agenda answers only programs on this Mac again, exactly as
before. Your paired devices are remembered, so switching it back on lets
them in again. To shut a device out for good, click **Remove** next to it
(that works while the switch is off, too). To stop Tailscale sharing
Agenda, run `tailscale serve reset` in Terminal.

## Agent appendix

- **Setting key:** `remote_devices` (in `FEATURES`, `features.py`)
- **Kind and default:** `bool`, default `False`
- **Scope:** `board` (stored in the `feature_flags` table)
- **Stage:** `labs`
- **Reading it:** `agendaFeature('remote_devices')` in `static/index.html`;
  `remote_devices.enabled(conn)` (which calls `features.effective_value`) on
  the server
- **The guard:** `_refuse_other_sites` in `main.py` runs the unchanged
  `request_refusal` for every local request. A request is handed to
  `remote_devices.remote_refusal` only when the switch is on and either its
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
  /api/sync/mutations`, `GET /api/sync/results`, `GET /api/sync/conflicts`,
  `POST /api/remote/feedback` (a tester's note and screenshot from Agenda
  for Android, `android_feedback.py`: JSON `{id, note, screen, app_version,
  device_model, android_version, created_at, screenshot_base64}`, capped at
  6 MB (413 past it, refused before reading), 403 unless from a paired
  device, the same id kept once, 507 past 500 items).
- **API (local only):**
  - `GET /api/remote/hello` → `{"ok":true,"mac":…,"agenda_version":…,
    "sync_schema":2,"device":<name or null locally>}`; 404 while off.
  - `GET /api/remote` → `{"enabled":false}` while off; while on
    `{enabled, tailscale_name, detected:{cli,name,error}, serve_command,
    devices:[{id,name,created_at,last_seen_at}]}`. Detection runs
    `tailscale status --json` (read only; the CLI on PATH, or inside
    `/Applications/Tailscale.app` for the Mac App Store app; the environment
    variable `AGENDA_TAILSCALE_CLI` names another path, or `none` to never
    ask, which tests and the tutorial walkthrough use) and never changes
    Tailscale settings.
  - `PUT /api/remote/config {"tailscale_name": …}` (must end in `ts.net`;
    a pasted URL is trimmed to the name); 409 while off.
  - `POST /api/remote/devices {"name": …}` → `{device, pairing, qr_text,
    code}` with `Cache-Control: no-store`; 409 while off, 400 without a
    configured name. `pairing` is `{"v":1,"url":"https://<name>","token":
    <32 random bytes, base64url, no padding>,"mac":<Computer Name>}`;
    `qr_text` is that JSON; `code` is the same JSON base64url-encoded
    without padding. The token is never returned again.
  - `DELETE /api/remote/devices/{id}` revokes (sets `revoked_at`); works
    while off.
  - `GET /api/feedback` → `{folder, items:[…]}` newest first;
    `GET /api/feedback/{id}`; `GET /api/feedback/{id}/screenshot`. Read
    only, never on the remote allowlist. `scripts/android-feedback.sh
    list|show <id>` reads the same folder without the server.
- **Files touched:** `remote_devices.py`, `main.py`, `db.py`, `features.py`,
  `mac/Agenda/scripts/assemble-app.sh`, `static/index.html`,
  `static/remote_devices.js`, `static/vendor/qrcode-generator.js` (MIT,
  Kazuhiko Arase, 1.4.4, unmodified; listed in `THIRD_PARTY_NOTICES.md`),
  `static/tutorial/tutorial.json`, `tests/browser/tutorial_walkthrough.mjs`,
  `tests/test_remote_devices.py`, `android_feedback.py`,
  `scripts/android-feedback.sh`, `tests/test_android_feedback.py`, this page
- **Data it stores:** tables `remote_devices` (id, name, token_hash,
  created_at, last_seen_at, revoked_at) and `remote_settings` (key, value;
  `tailscale_name`), added by `db._migrate_add_remote_devices`. Neither is
  part of iCloud sync. Feedback from paired phones is kept as files in
  `feedback/` next to the board's database (`AGENDA_FEEDBACK_DIR` overrides),
  one folder per item (`feedback.json`, `screenshot.png`); never synced or
  sent anywhere. Turning the switch off leaves both alone; revoking
  keeps the row.
- **Invariants:** with the switch off, every request is decided by
  `request_refusal` exactly as before (same status, same message) and the
  database isn't read for it; local requests are unaffected whether it's on
  or off, except that while on, a local-Host request carrying a proxy
  header is treated as remote. No route outside `REMOTE_ROUTES` is ever
  reachable through the proxy. Tokens are stored only as hashes and never
  logged (refusals log method, path and status).
- **Off test:** `test_remote_devices_off_unchanged` in
  `tests/test_remote_devices.py`
- **Tutorial:** `web:remote-devices`, a four-step Learn Agenda chapter
  (`static/tutorial/tutorial.json`) that **Show me** opens from the switch's
  row in Labs once it's on: the setup steps, this Mac's name, adding a
  device and its QR code, removing it.
