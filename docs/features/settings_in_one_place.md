# Settings in one place

## What it does

The Mac app has had two Settings panels: this one on the board, and a
separate Settings window under **Agenda > Settings…** with the app's own
options. With this switch on, the board's Settings panel gets a **This Mac**
section with everything from that window:

- **Sync with iPhone and iPad** (with its current status), or "Not
  available in this build" when your copy of Agenda can't sync
- **Launch Agenda at login**
- **Check for Updates…**, **Reveal Backups in Finder**, **Reveal Agent
  Integration Pack…**, and **Report a Problem…**

An **About** line at the bottom shows the version and the local address.
**Agenda > Settings…** (⌘,) then brings the board forward and opens this
panel. The separate window stays, smaller, for when the board can't load:
it still offers updates, backups, and Report a Problem.

This only changes the Mac app. In a web browser the panel looks the same
as before.

## How to turn it on

Open **Settings** and switch on **Settings in one place** under **Labs**.
The choice belongs to this Mac's board, so every window on this Mac follows
it.

## Turning it off

Switch it off in the same place. The **This Mac** section disappears and
**Agenda > Settings…** opens the full Settings window again. Your sync and
launch-at-login choices are kept: they belong to the Mac app, not to this
switch.

## Agent appendix

- **Setting key:** `settings_in_one_place` (in `FEATURES`, `features.py`)
- **Kind and default:** `bool`, default `False`
- **Scope:** `board` (stored in the `feature_flags` table), so the Mac
  shell can read it from `GET /api/features` on the local server
- **Stage:** `labs`
- **Reading it:** `agendaFeature('settings_in_one_place')` in
  `static/index.html`; Swift reads it via
  `LocalServerController.refreshSettingsInOnePlace()` (loopback
  `GET /api/features`, parsed by `SettingsInOnePlaceSwitch`)
- **API:** `GET /api/features`, `PATCH /api/features {"settings_in_one_place": true}`
- **Bridge:** `window.webkit.messageHandlers.agendaSettings`
  (`NativeSettingsBridge`, a `WKScriptMessageHandlerWithReply`). Messages
  are `{action: "state" | "setSync" | "setLaunchAtLogin" | "checkForUpdates"
  | "revealBackups" | "revealAgentPack" | "reportProblem" | "openLoginItems",
  value?: bool}`; every reply is the full state. All logic stays in Swift
  (`MacSettingsHost`, shared with the native Settings window).
- **Files touched:** `features.py`, `static/index.html` (`#setting-this-mac`,
  `#setting-about`, `refreshThisMac`, `window.agendaOpenSettings`),
  `mac/Agenda/Sources/Agenda/NativeSettingsBridge.swift`, `AgendaApp.swift`
  (`SettingsCommand`, `SettingsView`), `WebView.swift`,
  `LocalServerController.swift`, `mac/Agenda/Tests/AgendaTests/NativeSettingsBridgeTests.swift`
- **Data it stores:** only the switch row in `feature_flags`. Sync and
  launch-at-login keep their existing `UserDefaults` keys.
- **Invariants:** with the switch off, the drawer shows no This Mac or About
  section, `window.agendaOpenSettings()` returns false, and ⌘, opens the
  full native Settings window as before. Without the bridge (any browser),
  the switch changes nothing visible.
- **Off test:** `test_settings_in_one_place_off_unchanged` in
  `tests/test_settings_in_one_place.py`
