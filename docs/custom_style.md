# Custom style

## What it does

Agenda has two looks, Classic and Alternate. Start from either one, then
make it your own: **Custom style** changes anything else about how your
board looks, such as colours, fonts, text sizes, corners and spacing. A
style is a short piece of CSS, the language web pages use for their looks.

You don't have to write it yourself. If you use an AI agent with Agenda's
agent tools (MCP), ask it, for example: *"make my Agenda board calmer, with
smaller titles"* or *"give flagged todos a bold orange"*. The agent reads
your current style, changes what you asked for, and the board updates
straight away. You can also edit the style yourself in **Settings ›
Appearance**, under Classic and Alternate: change the text and press
**Apply**.

Every change can be taken back:

- **Undo** (in Settings, or ask your agent to "undo that") goes back to the
  style before the last change. Agenda keeps the last 50 versions.
- **Revert** throws away edits in the box you haven't applied yet.
- **Clear** removes the custom style (and **Undo** brings it back). With no
  custom style, the board looks exactly like plain Classic or Alternate.
- If a style ever makes Settings hard to reach, press **Esc three times**
  quickly. The style is paused until it changes or you press **Apply**. In a
  web browser, adding `?safe` to the end of the address does the same for
  one visit.

A style can't make your board contact the internet: anything that would
load something from another server (a web font, a picture from a website)
is removed before it's saved, and Agenda tells you (or your agent) what was
removed. Use fonts already on your Mac.

The style is part of this board, so every window on this Mac shows it, in
light and dark mode, on top of whichever look (Classic or Alternate) each
window uses.

## Agent appendix

- **History:** a Labs switch (`custom_style`) until the maintainer made it
  part of Settings › Appearance for everyone. The key is in
  `features.RETIRED_KEYS`: a stored value is ignored, and a PATCH that sends
  it changes nothing. It's the general-purpose successor to the
  Classic/Alternate choice, which stays as it was (per device).
- **API:** `GET /api/style` (`?reference=true` adds the styling API below),
  `PUT /api/style {css, summary, source: "app"|"agent", dry_run}` (returns
  the cleaned CSS and `dropped: [{removed, why}]`; 400 for CSS too malformed
  to check or over 20000 characters), `GET /api/style/history?limit=`,
  `POST /api/style/revert {version?}` (default: the version before the
  current one; saved as a new version, so reverts can be undone). Responses
  still carry `enabled: true` for older MCP servers.
- **MCP tools:** `get_style`, `set_style`, `style_history`, `revert_style`
  (`agent-integration/docs/MCP.md`).
- **Files:** `custom_style.py` (sanitizer, storage, token and hook lists),
  `db.py` (calls `custom_style.migrate`), `main.py` (`/api/style*`),
  `static/custom_style.js` (applies the style, browser-side check, safe
  mode, cache), `static/index.html` (script tag, the Appearance section and
  `renderCustomStyle()`, four token fallbacks), `static/alternate.css`
  (three token fallbacks), `mac/Agenda/scripts/assemble-app.sh` (bundles
  `custom_style.py`), `agent-integration/` (MCP tools, docs, rules).
- **Data it stores:** table `custom_style_versions` (`id`, `css`, `summary`,
  `source`, `dropped`, `created_at`), added by `custom_style.migrate`; the
  newest row is the current style, the newest 50 are kept. In
  the browser, `localStorage["agenda.customStyle"]` caches the last applied
  style so it shows without a flash on load (only while there is one), and
  `sessionStorage["agenda.customStyle.safe"]` holds Esc ×3 safe mode (the
  version it paused). Not synced to the iPhone, which has its own native UI.
