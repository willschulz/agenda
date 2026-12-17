# Appearance panel

## What it does

Settings › Appearance normally offers two looks, Classic and Alternate. With
this switch on, that choice becomes a small panel where you can make Agenda
look the way you like:

- **Style:** start from Classic, Alternate, or Compact (Classic, tighter,
  in a sans-serif typeface with square corners).
- **Typeface:** the style's own, or Sans, Serif, Rounded or Mono. These are
  fonts already on your Mac; nothing is downloaded.
- **Text size**, **Density** (Comfortable or Compact) and **Corners**
  (Square, Default or Round).
- **Accent colour:** the style's own, a few ready-made colours, or any colour
  you pick. In dark mode Agenda lightens it so it stays readable.
- **Advanced: custom CSS.** For anything else, type your own CSS. It's
  applied after Agenda's own styles, as you type. Custom CSS can break the
  layout. If it ever hides Settings, press **Esc three times** quickly:
  your custom CSS switches off until you edit it (in a web browser, adding
  `?safe` to the end of the address does the same for one visit). Rules
  that would load something from the internet (a web font, a background
  image from a website) are ignored, so your board never contacts another
  server.

Every change shows on the board straight away, in light and dark mode.

## How to turn it on

Open **Settings** and switch on **Appearance panel** under **Labs**. The
panel replaces the Classic/Alternate buttons in **Appearance**. It's saved on
this device only, like Light/Dark: your other Macs and browsers keep their
own look.

## Turning it off

Switch it off in the same place. The Classic/Alternate buttons come back,
showing whichever of the two your last style was based on, and every panel
choice comes off the board. Your choices, custom CSS included, are kept and
come back if you turn the panel on again.

## Agent appendix

- **Setting key:** `appearance_panel` (in `FEATURES`, `features.py`)
- **Kind and default:** `bool`, default `False`
- **Scope:** `device` (browser `localStorage`, key `agenda.features`).
  Appearance is a property of a screen, not of the board: a phone, a
  laptop and an external display reasonably want different sizes, and the
  existing theme and look choices are already per-device.
- **Stage:** `labs`
- **Reading it:** `agendaFeature('appearance_panel')` in `static/index.html`;
  `static/appearance.js` also reads `agenda.features` directly at load to
  avoid a flash of the plain look.
- **API:** none (device scope; `PATCH /api/features` refuses it)
- **Files touched:** `static/appearance.js` (new: state, presets, generated
  CSS, custom CSS sanitizer, apply/boot), `static/index.html` (script tag,
  panel markup and styles, `renderAppearancePanel()` in the Settings IIFE,
  hook in `renderFeatureSettings()`), `features.py`,
  `tests/test_appearance_panel.py`, `tests/browser/appearance_panel.mjs`.
- **Data it stores:** `localStorage["agenda.appearance"]` =
  `{font, size, density, corners, accent, css}`. The base look stays in
  `localStorage["agenda.settings"].look` (`classic` | `alternate`), the key
  the Classic/Alternate switch already used, so existing choices carry over
  with no migration: Alternate users open the panel on the Alternate preset.
  Presets never introduce a third `look` value (Compact is Classic plus panel
  values), so switching the panel off always lands on a look the old
  switch understands. Nothing is deleted when the switch is turned off.
- **How it applies:** two `<style>` elements appended at the end of
  `<head>`, `#appearance-style` (generated from validated values only: fixed
  font stacks, fixed px sizes, a `#rrggbb` accent) then
  `#appearance-custom-css` (sanitized user CSS). Generated selectors start
  with `:root:not(#agenda-appearance)` so they outrank the looks' own
  class/attribute selectors without `!important`. Custom CSS that targets
  something the panel also sets needs at least that specificity.
- **Custom CSS and the network:** CSS can't run code, but `@import`,
  `url()`, `image-set()` and `@font-face src` can make the page fetch from
  the internet, breaking local-first (and leaking that the board is open).
  The text is parsed by the browser itself in an inert document
  (`document.implementation.createHTMLDocument`, which loads nothing);
  `@import`/`@namespace` rules, `@font-face` rules with a non-`data:` source
  and every declaration whose serialized value contains `url(` (other than
  a `data:` URL), `image-set(`, `image(`, `src(`, `cross-fade(`,
  `element(`, `//` or a backslash escape are removed. The cleaned CSS is
  parsed a second time and must come back unchanged before it reaches the
  page. A Content-Security-Policy would be a stronger backstop but would
  apply to the whole app (note images, the Mac bridge), so it's left for a
  separate decision. Safe mode skips custom CSS: `?safe` in the URL (one
  load) or Esc pressed three times within 1.5 s (`sessionStorage`
  `agenda.appearance.safe`, cleared by editing the CSS).
- **Invariants:** with the switch off, neither `<style>` element exists,
  `#setting-look` shows exactly as before, and `agenda.settings.look` is
  only ever `classic` or `alternate`. Picking a preset never touches the
  custom CSS. Light and dark both come from the existing CSS variables.
- **Off test:** `test_appearance_panel_off_unchanged` in
  `tests/test_appearance_panel.py`. The browser check
  `node tests/browser/appearance_panel.mjs [shots-dir]` (Node 22 + Chrome,
  not run in CI) drives the real page: presets round-trip, custom CSS
  survives a reload, turning the switch off restores Classic's computed
  styles exactly, and no request leaves 127.0.0.1 while hostile custom CSS
  is applied.
- **iPhone:** not included; the iPhone app has its own native UI. If
  appearance should ever follow a person across devices, that's a sync
  decision for the maintainer (it would need a board-scope copy), not part
  of this switch.
