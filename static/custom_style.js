/* Custom style (Settings > Appearance, docs/custom_style.md).

   The board's own CSS, stored in its database (custom_style.py, /api/style)
   so the user's agent can change it through Agenda's MCP tools as well as the
   user in Settings > Appearance. This file puts it on the page:

   - one <style id="custom-style"> at the end of <head>, after index.html's
     and alternate.css's styles;
   - the hooks custom CSS is written against: data-custom-style and
     data-scheme ("light" | "dark", the scheme in use) on <html>, set only
     while a style is on the page.

   The server already removed anything that could load from the network; the
   text is checked again here with the browser's own parser before it reaches
   the page (two independent checks, so a gap in one isn't a leak).

   An empty style touches nothing: no <style> element, no attributes, no
   cached copy, so someone who never writes one sees exactly Classic or
   Alternate. The same holds while a style is paused (Esc x3, ?safe).

   Loaded in <head> so a saved style shows without a flash: the last applied
   CSS is cached in localStorage ("agenda.customStyle") and applied at once;
   index.html then fetches the current one. Pure helpers are exported for
   tests/test_custom_style.py, which runs them under Node. */
(function (root) {
  'use strict';

  const CACHE_KEY = 'agenda.customStyle';
  const SAFE_KEY = 'agenda.customStyle.safe';
  const STYLE_ID = 'custom-style';
  const MAX_CSS = 20000;

  // ---------------------------------------------------------------------
  // Second check, in the browser: parse the CSS in an inert document (one
  // with no window, so nothing loads) and drop every rule or declaration
  // whose value could reach a server. Only data: URLs are kept.
  // ---------------------------------------------------------------------

  const DATA_URL = /url\(\s*(?:"data:[^"\\]*"|'data:[^'\\]*'|data:[^)"'\s\\]*)\s*\)/gi;
  const FETCHING = /(?:url|src|image|image-set|cross-fade|element|expression)\s*\(|\/\/|\\|@import|@namespace|-moz-binding|\bbehavior\s*:/i;

  /** True if a piece of CSS (as the browser serializes it) could load a
   *  resource. Conservative on purpose; the same rule as custom_style.py. */
  function valueLoadsRemote(value) {
    if (typeof value !== 'string' || !value) return false;
    return FETCHING.test(value.replace(DATA_URL, ''));
  }

  /** Drop everything that could fetch from a parsed sheet (or grouping rule)
   *  in place. Returns how many rules and declarations were removed. */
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
      if ((name === 'CSSFontFaceRule' || at === 'font-face')
          && valueLoadsRemote(rule.style && rule.style.getPropertyValue('src'))) {
        container.deleteRule(i); removed++; continue;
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
  // Safe mode: custom CSS is skipped, so a style that hides Settings can
  // always be undone. ?safe in the address (one page load), or Esc pressed
  // three times quickly (until a new version of the style arrives, or the
  // user presses Apply).
  // ---------------------------------------------------------------------

  let current = { css: '', version: 0 };

  function safeMode() {
    try {
      if (new URLSearchParams(location.search).has('safe')) return true;
      const v = sessionStorage.getItem(SAFE_KEY);
      return v !== null && Number(v) >= (current.version || 0);
    } catch (e) { return false; }
  }
  function setSafeMode(on) {
    try {
      if (on) sessionStorage.setItem(SAFE_KEY, String(current.version || 0));
      else sessionStorage.removeItem(SAFE_KEY);
    } catch (e) {}
  }
  let escTimes = [];
  function watchEscape() {
    document.addEventListener('keydown', e => {
      if (e.key !== 'Escape') return;
      const now = Date.now();
      escTimes = escTimes.filter(t => now - t < 1500).concat(now);
      if (escTimes.length >= 3 && document.getElementById(STYLE_ID)) {
        escTimes = [];
        setSafeMode(true);
        apply();
        document.dispatchEvent(new CustomEvent('agenda:custom-style-paused'));
      }
    }, true);
  }

  // ---------------------------------------------------------------------
  // The page
  // ---------------------------------------------------------------------

  function setStyle(css) {
    let el = document.getElementById(STYLE_ID);
    if (!css) { if (el) el.remove(); return; }
    if (!el) {
      el = document.createElement('style');
      el.id = STYLE_ID;
    }
    el.textContent = css;
    (document.head || document.documentElement).appendChild(el);  // always last
  }

  function scheme() {
    const t = document.documentElement.getAttribute('data-theme');
    if (t === 'light' || t === 'dark') return t;
    try { return matchMedia('(prefers-color-scheme: dark)').matches ? 'dark' : 'light'; }
    catch (e) { return 'light'; }
  }

  let on = false;  // a style is on the page
  function setHooks() {
    const html = document.documentElement;
    if (on) {
      html.setAttribute('data-custom-style', '');
      html.setAttribute('data-scheme', scheme());
    } else {
      html.removeAttribute('data-custom-style');
      html.removeAttribute('data-scheme');
    }
  }
  function watchScheme() {
    try { matchMedia('(prefers-color-scheme: dark)').addEventListener('change', setHooks); } catch (e) {}
    try {
      new MutationObserver(() => { if (on) setHooks(); })
        .observe(document.documentElement, { attributes: true, attributeFilter: ['data-theme'] });
    } catch (e) {}
  }

  function readCache() {
    try {
      const c = JSON.parse(localStorage.getItem(CACHE_KEY) || 'null');
      return c && typeof c.css === 'string' ? { css: c.css, version: Number(c.version) || 0 } : null;
    } catch (e) { return null; }
  }
  function writeCache(style) {
    try {
      if (style) localStorage.setItem(CACHE_KEY, JSON.stringify({ css: style.css, version: style.version }));
      else localStorage.removeItem(CACHE_KEY);
    } catch (e) {}
  }

  let lastRemoved = 0;

  /** Put the style ({css, version}, as /api/style returns it) on the page;
   *  with no argument, put the current one back (after Esc x3 ends). An
   *  empty style, or one paused, leaves the page exactly as it is without
   *  one. Returns how many rules the browser check dropped. */
  function apply(style) {
    if (style) {
      // safeMode() compares versions: a newer one (from the user or their
      // agent) ends Esc ×3 safe mode by itself.
      current = { css: String(style.css || ''), version: Number(style.version) || 0 };
      writeCache(current.css ? current : null);
    }
    const clean = safeMode() || !current.css ? { css: '', removed: 0 } : sanitizeCustomCSS(current.css);
    on = !!clean.css;
    setHooks();
    setStyle(clean.css);
    lastRemoved = clean.removed;
    return clean.removed;
  }

  function boot() {
    const cached = readCache();
    if (cached) apply(cached);  // only ever cached while there's a style
    watchEscape();
    watchScheme();
  }

  const api = {
    CACHE_KEY, STYLE_ID, MAX_CSS,
    valueLoadsRemote, stripRemote, sanitizeCustomCSS, apply, boot, safeMode, setSafeMode, scheme,
    get current() { return { ...current }; },
    get lastRemoved() { return lastRemoved; },
  };
  if (typeof module !== 'undefined' && module.exports) module.exports = api;
  else root.AgendaCustomStyle = api;
  if (typeof document !== 'undefined' && typeof window !== 'undefined') {
    try { boot(); } catch (e) {}
  }
})(typeof window !== 'undefined' ? window : globalThis);
