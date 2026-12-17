# Agenda for macOS

Native macOS SwiftUI/SwiftPM app for Agenda: a `WKWebView` plus a supervised
local server. The app bundles relocatable CPython 3.13, Agenda's FastAPI
server and frontend, and all Python dependencies. It does not depend on
Homebrew, Anaconda, or a host Python installation.

Installs as `~/Applications/Agenda.app`, bundle ID `com.willschulz.Agenda`.

## Standalone by design

The embedded server owns `~/Library/Application Support/Agenda/agenda.db`,
which is the authoritative database. A fresh install seeds a generic starter
board via `seed.py`. No tailnet, account, or network service is required.

There is no remote or replica mode, so there is exactly one data path and no
ambiguity about which copy is authoritative. Optional iCloud sync (signed
builds only) replicates through CloudKit without changing that: the local
database stays authoritative.

Settings live in one place: the board's Settings panel. **Agenda → Settings…**
(⌘,) brings the board forward and opens it. Inside the Mac app the panel has
a **This Mac** section with the app's own controls, which the page reaches
through the `agendaSettings` script message handler
(`NativeSettingsBridge.swift`; the real work stays in Swift). A browser has no
such handler, so the section never shows there. A small native window with
Check for Updates, Reveal Backups, and Report a Problem opens instead only
when the board can't load. This Mac holds:

- **Sync with iPhone and iPad** — off unless you turn it on. When on, Agenda
  keeps a copy of your board and meeting recordings in your own private
  iCloud, so Agenda for iPhone can show and edit it; your Mac stays the master
  copy. It works only in the official app (builds with the iCloud
  entitlement; others say "Not available in this build"), takes effect right away, and turning it off just stops
  syncing: nothing is deleted, here or in iCloud. A Mac that already synced
  with an earlier version starts with it on, so an update doesn't cut its
  iPhone off. The choice is stored in the app's preferences
  (`AgendaSyncWithiPhone`; see `CloudSyncPreference.swift`).

- **On-device intelligence** — on macOS 26+, Agenda uses Apple’s on-device
  Foundation Models framework for concise todo titles and Pulse insights when
  Apple Intelligence is available. Deterministic fallbacks work without a
  model. Pulse keeps actionable Plan today/Stale work guidance separate from
  read-only accomplishment summaries, which appear when hovering past header
  dots. Agenda stores no model-provider credential and makes no third-party
  model calls.
- **Launch Agenda at login** — implemented with `SMAppService.mainApp`, so the
  local agent API is normally available without a manual launch.

## Agent integration pack

Release builds include the privacy-safe Cursor and Claude Code pack at
`Agenda.app/Contents/Resources/agent-integration/`. Use **Agenda → Settings →
Reveal Agent Integration Pack…** to open it, then follow `docs/CURSOR.md` or
`docs/CLAUDE_CODE.md`.

The same files are attached to each public release as
`Agenda-agent-integration-<version>.zip`. The canonical source is
`agent-integration/`; `scripts/assemble-app.sh` and
`scripts/publish-release.sh` both run its privacy/parity verifier before
bundling or publishing.

## Build + install

```bash
cd mac/Agenda
./scripts/vendor-python.sh # first run; pinned + checksum-verified
./install.sh             # swift build -c release, assemble, ad-hoc sign, launch
./install.sh --no-build  # re-bundle the existing binary without recompiling
```

`install.sh` replaces `~/Applications/Agenda.app` and uses the real database.
It refuses to replace a signed (release or sync) build unless you add
`--replace-signed`, because the ad-hoc result has no iCloud sync and no
automatic updates. To try changes beside the installed app, use the sandbox
below or `scripts/dev.sh` from the repo root.

## Try the first-run experience safely

```bash
cd mac/Agenda
./scripts/try-first-run.sh            # build "Agenda Sandbox", wipe its data, launch
./scripts/try-first-run.sh --keep     # relaunch without wiping the sandbox data
./scripts/try-first-run.sh --clean    # quit the sandbox and delete its data
```

This builds a separate **Agenda Sandbox** app (into `dist/sandbox/`, never
`~/Applications`) and launches it with a brand-new data folder, so you see
exactly what a new user sees: the starter board and the Learn Agenda setup. It runs
alongside your normal Agenda. It has its own bundle ID, data folder
(`~/Library/Application Support/Agenda Sandbox`), and port (8562), and it is
ad-hoc signed with no entitlements. It can't sync to iCloud, check for
updates, or register at login, and `AgendaRuntime.swift` refuses those in
code too.

## Quick iteration without bundling

```bash
cd mac/Agenda
swift run Agenda
```

