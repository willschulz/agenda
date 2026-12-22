# Open a site's links in its own app

## What it does

Links in briefs and notes open in your browser. If a site you use also has
its own Mac app, Agenda can open that site's links there instead, so they
don't pile up as browser tabs. The link itself doesn't change: it's still an
ordinary web address that works in any browser and on your phone.

## How to set it up

In Agenda for Mac, open **Settings** and find **Open links in** under **This
Mac**. Click **Use an app for a site…**, type or paste the site's address,
click **Choose App…** and pick the app. From then on, a link to that site,
the buttons at the top of a todo's window included, opens in the app.
Pointing at such a link says where it will open.

An address covers everything below it. `https://example.com` means the whole
site; `https://example.com/docs` only what's under `/docs`. If two addresses
fit, the longer one counts.

Choose an app that can open web links itself. If the app is gone, or refuses
the link, it opens in your browser as before.

## Turning it off

Click **Remove** next to the site. Until you add a site, nothing is different.

The choice belongs to this Mac. It isn't part of your board and doesn't sync.
In a browser, and on the iPhone, links open as they always have.

## Agent appendix

- **No switch:** a maintainer feature; an empty list, the default, is today's
  behavior.
- **Where it's kept:** the Mac app's preferences, key `AgendaLinkApps`, an
  array of `{address, app}` (the app's full path). To set it up from a
  terminal when the user asks:
  `defaults write com.willschulz.Agenda AgendaLinkApps -array-add '{address = "https://example.com/"; app = "/Applications/Example.app";}'`.
  Links follow it at once; the tooltips after the board reloads.
- **How a link travels:** the page opens it as before; the Mac app catches
  every link that leaves the board (`AgendaLinkPolicy.open`) and hands the
  unchanged address to the chosen app. The app must accept opened URLs
  (`application(_:open:)`); it needn't register as a web browser.
- **Shift and other keys** aren't interpreted. The receiving app may read them.
- **Invariants:** the page can only name a site. Which app is chosen in a
  native Open panel, so nothing in a note or on the page can point links at a
  program. Only `http` and `https` links are matched, by exact scheme, host
  and port. Agenda makes no request for any of this.
- **Files touched:** `mac/Agenda/Sources/Agenda/LinkApps.swift`,
  `WebView.swift`, `NativeSettingsBridge.swift`, `static/index.html`,
  `static/tutorial/tutorial.json`, `tests/browser/link_apps.mjs`,
  `tests/browser/tutorial_walkthrough.mjs`,
  `mac/Agenda/Tests/AgendaTests/LinkAppsTests.swift`,
  `NativeSettingsBridgeTests.swift`, `README.md`, this page
- **Tests:** `LinkAppsTests.swift`, `NativeSettingsBridgeTests.swift` and
  `tests/browser/link_apps.mjs` (Chrome with a stand-in for the Mac app; not
  run in CI)
- **Tutorial:** `web:settings.link-apps`, shown in the Mac app only
