/* Appearance panel (Labs switch "appearance_panel", docs/features/appearance_panel.md).

   Turns Settings > Appearance's Classic/Alternate choice into a small panel:
   presets, typeface, text size, density, corners, accent colour, and an
   advanced custom CSS box. Everything is saved on this device only
   (localStorage "agenda.appearance"); the base look stays in
   "agenda.settings".look, exactly where the Classic/Alternate switch keeps it,
   so turning the panel off leaves that choice as it was.

   With the switch off nothing here touches the page: apply() removes the two
   <style> elements it owns and the board is back to plain Classic/Alternate.

   Loaded in <head> (before the body renders) so a saved look shows without a
   flash. Pure helpers are exported for tests/test_appearance_panel.py, which
   runs them under Node. */
(function (root) {
  'use strict';

  const STORAGE_KEY = 'agenda.appearance';
  const FEATURE_KEY = 'appearance_panel';
  const STYLE_ID = 'appearance-style';
  const CUSTOM_ID = 'appearance-custom-css';
  // An id no element has: :not(#…) lifts these rules above the looks' own
  // selectors (which are all class/attribute based) without !important.
  const LIFT = ':root:not(#agenda-appearance)';
  const MAX_CSS = 20000;

  const DEFAULTS = Object.freeze({
    font: 'default', size: 'default', density: 'default',
    corners: 'default', accent: 'default', css: '',
  });

  const CHOICES = Object.freeze({
    font: ['default', 'sans', 'serif', 'rounded', 'mono'],
    size: ['small', 'default', 'large'],
    density: ['default', 'compact'],
    corners: ['square', 'default', 'round'],
  });

  const FONTS = Object.freeze({
    sans: '-apple-system, BlinkMacSystemFont, "SF Pro Text", "Segoe UI", Helvetica, Arial, sans-serif',
    serif: 'ui-serif, "New York", "Iowan Old Style", Charter, Georgia, serif',
    rounded: 'ui-rounded, "SF Pro Rounded", -apple-system, BlinkMacSystemFont, sans-serif',
    mono: 'ui-monospace, "SF Mono", SFMono-Regular, Menlo, monospace',
  });

  // Accent swatches; "default" keeps the look's own (rust for Classic, blue
  // for Alternate). Dark mode lightens whichever colour is chosen.
  const SWATCHES = Object.freeze([
    ['#8a3324', 'Rust'], ['#2d58b8', 'Blue'], ['#3d7f4c', 'Green'],
    ['#6e4bb0', 'Violet'], ['#b03a6e', 'Rose'], ['#4a5568', 'Slate'],
  ]);

  // A preset is a base look plus panel values. Custom CSS is never part of a
  // preset: picking one leaves the CSS box alone.
  const PRESETS = Object.freeze({
    classic: { look: 'classic' },
    alternate: { look: 'alternate' },
    compact: { look: 'classic', font: 'sans', size: 'small', density: 'compact', corners: 'square' },
  });
  const PRESET_LABELS = Object.freeze({ classic: 'Classic', alternate: 'Alternate', compact: 'Compact' });

  // Text sizes per look, in px: [todo text, card title, row title].
  const SIZES = Object.freeze({
    classic: { small: [13, 16, 15], large: [16, 20, 19] },
    alternate: { small: [13, 14, 14], large: [16, 17, 17] },
  });

  const HEX = /^#[0-9a-f]{6}$/i;

  function normalize(raw) {
    const s = { ...DEFAULTS };
    if (!raw || typeof raw !== 'object') return s;
    for (const k of Object.keys(CHOICES)) {
      if (CHOICES[k].includes(raw[k])) s[k] = raw[k];
    }
    if (typeof raw.accent === 'string' && HEX.test(raw.accent)) s.accent = raw.accent.toLowerCase();
    if (typeof raw.css === 'string') s.css = raw.css.slice(0, MAX_CSS);
    return s;
  }

  function presetState(name, current) {
    const p = PRESETS[name];
    if (!p) return null;
    const { look, ...values } = p;
    return { look, state: { ...DEFAULTS, ...values, css: (current && current.css) || '' } };
  }

  /** The preset this look + state matches exactly (custom CSS aside), or null. */
  function matchPreset(look, state) {
    const s = normalize(state);
    for (const name of Object.keys(PRESETS)) {
      const p = presetState(name, s);
      if (p.look !== (look === 'alternate' ? 'alternate' : 'classic')) continue;
      if (Object.keys(CHOICES).concat('accent').every(k => p.state[k] === s[k])) return name;
    }
    return null;
  }

  function isCustomized(state) {
    const s = normalize(state);
    return Object.keys(DEFAULTS).some(k => s[k] !== DEFAULTS[k]);
  }

  /** The CSS for the panel's choices. Only validated values reach it (fixed
   *  font stacks, fixed sizes, a #rrggbb accent), never free text. Empty when
   *  everything is at its default, so the look is untouched. */
  function buildCSS(state) {
    const s = normalize(state);
    const rootVars = [];
    const darkVars = [];
    const rules = [];
    if (FONTS[s.font]) {
      rootVars.push(`--sans: ${FONTS[s.font]};`, `--serif: ${FONTS[s.font]};`);
    }
    if (s.corners === 'square') rootVars.push('--radius: 4px;', '--radius-sm: 3px;');
    if (s.corners === 'round') rootVars.push('--radius: 18px;', '--radius-sm: 12px;');
    if (s.accent !== 'default') {
      const a = s.accent;
      const d = `color-mix(in srgb, ${a} 58%, white)`;
      rootVars.push(
        `--accent: ${a};`, `--link: ${a};`,
        `--link-hover: color-mix(in srgb, ${a} 72%, black);`,
        `--accent-soft: color-mix(in srgb, ${a} 12%, var(--bg-elevated));`);
      darkVars.push(
        `--accent: ${d};`, `--link: ${d};`,
        `--link-hover: color-mix(in srgb, ${a} 30%, white);`,
        `--accent-soft: color-mix(in srgb, ${a} 26%, var(--bg-elevated));`);
    }
    if (s.density === 'compact') {
      rootVars.push('--card-min-h: 0px;');
      rules.push(
        `${LIFT} .row { margin-bottom: 16px; }`,
        `${LIFT} .row-track { gap: 10px; padding-top: 4px; padding-bottom: 8px; }`,
        `${LIFT} .card-header { padding-top: 10px; padding-bottom: 8px; }`,
        `${LIFT} .todo { padding-top: 4px; padding-bottom: 6px; }`);
    }
    if (s.size !== 'default') {
      for (const look of ['classic', 'alternate']) {
        const [todo, card, row] = SIZES[look][s.size];
        const scope = look === 'alternate' ? `${LIFT}[data-look="alternate"]` : `${LIFT}:not([data-look="alternate"])`;
        rules.push(
          `${scope} .todo-text { font-size: ${todo}px; }`,
          `${scope} .card-title { font-size: ${card}px; }`,
          `${scope} .row-title { font-size: ${row}px; }`);
      }
    }
    const out = [];
    if (rootVars.length) out.push(`${LIFT} { ${rootVars.join(' ')} }`);
    if (darkVars.length) {
      out.push(`@media (prefers-color-scheme: dark) { ${LIFT}:not([data-theme="light"]) { ${darkVars.join(' ')} } }`);
      out.push(`${LIFT}[data-theme="dark"] { ${darkVars.join(' ')} }`);
    }
    return out.concat(rules).join('\n');
  }

  // ---------------------------------------------------------------------
  // Custom CSS: keep it local. CSS can't run scripts, but url(), @import,
  // image-set() and @font-face src can make the page fetch from the network,
  // which Agenda never does (local-first). The browser's own parser reads the
  // CSS in an inert document (one with no window, so nothing loads), and
  // every declaration whose value could reach a server is dropped. Only
  // data: URLs, which carry their bytes inline, are kept.
  // ---------------------------------------------------------------------

  const DATA_URL = /url\(\s*(?:"data:[^"]*"|'data:[^']*'|data:[^)"']*)\s*\)/gi;
  const FETCHING = /(?:url|src|image|image-set|cross-fade|element)\s*\(|\/\/|\\/i;

  /** True if a declaration value (as the browser serializes it) could load a
   *  resource: any url() but a data: URL, image-set()/src()/image(), or
   *  anything shaped like a network address. Conservative on purpose. */
  function valueLoadsRemote(value) {
    if (typeof value !== 'string' || !value) return false;
    return FETCHING.test(value.replace(DATA_URL, ''));
  }

  /** Drop everything that could fetch from a parsed CSSStyleSheet (or grouping
   *  rule) in place. Returns how many rules and declarations were removed. */
  function stripRemote(container) {
    let removed = 0;
    const rules = container.cssRules;
    for (let i = rules.length - 1; i >= 0; i--) {
      const rule = rules[i];
      const name = rule.constructor && rule.constructor.name;
      const atRule = /^\s*@([a-z-]+)/i.exec(rule.cssText || '');
      const at = atRule ? atRule[1].toLowerCase() : '';
      if (name === 'CSSImportRule' || name === 'CSSNamespaceRule' || at === 'import' || at === 'namespace') {
        container.deleteRule(i); removed++; continue;
      }
      if (name === 'CSSFontFaceRule' || at === 'font-face') {
        // A face that names a remote file is useless without it: drop it whole.
        if (valueLoadsRemote(rule.style && rule.style.getPropertyValue('src'))) {
          container.deleteRule(i); removed++; continue;
        }
      }
      const style = rule.style;
      if (style) {
        for (let j = style.length - 1; j >= 0; j--) {
          const prop = style[j];
          if (valueLoadsRemote(style.getPropertyValue(prop))) { style.removeProperty(prop); removed++; }
        }
      }
      if (rule.cssRules && typeof rule.deleteRule === 'function') removed += stripRemote(rule);
    }
    return removed;
  }

  function parseInert(css) {
    const doc = document.implementation.createHTMLDocument('');
    const el = doc.createElement('style');
    el.textContent = css;
    doc.head.appendChild(el);
    return el.sheet;
  }

  function serialize(sheet) {
    return Array.from(sheet.cssRules, r => r.cssText).join('\n');
  }

  /** Custom CSS made safe to put on the page, plus how much was dropped. The
   *  cleaned text is parsed once more and must come back unchanged, so the
   *  live page never parses anything the check didn't see. */
  function sanitizeCustomCSS(css) {
    const text = String(css || '').slice(0, MAX_CSS);
    if (!text.trim()) return { css: '', removed: 0 };
    try {
      const sheet = parseInert(text);
      const removed = stripRemote(sheet);
      const clean = serialize(sheet);
      const again = parseInert(clean);
      if (stripRemote(again) !== 0 || serialize(again) !== clean) return { css: '', removed: removed + 1 };
      return { css: clean, removed };
    } catch (e) {
      return { css: '', removed: 1 };
    }
  }

  // ---------------------------------------------------------------------
  // Storage and applying to the page
  // ---------------------------------------------------------------------

  function load() {
    try { return normalize(JSON.parse(localStorage.getItem(STORAGE_KEY) || 'null')); }
    catch (e) { return normalize(null); }
  }

  function save(state) {
    localStorage.setItem(STORAGE_KEY, JSON.stringify(normalize(state)));
  }

  function storedSwitchOn() {
    try { return (JSON.parse(localStorage.getItem('agenda.features') || '{}') || {})[FEATURE_KEY] === true; }
    catch (e) { return false; }
  }

  /** Custom CSS is skipped while in safe mode, so a rule that hides Settings
   *  can always be undone: ?safe in the address (one page load), or Esc
   *  pressed three times quickly (until the CSS is edited or the app quits). */
  const SAFE_KEY = 'agenda.appearance.safe';
  function safeMode() {
    try {
      return new URLSearchParams(location.search).has('safe') || sessionStorage.getItem(SAFE_KEY) === '1';
    } catch (e) { return false; }
  }
  function setSafeMode(on) {
    try { if (on) sessionStorage.setItem(SAFE_KEY, '1'); else sessionStorage.removeItem(SAFE_KEY); } catch (e) {}
  }
  let escTimes = [];
  function watchEscape() {
    document.addEventListener('keydown', e => {
      if (e.key !== 'Escape') return;
      const now = Date.now();
      escTimes = escTimes.filter(t => now - t < 1500).concat(now);
      if (escTimes.length >= 3 && document.getElementById(CUSTOM_ID)) {
        escTimes = [];
        setSafeMode(true);
        setStyle(CUSTOM_ID, '');
      }
    }, true);
  }

  function setStyle(id, css) {
    let el = document.getElementById(id);
    if (!css) { if (el) el.remove(); return; }
    if (!el) {
      el = document.createElement('style');
      el.id = id;
    }
    el.textContent = css;
    // Always last in <head>, after index.html's and alternate.css's styles;
    // custom CSS after the panel's.
    const head = document.head || document.documentElement;
    if (id === STYLE_ID && document.getElementById(CUSTOM_ID)) {
      head.insertBefore(el, document.getElementById(CUSTOM_ID));
    } else {
      head.appendChild(el);
    }
  }

  let lastRemoved = 0;

  /** Put the panel's choices on the page, or take them all off when `on` is
   *  false. Returns how many custom CSS rules/declarations were dropped. */
  function apply(on, state) {
    if (!on) { setStyle(STYLE_ID, ''); setStyle(CUSTOM_ID, ''); lastRemoved = 0; return 0; }
    const s = normalize(state || load());
    setStyle(STYLE_ID, buildCSS(s));
    const custom = safeMode() ? { css: '', removed: 0 } : sanitizeCustomCSS(s.css);
    setStyle(CUSTOM_ID, custom.css);
    lastRemoved = custom.removed;
    return custom.removed;
  }

  function boot() {
    if (storedSwitchOn()) apply(true);
    watchEscape();
  }

  const api = {
    STORAGE_KEY, FEATURE_KEY, DEFAULTS, CHOICES, FONTS, SWATCHES, PRESETS, PRESET_LABELS,
    normalize, presetState, matchPreset, isCustomized, buildCSS, valueLoadsRemote,
    stripRemote, sanitizeCustomCSS, load, save, apply, boot, safeMode, setSafeMode,
    get lastRemoved() { return lastRemoved; },
  };
  if (typeof module !== 'undefined' && module.exports) module.exports = api;
  else root.AgendaAppearance = api;
  if (typeof document !== 'undefined' && typeof window !== 'undefined') {
    try { boot(); } catch (e) {}
  }
})(typeof window !== 'undefined' ? window : globalThis);