Or open in Xcode: `open Package.swift`.

## Verify

```bash
pgrep -lx Agenda
curl -sS -o /dev/null -w 'HTTP %{http_code}\n' http://127.0.0.1:8552/api/projects
```

The app loads `http://127.0.0.1:8552/`. The local child PID is recorded at
`~/Library/Application Support/Agenda/server.pid`; a new launch reaps a child
left by a prior crash.

### SSE live-refresh

With the app open and idle, `PATCH` a harmless field on a scratch todo from
a shell, then confirm the app's UI updates without a manual reload (Agenda's
`EventSource('/api/events')` mechanism in `static/index.html`).

### Clipboard

Click a todo's hover Task number (`#id` →
`navigator.clipboard.writeText`) and confirm `pbpaste` reflects the copied
`Task #<id> "title"` text.

A `WKScriptMessageHandler` bridge (`WebView.swift`, `ClipboardBridge`) is
already built in: an injected `WKUserScript` patches
`navigator.clipboard.writeText` to try the native WebKit API first and,
only on rejection, fall back to `window.webkit.messageHandlers.agendaClipboard`
→ `NSPasteboard.general.setString`. `static/index.html` is untouched —
the patch happens entirely at the WebView layer.

This was added proactively rather than reactively: automated UI-click
testing (`osascript`/System Events) requires Accessibility permission for
the calling process, which this environment doesn't have granted
(`osascript is not allowed assistive access (-1719)`), so the real
click-driven clipboard path couldn't be automated end-to-end. Manual
verification is still recommended — click a Task number in the running app
and confirm `pbpaste` picks it up. If it works, the bridge is a no-op
(native path always wins); if native ever fails, the bridge silently covers it.

### External links

Clicking an `http(s)` link in a note (or anywhere else in the WKWebView) opens
Google Chrome instead of navigating the Agenda window. Agenda has no back
button, so an in-app load of GitHub/docs would trap the session. Same-origin
requests to the local server stay in-app. `mailto:` and other schemes use the
system default handler. If Chrome is missing, http(s) falls back to the
default browser.

## Structure

```
Agenda/
  Package.swift                      -- executableTarget, macOS(.v13), Swift 5 mode, Sparkle
  Sources/Agenda/
    AgendaApp.swift                   -- app lifecycle, single-instance guard, Settings scene
    LocalServerController.swift       -- starts/stops/restarts the embedded server
    PythonSupervisor.swift            -- embedded uvicorn lifecycle, first-run seed, health, PID reaping
    LegacyCredentialCleaner.swift     -- one-time removal of the retired provider key
    LoginItemController.swift         -- SMAppService.mainApp launch-at-login toggle
    ContentView.swift                 -- WebView plus failure/recovery UI
    WebView.swift                     -- NSViewRepresentable wrapping WKWebView; persistent WKWebsiteDataStore; clipboard bridge; external links open in Chrome
    Info.plist                        -- CFBundleIdentifier com.willschulz.Agenda
    AppIcon.icns                      -- generated from static/icons/icon-512.png via sips + iconutil
  Sources/AgendaLocalAI/              -- title contract + Foundation Models adapter
  Sources/AgendaAIHelper/             -- one-shot JSON stdin/stdout bridge for Python
  Tests/AgendaLocalAITests/           -- title contract and availability tests
  install.sh                          -- build -> assemble + ad-hoc codesign + verify in ~/Applications/.agenda-install -> rename into place -> launch
  scripts/assemble-app.sh             -- copies server, frameworks, and agent pack into the app bundle
  scripts/vendor-python.sh            -- pinned relocatable runtime + dependencies
  vendor/python/                      -- generated, gitignored
```

## History: the AgendaMac name

Early builds were called **AgendaMac**, with bundle ID
`com.willschulz.AgendaMac`. `install.sh` removes a leftover
`~/Applications/AgendaMac.app` on install, since both bundles would otherwise
contend for port 8552. The bundle ID changed along with the name, so
`UserDefaults` started fresh under `com.willschulz.Agenda`. The database was
unaffected because its path was never keyed to the bundle ID.

## Uninstall

```bash
pkill -x Agenda 2>/dev/null || true
rm -rf ~/Applications/Agenda.app
rm -rf ~/Library/Application\ Support/Agenda/agenda.db
```

The last command deletes local Agenda data; omit it when reinstalling.

## Distribution status

The bundle is self-contained and clean-room tested. `install.sh` ad-hoc signs
it for this Mac; `scripts/package-release.sh` produces the signed, notarized,
stapled DMG for distribution. See [RELEASE.md](RELEASE.md). The current
runtime build is arm64-only.