- **How it applies:** `<style id="custom-style">`, last in `<head>`, plus
  `data-custom-style` and `data-scheme="light|dark"` (the scheme in use) on
  `<html>`, all three only while a non-empty style is on the page. Every
  live reload (the board's server-sent events, which every write triggers)
  refetches `/api/style`, so an agent's change shows within a second
  without a reload. While the box holds unapplied edits, a new version is
  applied to the page but not written over the edits; the status line says
  so.
- **Keeping it local:** CSS can't run code, but `@import`, `url()`,
  `image-set()`, `@font-face src` and similar can make the page fetch from
  the internet. Two independent checks: `custom_style.sanitize` (server,
  before storing) scans the CSS strictly (an unterminated string or comment,
  or unbalanced brackets, is refused rather than repaired), drops every
  declaration, rule, at-rule or comment that could fetch (any `url(` but a
  `data:` URL, `image(`, `image-set(`, `src(`, `cross-fade(`, `element(`,
  `//`, a backslash escape, `@import`, `@namespace`, at-rules outside
  @-webkit-keyframes, @container, @font-face, @keyframes, @layer, @media, @property, @scope, @starting-style, @supports), then re-checks the
  whole result. `static/custom_style.js` then parses the stored text with
  the browser's own parser in an inert document, strips the same patterns,
  and requires a second parse to come back unchanged before anything
  reaches the page. A Content-Security-Policy would be a stronger backstop
  but would cover the whole app, so it's left for a separate decision.
- **Invariants:** with no style (never written, or cleared) there is no
  `#custom-style` element, no `data-custom-style`/`data-scheme` attribute
  and no cached copy, and the board's computed styles equal those without
  the feature in Classic and Alternate. The four new tokens fall back to
  today's values, so they change nothing unless set.
- **Tests:** `tests/test_custom_style.py` (`test_empty_custom_style_changes_nothing`
  among them). `node tests/browser/custom_style.mjs [shots-dir]` (Node 22 +
  Chrome, not run in CI) drives the real page: a fresh board's computed
  styles equal plain Classic and Alternate, tokens written under the style
  root win in Classic and Alternate, light and dark, an API write (as an
  agent's) shows live, Undo/Clear/Revert work, hostile CSS makes no request
  leave 127.0.0.1 (with a control proving the monitor sees one from
  unsanitized CSS), and Esc ×3 recovers.
- **Tutorial:** `web:settings.look` and `web:settings.custom-style`, in the
  main "Make it yours" chapter (Classic or Alternate, then asking your agent,
  the box, Undo, Esc ×3).

### Styling API (for agents writing a style)

This is the contract a custom style is written against. It is kept stable
across updates: `tests/test_custom_style.py` fails if the app stops reading
a token or loses a hook, or if this list and `custom_style.py` disagree.
Agents get the same list from `get_style`.

**Style root.** Start every selector with `:root[data-custom-style][data-scheme]`. For one colour
scheme put `[data-scheme="dark"]` or `[data-scheme="light"]` in place of
`[data-scheme]`. Written that way, a rule outweighs the built-in looks'
own (three attribute/pseudo-class parts, and custom CSS comes last), so it
works in Classic and Alternate, light and dark, without `!important`.

**Prefer tokens.** Setting a token restyles every place that uses it,
in every state. Restyle a hook directly only for what no token covers.
Class names that aren't hooks may change in any update.

```css
/* Light and dark */
:root[data-custom-style][data-scheme] {
  --radius: 6px;
  --card-title-size: 16px;
}
/* Dark only (use [data-scheme="light"] for light only) */
:root[data-custom-style][data-scheme="dark"] {
  --bg: #12161c;
  --accent: #7fb2ff;
}
/* A part of the board */
:root[data-custom-style][data-scheme] .todo.flagged .todo-text { font-weight: 600; }
```

**Tokens** (CSS custom properties the app reads; set them on the style
root):

Colours:

| Token | What it controls |
|---|---|
| `--bg` | Page background behind the rows |
| `--bg-elevated` | Cards, the Settings drawer, dialogs, menus |
| `--bg-hover` | Hovered rows and buttons |
| `--border` | Borders of cards, inputs and dialogs |
| `--border-soft` | Hairlines between todos and inside cards |
| `--text` | Main text |
| `--text-muted` | Secondary text: counts, hints, meta |
| `--text-faint` | Least important text: ids, placeholders |
| `--accent` | Accent: checkmarks, focus rings, highlights |
| `--accent-soft` | Light accent fill behind selected or focused things |
| `--link` | Links |
| `--link-hover` | Hovered links |
| `--green` | Done and progress |

Todo states:

| Token | What it controls |
|---|---|
| `--inprogress-color` | In-progress todo: text and check |
| `--inprogress-bg` | In-progress todo: row background |
| `--inprogress-bar` | In-progress todo: left bar |
| `--flagged-color` | Flagged todo: text and check |
| `--flagged-bg` | Flagged todo: row background |
| `--flagged-bar` | Flagged todo: left bar |
| `--running-color` | Todo an agent is working on: text and check |
| `--running-bg` | Todo an agent is working on: row background |
| `--running-bar` | Todo an agent is working on: left bar |
| `--review-color` | Needs-review todo: text |
| `--review-bg` | Needs-review todo: row background |
| `--review-bar` | Needs-review todo: left bar |
| `--blocker-bg` | Blocker todo: row background |
| `--blocker-bar` | Blocker todo: left bar |

Type:

| Token | What it controls |
|---|---|
| `--sans` | Sans-serif font stack (most text) |
| `--serif` | Serif font stack (row and card titles in Classic) |
| `--todo-size` | Todo text size (Classic 14px) |
| `--card-title-size` | Project card title size (Classic 18px, Alternate 15px) |
| `--row-title-size` | Row title size (Classic 17px, Alternate 15px) |

Shape and spacing:

| Token | What it controls |
|---|---|
| `--radius` | Corner radius of cards and dialogs |
| `--radius-sm` | Corner radius of buttons, inputs, small boxes |
| `--shadow` | Shadow of popovers and the drawer |
| `--shadow-card` | Shadow of project cards |
| `--card-w` | Project card width (300px) |
| `--card-min-h` | Project card minimum height (Classic 300px, Alternate 0) |
| `--card-gap` | Space between cards in a row (Classic 14px, Alternate 16px) |

**Hooks** (stable selectors; write them after the style root):

| Hook | What it is |
|---|---|
| `#topbar` | The bar across the top |
| `#title` | The board's name in the top bar |
| `#app` | The board: every row of projects |
| `.row` | One row of projects (a board section) |
| `.row-title` | A row's name |
| `.row-track` | The strip of cards in a row (scrolls sideways) |
| `.card` | A project card |
| `.card-header` | Top of a project card: title and buttons |
| `.card-title` | A project's name |
| `.todos` | The list of todos in a card |
| `.todo` | One todo row |
| `.todo-check` | A todo's checkbox |
| `.todo-text` | A todo's text |
| `.todo-id-label` | A todo's #number |
| `.todo.completed` | A done todo |
| `.todo.in-progress` | A todo the user marked in progress |
| `.todo.flagged` | A flagged todo |
| `.todo.running` | A todo an agent is working on |
| `.todo.blocker` | A blocker todo |
| `.todo.owned` | A todo someone else is responsible for |
| `#settings-pane` | The Settings drawer |
| `#project-modal` | The project and todo dialog |
| `[data-look="alternate"]` | On :root while the Alternate look is on (absent in Classic) |
| `[data-scheme="dark"]` | On :root: the colour scheme in use, "light" or "dark" |
