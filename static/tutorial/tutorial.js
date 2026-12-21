// Learn Agenda: the guided tutorial engine.
//
// Learn by doing, like a video game: a card spotlights the real control and
// waits until you use it. Content is data (tutorial.json); this file never
// names a chapter. It runs on the user's own board: a brand-new board starts
// with the setup chapter (chapters marked "firstRun"), and the other chapters
// act on things the learner makes along the way ({made:todo1} and so on), so
// replaying one from Settings › Learn Agenda doesn't disturb existing work.
//
// A chapter marked "feature": "<key>" teaches one feature switch
// (features.py). It stays out of the chapter map and the main run; Settings
// opens it with "Show me" next to the switch's Learn more.
//
// Hooks into the board script (static/index.html), all optional:
//   Tutorial.boardLoaded(settings)      after each board load
//   Tutorial.openMap()                  Settings › Learn Agenda
//   Tutorial.startChapter(id)           Settings › a feature's Show me
//   Tutorial.emit(name, param)          a thing the user did
// It also wraps the board's global api() to see each successful request, and
// reads the board's globals (state, CATEGORY_ORDER, rowsEditor, boardZoom).
//
// How steps complete (`completeOn`, a string or a list of any-of):
//   "api:POST /api/todos"                 a request, path may use * and {…}
//   "api:PATCH /api/todos/{made:todo1} {\"effort\":5}"   … with body fields
//   "appear:<css>" / "gone:<css>"         a visible element shows up / goes
//   "js:<expr>"                           helpers P(name), T(text), I(id),
//                                         S (state), M (marks), Z (zoom),
//                                         $(css) first visible, $$(css) all
//   "event:<name>[=param]"                Tutorial.emit(name, param)
// Placeholders (in anchors, conditions and copy): {proj:Name} {todo:Text}
// {proj:@top} {proj:@stage} {name:@top} {made:todo1} {text:todo1} {madeProj:todo1}
// {made:project1} {row:empty} {rowLabel:empty} {rowsFilled}
// {rowsTotal}. See docs/tutorial.md for the step fields.
(function () {
  'use strict';

  const CONTENT_URL = '/static/tutorial/tutorial.json';
  const LOCAL_KEY = 'agendaTutorial.progress';
  const IDLE_HINT_MS = 7000;
  const MISSING_MS = 3000;
  const reducedMotion = window.matchMedia && matchMedia('(prefers-reduced-motion: reduce)').matches;

  const T = {
    booted: false, booting: null,
    content: { chapters: [] },
    setupAvailable: false,  // a brand-new board: the firstRun chapters are offered
    progress: { v: 1, completed: [], current: null },
    phase: 'idle',          // idle | step | done | finished | map | offer | switching
    chapter: null, steps: [], idx: 0,
    stepStarted: 0, records: [], log: [],
    missingSince: 0, missing: false,
    advancing: false, raf: 0, poll: 0, idleTimer: 0,
    reached: 0, hold: false,           // furthest step this chapter; a revisited step already done
    showMe: false, menuOpen: false,
    cardHost: null, renderedKey: '',
    lastSpot: null, offered: false,
    made: { todo: [], project: [] },   // what the learner created in this chapter
    marks: {},                         // counts noted by onStart "mark:" actions
  };
  let root, spot, card, dock, dockRing, scrim;

  // ---------------------------------------------------------------------
  // Small helpers
  // ---------------------------------------------------------------------
  function h(tag, attrs, ...kids) {
    const n = document.createElement(tag);
    for (const [k, v] of Object.entries(attrs || {})) {
      if (v === undefined || v === null || v === false) continue;
      if (k === 'class') n.className = v;
      else if (k === 'html') n.innerHTML = v;   // bundled tutorial.json copy only
      else if (k === 'text') n.textContent = v;
      else if (k.startsWith('on') && typeof v === 'function') n.addEventListener(k.slice(2), v);
      else n.setAttribute(k, v === true ? '' : String(v));
    }
    for (const kid of kids.flat()) {
      if (kid === null || kid === undefined || kid === false) continue;
      n.append(kid.nodeType ? kid : document.createTextNode(String(kid)));
    }
    return n;
  }
  const sleep = (ms) => new Promise(r => setTimeout(r, ms));
  const boardState = () => (typeof state !== 'undefined' ? state : null);  // index.html's global

  function note(kind, detail) {
    const entry = Object.assign({ t: Date.now(), kind }, detail || {});
    T.log.push(entry);
    if (T.log.length > 300) T.log.shift();
  }

  // Clicks on the tutorial's own card, map and banner must not reach the
  // board's "click outside closes it" listeners (Pulse, activity, pickers).
  function shield(node) {
    for (const type of ['pointerdown', 'mousedown', 'mouseup', 'click', 'touchstart']) {
      node.addEventListener(type, (e) => e.stopPropagation());
    }
    return node;
  }

  function isTutorialUI(node) {
    return !!(node && node.closest && node.closest('[data-tutorial-ui]'));
  }

  function visible(node) {
    if (!node || !node.isConnected || isTutorialUI(node)) return false;
    const rects = node.getClientRects();
    if (!rects.length) return false;
    const b = node.getBoundingClientRect();
    if (b.width < 1 && b.height < 1) return false;
    const cs = getComputedStyle(node);
    if (cs.visibility === 'hidden' || cs.display === 'none') return false;
    if (node.closest('.hidden, [hidden]')) return false;
    return true;
  }

  function $(sel) {
    if (!sel) return null;
    let list;
    try { list = document.querySelectorAll(resolve(sel)); } catch (_e) { return null; }
    for (const n of list) if (visible(n)) return n;
    return null;
  }
  function $$(sel) {
    try { return [...document.querySelectorAll(resolve(sel))].filter(visible); } catch (_e) { return []; }
  }

  function editable(t) {
    return !!(t && t.closest && t.closest('input, textarea, select, [contenteditable=""], [contenteditable="true"]'));
  }

  function topModal() {
    const open = [...document.querySelectorAll('dialog[open]')];
    for (let i = open.length - 1; i >= 0; i--) {
      try { if (open[i].matches(':modal')) return open[i]; } catch (_e) { return open[i]; }
    }
    return null;
  }

  // ---------------------------------------------------------------------
  // The board's data, by name
  // ---------------------------------------------------------------------
  function allProjects() {
    const s = boardState();
    if (!s || !s.projects) return [];
    return Object.values(s.projects).flat();
  }
  function P(name) { return allProjects().find(p => p.name === name) || null; }
  function Tx(text) {
    for (const p of allProjects()) for (const t of (p.todos || [])) if (t.text === text) return t;
    return null;
  }
  function I(id) {
    id = Number(id);
    for (const p of allProjects()) for (const t of (p.todos || [])) if (t.id === id) return t;
    return null;
  }
  function projectOfTodo(id) {
    id = Number(id);
    return allProjects().find(p => (p.todos || []).some(t => t.id === id)) || null;
  }
  const rowOrder = () => (typeof CATEGORY_ORDER !== 'undefined' ? CATEGORY_ORDER.slice() : Object.keys((boardState() || {}).projects || {}));
  const rowLabel = (key) => (typeof CATEGORY_LABELS !== 'undefined' && CATEGORY_LABELS[key]) || key;
  const liveIn = (key) => (((boardState() || {}).projects || {})[key] || []).filter(p => !p.archived);
  /** The first project on the board: the top row's first card. */
  function topProject() {
    for (const key of rowOrder()) { const list = liveIn(key); if (list.length) return list[0]; }
    return null;
  }
  /** Rows below the top one, and the first of them with no projects yet. */
  function lowerRows() { return rowOrder().slice(1); }
  function emptyRow() { return lowerRows().find(key => liveIn(key).length === 0) || null; }
  /** "@top": the first card on the board; "@stage": the first below Top of Mind. */
  function named(arg) {
    if (arg === '@top') return topProject();
    if (arg === '@stage') { for (const k of lowerRows()) { const l = liveIn(k); if (l.length) return l[0]; } return null; }
    return P(arg);
  }
  function zoom() {
    try { return BOARD_ZOOM_STEPS[boardZoom.index]; } catch (_e) { return 1; }
  }
  function esc(text) {
    return String(text).replace(/[&<>"']/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
  }

  const PLACEHOLDER = /\{(proj|todo|name|made|text|madeProj|row|rowLabel|rowsFilled|rowsTotal)(?::([^}]*))?\}/g;
  /** Fill in placeholders: ids for anchors and conditions, escaped words for copy. */
  function resolve(str, forText) {
    return String(str).replace(PLACEHOLDER, (_m, kind, arg) => {
      arg = arg || '';
      const word = (v) => (v == null ? '…' : forText ? esc(v) : String(v));
      const madeId = () => {
        const m = /^(todo|project)(\d+)$/.exec(arg);
        if (!m) return null;
        return T.made[m[1]][Number(m[2]) - 1] ?? null;
      };
      switch (kind) {
        case 'proj': { const p = named(arg); return p ? String(p.id) : '__missing__'; }
        case 'todo': { const t = Tx(arg); return t ? String(t.id) : '__missing__'; }
        case 'name': { const p = named(arg); return word(p && p.name); }
        case 'made': { const id = madeId(); return id == null ? '__missing__' : String(id); }
        case 'text': { const t = I(madeId()); return word(t && t.text); }
        case 'madeProj': { const p = projectOfTodo(madeId()); return p ? String(p.id) : '__missing__'; }
        case 'row': return emptyRow() || '__none__';
        case 'rowLabel': { const k = emptyRow(); return word(k && rowLabel(k)); }
        case 'rowsFilled': return String(lowerRows().filter(k => liveIn(k).length).length);
        case 'rowsTotal': return String(lowerRows().length);
        default: return '';
      }
    });
  }
  function evalJs(expr) {
    try {
      // eslint-disable-next-line no-new-func
      return !!(new Function('P', 'T', 'I', 'S', 'M', 'Z', '$', '$$', '"use strict"; return (' + resolve(expr) + ');'))(
        P, Tx, I, boardState(), T.marks, zoom(), $, $$);
    } catch (_e) { return false; }
  }

  // ---------------------------------------------------------------------
  // Progress
  // ---------------------------------------------------------------------
  async function loadProgress() {
    let p = null;
    try { p = JSON.parse(localStorage.getItem(LOCAL_KEY) || 'null'); } catch (_e) { p = null; }
    if (p && typeof p === 'object') {
      T.progress.completed = Array.isArray(p.completed) ? p.completed.filter(x => typeof x === 'string') : [];
      T.progress.current = p.current && typeof p.current.chapter === 'string' ? p.current : null;
      if (T.progress.current && Array.isArray(p.current.made && p.current.made.todo)) {
        T.made = { todo: p.current.made.todo.slice(0, 20), project: (p.current.made.project || []).slice(0, 20) };
      }
    }
  }
  function saveProgress() {
    const current = T.progress.current ? Object.assign({}, T.progress.current, { made: T.made }) : null;
    const p = { v: 2, completed: T.progress.completed.slice(0, 50), current };
    try { localStorage.setItem(LOCAL_KEY, JSON.stringify(p)); } catch (_e) { /* ignore */ }
  }

  // ---------------------------------------------------------------------
  // Watching what the user does
  // ---------------------------------------------------------------------
  function record(entry) {
    entry.t = performance.now();
    T.records.push(entry);
    if (T.records.length > 100) T.records.shift();
    if (T.phase === 'step') queueMicrotask(check);
  }

  function hookApi() {
    const orig = window.api;
    if (typeof orig !== 'function' || orig.__tutorial) return;
    const wrapped = async function (method, path, body) {
      const result = await orig.apply(this, arguments);
      const m = String(method).toUpperCase(), p = String(path).split('?')[0];
      if (T.phase === 'step' && m === 'POST' && result && result.id != null) {
        if (p === '/api/todos') { T.made.todo.push(result.id); saveProgress(); }
        else if (p === '/api/projects') { T.made.project.push(result.id); saveProgress(); }
      }
      record({ kind: 'api', method: m, path: String(path), body });
      return result;
    };
    wrapped.__tutorial = true;
    window.api = wrapped;
  }

  function pathMatches(pattern, path) {
    const clean = path.split('?')[0];
    const rx = new RegExp('^' + resolve(pattern).split('*').map(s => s.replace(/[.+?^${}()|[\]\\]/g, '\\$&')).join('[^/]*') + '$');
    return rx.test(clean);
  }
  function bodyMatches(want, body) {
    if (!want) return true;
    if (!body || typeof body !== 'object') return false;
    // "*" asks only that the field was sent.
    return Object.entries(want).every(([k, v]) => (v === '*' ? k in body : JSON.stringify(body[k]) === JSON.stringify(v)));
  }

  function conditionMet(cond) {
    const i = cond.indexOf(':');
    const kind = cond.slice(0, i), arg = cond.slice(i + 1);
    const since = T.stepStarted;
    switch (kind) {
      case 'api': {
        // Resolve {todo:…} first: names contain spaces.
        const m = resolve(arg).match(/^(\S+)\s+(\S+)(?:\s+(\{.*\}))?$/);
        if (!m) return false;
        let want = null;
        try { want = m[3] ? JSON.parse(m[3]) : null; } catch (_e) { return false; }
        return T.records.some(r => r.kind === 'api' && r.t >= since && r.method === m[1].toUpperCase()
          && pathMatches(m[2], r.path) && bodyMatches(want, r.body));
      }
      case 'event': {
        const [name, param] = arg.split('=');
        return T.records.some(r => r.kind === 'event' && r.t >= since && r.name === name
          && (param === undefined || String(r.param) === param));
      }
      case 'appear': return !!$(arg);
      case 'gone': return !$(arg);
      case 'js': return evalJs(arg);
      default: return false;
    }
  }

  function stepDone(step) {
    const c = step.completeOn;
    if (!c) return false;
    return (Array.isArray(c) ? c : [c]).some(conditionMet);
  }

  function check() {
    if (T.phase !== 'step' || T.advancing || T.entering) return;
    const step = T.steps[T.idx];
    if (step && step.completeOn) {
      const done = stepDone(step);
      if (T.hold && !done) T.hold = false;   // undone: doing it again counts
      if (done && !T.hold) { succeed(); return; }
    }
    // Placeholders ({row:empty}, counts) can change under a step: keep the
    // words in step with the ring.
    renderCard();
  }

  // ---------------------------------------------------------------------
  // Layout: spotlight, card, and the dock inside modal dialogs
  // ---------------------------------------------------------------------
  function ensureRoot() {
    if (root) return;
    root = h('div', { id: 'tut-root', class: 'hidden', 'data-tutorial-ui': '' });
    spot = h('div', { class: 'tut-spot none' });
    card = shield(h('div', { class: 'tut-card', role: 'dialog', 'aria-live': 'polite', 'data-tutorial-ui': '' }));
    root.append(spot, card);
    document.body.appendChild(root);
    dock = shield(h('div', { class: 'tut-dock', 'data-tutorial-ui': '' }));
    dockRing = h('div', { class: 'tut-dock-ring', 'data-tutorial-ui': '' });
    document.addEventListener('pointerdown', onPointerDown, true);
    document.addEventListener('keydown', onKeyDown);
    window.addEventListener('resize', () => { T.lastSpot = null; });
  }

  // The ring pulses only on the thing to click, drag or type into. A step
  // that only points something out (no completeOn), or whose anchor is the
  // area the action happens in ("still": true), gets a steady ring.
  function pulses(step) {
    return !!step.completeOn && !step.still;
  }

  // The fixed top bar covers the top of the window: nothing counts as on
  // screen above its bottom edge.
  function topClear() {
    const bar = document.getElementById('topbar');
    const b = bar && bar.getBoundingClientRect();
    return (b && b.height && b.top <= 0 ? b.bottom : 0) + 12;
  }
  function onScreen(t) {
    const r = t.getBoundingClientRect();
    return r.top >= topClear() && r.bottom <= innerHeight - 24 && r.right > 0 && r.left < innerWidth - 40;
  }
  // What must be on screen with the target: what the step keeps visible, and
  // the title of the project card it sits in (the card's words name it).
  function inViewToo(step, t) {
    const out = step.keepVisible ? $$(resolve(step.keepVisible)) : [];
    const head = t && t.closest('#rows .card') && t.closest('#rows .card').querySelector('.card-header');
    if (head && head !== t) out.push(head);
    return out;
  }
  /** Scroll the target into the part of the window the top bar doesn't cover. */
  function bringIntoView(t, smooth, also = []) {
    const behavior = smooth && !reducedMotion ? 'smooth' : 'auto';
    // Inside a panel with its own scroller (settings, search): let it scroll.
    const panel = t.closest('#settings-pane, #search-pane, #pulse-popover, #activity-popover, #accomplishment-popover, dialog');
    if (panel) {
      // Scroll only the panel's own scroller; the board behind stays put.
      let sc = t.parentElement;
      while (sc && sc !== panel.parentElement && !(sc.scrollHeight > sc.clientHeight + 1 && /(auto|scroll)/.test(getComputedStyle(sc).overflowY))) sc = sc.parentElement;
      if (sc && sc !== panel.parentElement) {
        const r = t.getBoundingClientRect(), b = sc.getBoundingClientRect();
        sc.scrollBy({ top: (r.top + r.height / 2) - (b.top + b.height / 2), behavior });
      }
      return;
    }
    // Everything the step needs in view (the target and what it keeps
    // visible, like the todo to drag onto it), centred when it fits.
    // `also` is in order of importance: when it can't all fit, drop from the end.
    let r = t.getBoundingClientRect();
    for (let k = also.length; k >= 0; k--) {
      const u = union([t, ...also.slice(0, k)].map(n => n.getBoundingClientRect()));
      if (u.height <= innerHeight - 36 - topClear()) { r = u; break; }
    }
    const top = topClear(), room = innerHeight - 24 - top;
    const want = r.height <= room ? top + (room - r.height) / 2 : top;
    window.scrollBy({ top: r.top - want, behavior });
  }

  // The header's round buttons live in a tray behind "…". While it's closed,
  // point at "…" first; once it's open, the ring moves on to the button.
  function behindMore(t) {
    const tray = t && t.closest('#header-tray');
    return !!tray && !tray.classList.contains('open') && !!document.getElementById('more-btn');
  }
  function currentTarget(step) {
    if (!step || !step.anchor) return null;
    const t = $(step.anchor);
    T.viaMore = behindMore(t);
    // A look-only step has nothing for the user to click: open the tray for them.
    if (T.viaMore && !step.completeOn) { document.getElementById('more-btn').click(); T.viaMore = false; }
    return T.viaMore ? document.getElementById('more-btn') : t;
  }

  function setBox(node, r, key) {
    const s = `${Math.round(r.left)},${Math.round(r.top)},${Math.round(r.width)},${Math.round(r.height)}`;
    if (node[key] === s) return;
    node[key] = s;
    node.style.left = Math.round(r.left) + 'px';
    node.style.top = Math.round(r.top) + 'px';
    node.style.width = Math.round(r.width) + 'px';
    node.style.height = Math.round(r.height) + 'px';
  }

  function padRect(r, pad) {
    return { left: r.left - pad, top: r.top - pad, width: r.width + pad * 2, height: r.height + pad * 2,
      right: r.right + pad, bottom: r.bottom + pad };
  }

  // Things that open over the board during a step (the status picker, a
  // panel, a date chooser). The card never sits on them: they hold what the
  // step asks you to pick next.
  const OPEN_UI = ['#status-picker.visible', '.effort-picker', '#pulse-popover:not(.hidden)',
    '#activity-popover:not(.hidden)', '#accomplishment-popover:not(.hidden)',
    '#settings-pane:not(.hidden)', '#search-pane:not(.hidden)', '#day-menu:not(.hidden)'];
  function openUiRects() {
    const out = [];
    for (const sel of OPEN_UI) {
      for (const n of document.querySelectorAll(sel)) {
        const b = n.getBoundingClientRect();
        if (b.width && b.height && getComputedStyle(n).visibility !== 'hidden') out.push(padRect(b, 6));
      }
    }
    // A focused date field opens the browser's own calendar just below it.
    const a = document.activeElement;
    if (a && a.tagName === 'INPUT' && a.type === 'date') {
      const b = a.getBoundingClientRect();
      out.push({ left: b.left - 8, top: b.top, right: b.left + 320, bottom: b.bottom + 330, width: 328, height: b.height + 330 });
    }
    return out;
  }
  function overlap(a, b) {
    const w = Math.min(a.right, b.right) - Math.max(a.left, b.left);
    const h = Math.min(a.bottom, b.bottom) - Math.max(a.top, b.top);
    return w > 0 && h > 0 ? w * h : 0;
  }
  function union(rects) {
    const u = { left: Infinity, top: Infinity, right: -Infinity, bottom: -Infinity };
    for (const r of rects) { u.left = Math.min(u.left, r.left); u.top = Math.min(u.top, r.top); u.right = Math.max(u.right, r.right); u.bottom = Math.max(u.bottom, r.bottom); }
    u.width = u.right - u.left; u.height = u.bottom - u.top;
    return u;
  }

  /**
   * Put the card where it covers nothing the step needs: not the target, not
   * the area named by keepClear, not anything open over the board. `avoid`
   * lists those rects, the target first. Tries the preferred side, the other
   * sides, then the corners; if every spot covers something, takes the one
   * that covers least.
   */
  function placeCard(avoid, step) {
    const vw = window.innerWidth, vh = window.innerHeight, m = 12, gap = 14;
    const cw = card.offsetWidth || 340, ch = card.offsetHeight || 180;
    const where = step && step.placement;
    const clamp = (x, y) => [Math.max(m, Math.min(vw - cw - m, x)), Math.max(m, Math.min(vh - ch - m, y))];
    let pos;
    if (where === 'corner' && !(avoid && avoid.length)) {   // no target: the corner
      pos = clamp(vw - cw - m - 8, vh - ch - m - 72);   // clear of the rows bar
    } else if (!avoid || !avoid.length || where === 'center') {
      pos = clamp((vw - cw) / 2, (vh - ch) / 2);
    } else {
      // Sides are taken around everything that must stay visible near the
      // target (the target, its keepClear area, a picker it opened).
      const near = avoid.filter((r, i) => i === 0 || overlap(padRect(r, 40), padRect(avoid[0], 40)));
      const r = union(near);
      const sides = {
        below: [r.left + r.width / 2 - cw / 2, r.bottom + gap],
        above: [r.left + r.width / 2 - cw / 2, r.top - gap - ch],
        // Beside, top-aligned: the card then grows downward (menu, "Show me")
        // instead of shifting under the pointer.
        right: [r.right + gap, Math.max(r.top, 64)],
        left: [r.left - gap - cw, Math.max(r.top, 64)],
        corner: [vw - cw - m - 8, vh - ch - m - 72],   // clear of the rows bar
      };
      const order = [...new Set([...(where && sides[where] ? [where] : []), 'below', 'above', 'right', 'left'])];
      const candidates = order.map(o => sides[o])
        .concat([[vw - cw - m, vh - ch - m - 44], [m, vh - ch - m - 44], [vw - cw - m, 64], [m, 64]]);
      let best = null, bestCover = Infinity;
      for (const [cx, cy] of candidates) {
        const [x, y] = clamp(cx, cy);
        const box = { left: x, top: y, right: x + cw, bottom: y + ch };
        const cover = avoid.reduce((n, a) => n + overlap(box, a), 0);
        if (cover < bestCover) { best = [x, y]; bestCover = cover; }
        if (cover === 0) break;
      }
      pos = best;
    }
    const [x, y] = pos;
    const s = `${Math.round(x)},${Math.round(y)}`;
    if (card._pos !== s) { card._pos = s; card.style.left = Math.round(x) + 'px'; card.style.top = Math.round(y) + 'px'; }
  }

  function layout() {
    if (!root) return;
    const step = T.phase === 'step' ? T.steps[T.idx] : null;
    const modal = step ? topModal() : null;

    if (modal) {
      // A modal dialog makes everything outside it inert: dock inside it.
      root.classList.add('hidden');
      if (dock.parentNode !== modal) modal.prepend(dock);
      else if (modal.firstChild !== dock) modal.prepend(dock);
      if (T.cardHost !== dock) { T.cardHost = dock; renderCard(true); }
      const target = currentTarget(step);
      if (target && modal.contains(target)) {
        if (dockRing.parentNode !== modal) modal.appendChild(dockRing);
        dockRing.classList.toggle('still', !pulses(step));
        // As a step starts, scroll the dialog so the target sits below the
        // docked card rather than under it (or past the bottom edge). Keep
        // checking for a moment: the dialog and card are still settling.
        const stepKey = (T.chapter && T.chapter.id) + ':' + T.idx;
        if (T.dockScrolledFor !== stepKey) { T.dockScrolledFor = stepKey; T.dockScrollUntil = performance.now() + 800; }
        if (performance.now() < T.dockScrollUntil) {
          // Scroll whatever actually scrolls (a dialog's body, under a fixed
          // footer), keeping the target between the docked card and the
          // bottom of that scroller.
          let scroller = target.parentElement;
          while (scroller && scroller !== modal.parentElement) {
            const oy = getComputedStyle(scroller).overflowY;
            if ((oy === 'auto' || oy === 'scroll') && scroller.scrollHeight > scroller.clientHeight) break;
            scroller = scroller.parentElement;
          }
          if (!scroller || scroller === modal.parentElement) scroller = modal;
          // A field's label belongs with it: bring both into view.
          const label = target.id && modal.querySelector(`label[for="${CSS.escape(target.id)}"]`);
          const tb = target.getBoundingClientRect(), lb = label && label.getBoundingClientRect();
          const tr = lb && lb.height && lb.top < tb.top && tb.top - lb.top < 120
            ? { top: lb.top, bottom: tb.bottom } : tb;
          const sr = scroller.getBoundingClientRect();
          const clearTop = Math.max(dock.getBoundingClientRect().bottom, sr.top) + 12;
          const clearBottom = Math.min(sr.bottom, modal.getBoundingClientRect().bottom) - 12;
          if (tr.top < clearTop) scroller.scrollTop -= clearTop - tr.top;
          else if (tr.bottom > clearBottom) scroller.scrollTop += Math.min(tr.bottom - clearBottom, tr.top - clearTop);
        }
        const r = target.getBoundingClientRect(), d = modal.getBoundingClientRect();
        const pad = step.padding != null ? step.padding : 4;
        setBox(dockRing, {
          left: r.left - d.left - modal.clientLeft + modal.scrollLeft - pad,
          top: r.top - d.top - modal.clientTop + modal.scrollTop - pad,
          width: r.width + pad * 2, height: r.height + pad * 2,
        }, '_box');
        trackMissing(false);
      } else {
        dockRing.remove();
        trackMissing(!!step.anchor && !target);
      }
      return;
    }

    if (dock.isConnected) { dock.remove(); dockRing.remove(); }
    const showRoot = T.phase === 'step' || T.phase === 'done' || T.phase === 'finished' || T.phase === 'map' || T.phase === 'offer';
    root.classList.toggle('hidden', !showRoot);
    if (!showRoot) return;
    if (T.cardHost !== card) { T.cardHost = card; renderCard(true); }

    if (T.phase !== 'step') {
      spot.classList.add('none');
      drawAlso(null);
      revealFor(null);
      if (T.phase === 'map') { card.style.display = 'none'; return; }
      card.style.display = '';
      placeCard(null, { placement: 'center' });
      return;
    }
    card.style.display = '';
    drawAlso(step);
    revealFor(step);
    const target = currentTarget(step);
    const targetKey = target ? resolve(step.anchor) : null;
    if (targetKey && targetKey !== T.lastTarget) {
      // A step whose target moves on (the next empty row, say) brings it into
      // view, once the board's re-render has put its own scroll position back.
      const first = !T.lastTarget;
      T.lastTarget = targetKey;
      if (!first && !step.noScroll) {
        setTimeout(() => {
          const t = currentTarget(step);
          if (!t || T.steps[T.idx] !== step) return;
          const b = t.getBoundingClientRect();
          const also = inViewToo(step, t);
          if (!onScreen(t) || also.some(n => !onScreen(n))) bringIntoView(t, true, also);
        }, 150);
      }
    }
    // For the first second of a step the board may still be redrawing and
    // putting its own scroll back: keep what the step needs in view.
    if (target && !step.noScroll && performance.now() - T.stepStarted < 1000 && performance.now() - (T.lastViewFix || 0) > 250) {
      const also = inViewToo(step, target);
      if (!onScreen(target) || also.some(n => !onScreen(n))) { T.lastViewFix = performance.now(); bringIntoView(target, false, also); }
    }
    if (target) {
      const pad = step.padding != null ? step.padding : 6;
      const r = padRect(target.getBoundingClientRect(), pad);
      if (r.height < 14) { r.top -= (14 - r.height) / 2; r.height = 14; r.bottom = r.top + 14; }
      spot.classList.remove('none');
      spot.classList.toggle('no-dim', step.dim === false || !!step.allowOutside);
      spot.classList.toggle('still', !pulses(step));
      setBox(spot, r, '_box');
      spot.style.borderRadius = Math.min(14, r.height / 2) + 'px';
      T.lastSpot = r;
      // `keepClear`: place the card beside this ancestor of the target (say,
      // the whole project card) so it doesn't cover what the step is about.
      const clear = step.keepClear && target.closest(step.keepClear);
      // `keepVisible`: other things the step's words point at (the todo you
      // just finished, say), which the card mustn't hide either.
      const shown = step.keepVisible ? $$(resolve(step.keepVisible)).map(n => padRect(n.getBoundingClientRect(), 4)) : [];
      placeCard([r, ...(clear ? [padRect(clear.getBoundingClientRect(), 4)] : []), ...openUiRects(), ...shown], step);
      trackMissing(false);
    } else {
      spot.classList.add('none');
      T.lastSpot = null;
      const open = openUiRects();
      placeCard(open.length ? open : null, { placement: step.placement === 'corner' ? 'corner' : (open.length ? null : 'center') });
      trackMissing(!!step.anchor);
    }
  }

  // `also`: more things the step asks you to act on (every row name while
  // editing rows, say). Each gets its own pulsing ring, without the dimming,
  // drawn just inside its edge so it can't cover the controls beside it.
  const alsoRings = [];
  function drawAlso(step) {
    const nodes = step && step.also ? $$(resolve(step.also)) : [];
    let n = 0;
    for (const node of nodes) {
      const b = node.getBoundingClientRect();
      if (!b.width || !b.height || b.top < topClear() - 12 || b.bottom > innerHeight) continue;   // not under the top bar
      let ring = alsoRings[n];
      if (!ring) { ring = alsoRings[n] = h('div', { class: 'tut-ring' }); root.appendChild(ring); }
      ring.style.display = '';
      ring.classList.toggle('still', !pulses(step));
      const r = padRect(b, 0);   // on the control's own edge: never over its neighbours
      setBox(ring, r, '_box');
      ring.style.borderRadius = Math.min(12, r.height / 2) + 'px';
      n++;
    }
    for (let i = n; i < alsoRings.length; i++) alsoRings[i].style.display = 'none';
  }

  // `reveal`: keep the hover controls of the target's todo showing.
  let revealed = null;
  function revealFor(step) {
    const t = step && step.reveal ? currentTarget(step) : null;
    const todo = t && t.closest('.todo');
    if (todo === revealed) return;
    if (revealed) revealed.classList.remove('tut-reveal');
    revealed = todo || null;
    if (revealed) revealed.classList.add('tut-reveal');
  }

  function trackMissing(isMissing) {
    if (!isMissing) {
      T.missingSince = 0;
      if (T.missing) { T.missing = false; renderCard(true); }
      return;
    }
    if (!T.missingSince) T.missingSince = performance.now();
    if (!T.missing && performance.now() - T.missingSince > MISSING_MS) {
      T.missing = true;
      note('targetMissing', { chapter: T.chapter && T.chapter.id, step: T.steps[T.idx] && T.steps[T.idx].id });
      renderCard(true);
    }
  }

  function loop() {
    cancelAnimationFrame(T.raf);
    const frame = () => {
      if (T.phase === 'idle') return;
      layout();
      T.raf = requestAnimationFrame(frame);
    };
    T.raf = requestAnimationFrame(frame);
    clearInterval(T.poll);
    T.poll = setInterval(check, 250);
  }

  // ---------------------------------------------------------------------
  // The card
  // ---------------------------------------------------------------------
  const GLYPHS = {
    click: '<svg viewBox="0 0 20 20" fill="currentColor"><path d="M6 2.5l9.5 7.2-4.1.6 2.4 4.9-2 1-2.4-4.9L6.6 14z"/></svg>',
    type: '<svg viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="1.6"><rect x="2" y="5" width="16" height="10" rx="2"/><path d="M5 8h1M8 8h1M11 8h1M14 8h1M6 12h8"/></svg>',
    drag: '<svg viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round"><path d="M10 2v16M2 10h16M10 2l-2.5 2.5M10 2l2.5 2.5M10 18l-2.5-2.5M10 18l2.5-2.5M2 10l2.5-2.5M2 10l2.5 2.5M18 10l-2.5-2.5M18 10l-2.5 2.5"/></svg>',
    hold: '<svg viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="1.6"><circle cx="10" cy="10" r="7"/><path d="M10 6v4l2.5 1.5"/></svg>',
    key: '<svg viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="1.6"><rect x="3" y="3" width="14" height="14" rx="3"/><path d="M8 13l2-6 2 6M8.7 11h2.6"/></svg>',
    look: '<svg viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="1.6"><path d="M1.5 10s3-6 8.5-6 8.5 6 8.5 6-3 6-8.5 6-8.5-6-8.5-6z"/><circle cx="10" cy="10" r="2.5"/></svg>',
  };
  const CURSOR = '<svg viewBox="0 0 26 26"><path d="M5 3l15 11-6.4 1 3.8 7.4-3 1.5-3.8-7.4L6 21z" fill="#fff" stroke="#111" stroke-width="1.4" stroke-linejoin="round"/></svg>';

  function chapterIndex(id) { return T.content.chapters.findIndex(c => c.id === id); }
  // The main run: every chapter but the ones that teach a single feature.
  function inMainRun(c) { return !c.feature && (!c.firstRun || T.setupAvailable); }
  function nextChapter() {
    if (T.chapter && T.chapter.feature) return null;
    const i = chapterIndex(T.chapter && T.chapter.id);
    return i >= 0 ? T.content.chapters.slice(i + 1).find(inMainRun) || null : null;
  }

  function renderCard(force) {
    const host = T.cardHost || card;
    const step = T.steps[T.idx];
    const words = T.phase === 'step' && step ? [step.title, step.body, step.doThis].map(x => resolve(x || '', true)).join('¦') : '';
    const key = [T.phase, T.chapter && T.chapter.id, T.idx, T.missing, T.showMe, T.menuOpen, host === dock, words, !!T.viaMore].join('|');
    if (!force && key === T.renderedKey) return;
    const entering = T.renderedKey.split('|').slice(0, 3).join('|') !== key.split('|').slice(0, 3).join('|');
    T.renderedKey = key;
    host.replaceChildren();
    host.classList.remove('centered');
    if (T.phase === 'step' && step) buildStep(host, step);
    else if (T.phase === 'done') buildChapterDone(host);
    else if (T.phase === 'finished') buildFinished(host);
    else if (T.phase === 'offer') buildOffer(host);
    if (entering && host === card && !reducedMotion) {
      card.classList.remove('enter'); void card.offsetWidth; card.classList.add('enter');
    }
  }

  function header(host, trailing, pips) {
    const head = h('div', { class: 'tut-head' },
      h('span', { class: 'tut-chapter' }, T.chapter ? T.chapter.title : 'Learn Agenda'),
      trailing ? h('span', { class: 'tut-count' }, trailing) : null,
      pips || null,
      h('span', { class: 'tut-spacer' }),
      h('button', {
        class: 'tut-icon-btn', type: 'button', 'data-tut': 'menu',
        'aria-label': T.menuOpen ? 'Keep going' : 'Tutorial menu', title: T.menuOpen ? 'Keep going' : 'Leave or skip',
        onclick: () => { T.menuOpen = !T.menuOpen; renderCard(true); },
      }, T.menuOpen ? '⌃' : '⋯'));
    host.append(head);
    if (T.menuOpen) {
      host.append(h('div', { class: 'tut-menu' },
        T.phase === 'step' ? h('button', { class: 'tut-btn', type: 'button', 'data-tut': 'skip-chapter', onclick: () => { T.menuOpen = false; finishChapter(true); } }, 'Skip chapter') : null,
        h('button', { class: 'tut-btn', type: 'button', 'data-tut': 'chapters', onclick: () => { T.menuOpen = false; openMap(); } }, 'Chapters'),
        h('button', { class: 'tut-btn danger', type: 'button', 'data-tut': 'exit', onclick: () => { T.menuOpen = false; exitTutorial(); } }, 'Exit tutorial')));
    }
  }

  // A step the learner already passed and came back to: Next moves on
  // without doing it again.
  function revisited() { return T.idx < T.reached; }

  function buildStep(host, step) {
    // `countIf`: a step that only runs on some boards (effort points on, say)
    // counts toward "3 / 9" only there, so the count never jumps a number.
    const counted = T.steps.map((s, i) => i === T.idx || !s.countIf || evalJs(s.countIf));
    const n = counted.filter(Boolean).length;
    const at = counted.slice(0, T.idx).filter(Boolean).length;
    header(host, `${at + 1} / ${n}`);
    host.append(h('div', { class: 'tut-progress' }, h('i', { style: `width:${Math.round((at / n) * 100)}%` })));
    host.append(h('h3', { class: 'tut-title', 'data-tut-step': step.id, html: resolve(step.title, true) }));
    host.append(h('p', { class: 'tut-body', html: resolve(step.body, true) }));
    if (step.completeOn) {
      const kind = (step.show && step.show.do) || 'click';
      const glyph = { click: 'click', type: 'type', drag: 'drag', hold: 'hold', key: 'key', look: 'look' }[kind] || 'click';
      host.append(h('div', { class: T.hold ? 'tut-do' : 'tut-do waiting', 'data-tut': 'do' },
        h('span', { class: 'glyph', html: GLYPHS[glyph] }),
        h('span', { html: T.viaMore ? 'Click <b>…</b> at the top right to show the buttons' : resolve(step.doThis || 'Try it', true) })));
    }
    if (T.missing) {
      host.append(h('div', { class: 'tut-missing', 'data-tut': 'missing' },
        step.missingHint ? resolve(step.missingHint, true) : "Can't see it right now. It may be scrolled out of view; or skip this step."));
    }
    host.append(h('div', { class: 'tut-foot' },
      T.idx > 0 ? h('button', { class: 'tut-btn quiet', type: 'button', 'data-tut': 'back', onclick: back }, 'Back') : null,
      h('span', { class: 'tut-spacer' }),
      step.completeOn && step.show && T.showMe && host === card
        ? h('button', { class: 'tut-btn showme', type: 'button', 'data-tut': 'showme', onclick: playShowMe }, 'Show me') : null,
      step.completeOn && !revisited()
        ? h('button', { class: 'tut-btn quiet', type: 'button', 'data-tut': 'skip', onclick: () => next('skipped') }, 'Skip step')
        : h('button', { class: 'tut-btn primary', type: 'button', 'data-tut': 'next', onclick: () => next('next') }, T.idx === n - 1 ? 'Finish' : 'Next')));
  }

  function burst(host) {
    if (reducedMotion) return null;
    const colors = ['var(--accent)', 'var(--green)', 'var(--running-color)', 'var(--inprogress-color)', 'var(--review-color)'];
    const b = h('div', { class: 'tut-burst', 'aria-hidden': 'true' });
    for (let i = 0; i < 22; i++) {
      const a = (Math.PI * 2 * i) / 22 + Math.random() * 0.3;
      const d = 70 + Math.random() * 70;
      const p = h('i', { style: `background:${colors[i % colors.length]};--dx:${Math.cos(a) * d}px;--dy:${Math.sin(a) * d - 30}px;--rot:${Math.round(Math.random() * 540)}deg;animation-delay:${Math.random() * 120}ms` });
      b.append(p);
    }
    host.append(b);
    return b;
  }

  function buildChapterDone(host) {
    host.classList.add('centered');
    const following = nextChapter();
    header(host, null);
    host.append(h('div', { class: 'tut-center', 'data-tut': 'chapter-done' },
      h('div', { class: 'tut-seal' }, '✓'),
      h('h3', { class: 'tut-title' }, `${T.chapter.title}: done`),
      h('p', { class: 'tut-body', html: T.chapter.wrapUp || 'Nicely done.' }),
      following ? h('p', { class: 'tut-next' }, h('b', {}, `Next: ${following.title}. `), following.summary) : null));
    burst(host);
    host.append(h('div', { class: 'tut-foot' },
      h('button', { class: 'tut-btn quiet', type: 'button', 'data-tut': 'chapters', onclick: openMap }, 'Chapters'),
      h('span', { class: 'tut-spacer' }),
      following ? h('button', { class: 'tut-btn', type: 'button', 'data-tut': 'stop', onclick: () => exitTutorial() }, 'Stop here') : null,
      h('button', { class: 'tut-btn primary', type: 'button', 'data-tut': 'continue', onclick: continueOn }, following ? 'Continue' : 'Finish')));
  }

  function buildFinished(host) {
    host.classList.add('centered');
    T.chapter = null;
    header(host, null);
    host.append(h('div', { class: 'tut-center', 'data-tut': 'finished' },
      h('div', { class: 'tut-seal' }, '★'),
      h('h3', { class: 'tut-title' }, "You've finished Learn Agenda"),
      h('p', { class: 'tut-body', html: T.content.finale || 'You know your way around. Replay any chapter from Settings › Learn Agenda.' })));
    burst(host);
    host.append(h('div', { class: 'tut-foot' },
      h('button', { class: 'tut-btn quiet', type: 'button', 'data-tut': 'chapters', onclick: openMap }, 'Chapters'),
      h('span', { class: 'tut-spacer' }),
      h('button', { class: 'tut-btn primary', type: 'button', 'data-tut': 'continue', onclick: () => exitTutorial() }, 'Done')));
  }

  function buildOffer(host) {
    host.classList.add('centered');
    const o = T.content.offer || {};
    host.append(h('div', { class: 'tut-head' }, h('span', { class: 'tut-chapter' }, 'Learn Agenda')));
    host.append(h('h3', { class: 'tut-title' }, o.title || "Let's set up your board"));
    host.append(h('p', { class: 'tut-body', html: o.body || '' }));
    host.append(h('div', { class: 'tut-foot' },
      h('button', { class: 'tut-btn quiet', type: 'button', 'data-tut': 'not-now', onclick: () => closeOffer(false) }, o.later || 'Not now'),
      h('span', { class: 'tut-spacer' }),
      h('button', { class: 'tut-btn primary', type: 'button', 'data-tut': 'start', onclick: () => {
        closeOffer(true);
        const first = T.content.chapters[0];
        if (first) runChapter(first.id, 0);
      } }, o.start || "Let's go")));
  }

  // ---------------------------------------------------------------------
  // "Show me": a ghost pointer acts the step out
  // ---------------------------------------------------------------------
  function centerOf(el) {
    const r = el.getBoundingClientRect();
    return { x: r.left + r.width / 2, y: r.top + r.height / 2, r };
  }
  function moveGhost(g, p) { g.style.transform = `translate(${p.x - 5}px, ${p.y - 3}px)`; }
  function ripple(p) {
    const rp = h('div', { class: 'tut-ripple', 'data-tutorial-ui': '', style: `left:${p.x}px;top:${p.y}px` });
    document.body.appendChild(rp);
    setTimeout(() => rp.remove(), 700);
  }

  async function playShowMe() {
    const step = T.steps[T.idx];
    const show = step && step.show;
    if (!show || T.playing) return;
    T.playing = true;
    note('showMe', { step: step.id });
    const ghost = h('div', { class: 'tut-ghost', 'data-tutorial-ui': '', html: CURSOR });
    document.body.appendChild(ghost);
    const start = centerOf(card);
    ghost.style.transition = 'none';
    moveGhost(ghost, start);
    void ghost.offsetWidth;
    ghost.style.transition = '';
    const at = $(show.at || step.anchor);
    try {
      if (show.do === 'key') {
        const p = at ? centerOf(at) : { x: innerWidth / 2, y: innerHeight / 2 };
        ghost.remove();
        const b = h('div', { class: 'tut-bubble', 'data-tutorial-ui': '', style: `left:${p.x}px;top:${p.y}px` }, show.text || 'Type');
        document.body.appendChild(b);
        await sleep(1800); b.remove();
      } else if (show.do === 'drag') {
        const from = $(show.from), to = $(show.to);
        if (from && to) {
          const a = centerOf(from), b = centerOf(to);
          moveGhost(ghost, a); await sleep(950);
          ghost.classList.add('press');
          const clone = from.cloneNode(true);
          const item = h('div', { class: 'tut-ghost-item', 'data-tutorial-ui': '', style: `left:${a.r.left}px;top:${a.r.top}px;width:${a.r.width}px;height:${Math.min(a.r.height, 60)}px` }, clone);
          document.body.appendChild(item);
          await sleep(250);
          const dx = b.x - a.x, dy = (show.toEdge === 'top' ? b.r.top + 6 : b.y) - a.y;
          item.style.transform = `translate(${dx}px, ${dy}px)`;
          moveGhost(ghost, { x: a.x + dx, y: a.y + dy });
          await sleep(1000);
          ghost.classList.remove('press'); ripple({ x: a.x + dx, y: a.y + dy });
          item.style.opacity = '0';
          await sleep(450); item.remove();
        }
      } else if (at) {
        const p = centerOf(at);
        moveGhost(ghost, p); await sleep(950);
        ghost.classList.add('press'); ripple(p);
        if (show.do === 'hold') { await sleep(300); ripple(p); await sleep(300); ripple(p); }
        if (show.do === 'type' && show.text) {
          const b = h('div', { class: 'tut-bubble', 'data-tutorial-ui': '', style: `left:${p.x}px;top:${p.y}px` }, '');
          document.body.appendChild(b);
          for (const ch of show.text) { b.textContent += ch; await sleep(55); }
          await sleep(900); b.remove();
        }
        await sleep(300); ghost.classList.remove('press');
        await sleep(350);
      }
    } finally {
      ghost.style.opacity = '0';
      setTimeout(() => ghost.remove(), 300);
      T.playing = false;
    }
  }

  // ---------------------------------------------------------------------
  // Input: nudges and keys
  // ---------------------------------------------------------------------
  let lastNudge = 0;
  function onPointerDown(e) {
    if (T.phase !== 'step' || isTutorialUI(e.target)) return;
    const step = T.steps[T.idx];
    if (!step || !step.completeOn || step.allowOutside || !T.lastSpot || topModal()) return;
    const r = T.lastSpot;
    const inside = e.clientX >= r.left && e.clientX <= r.left + r.width && e.clientY >= r.top && e.clientY <= r.top + r.height;
    if (inside || performance.now() - lastNudge < 600) return;
    lastNudge = performance.now();
    if (reducedMotion) return;
    spot.classList.remove('nudge'); card.classList.remove('shake');
    void spot.offsetWidth;
    spot.classList.add('nudge'); card.classList.add('shake');
    setTimeout(() => { spot.classList.remove('nudge'); card.classList.remove('shake'); }, 500);
  }

  function onKeyDown(e) {
    if (e.metaKey || e.ctrlKey || e.altKey || editable(e.target) || topModal()) return;
    if (T.phase === 'step') {
      const step = T.steps[T.idx];
      if ((!step.completeOn || revisited()) && (e.key === 'Enter' || e.key === 'ArrowRight')) { e.preventDefault(); next('next'); }
      else if (e.key === 'ArrowLeft' && T.idx > 0) { e.preventDefault(); back(); }
    } else if ((T.phase === 'done' || T.phase === 'finished') && e.key === 'Enter') {
      e.preventDefault();
      if (T.phase === 'done') continueOn(); else exitTutorial();
    }
  }

  // ---------------------------------------------------------------------
  // Running chapters
  // ---------------------------------------------------------------------
  function closeBoardOverlays() {
    for (const d of document.querySelectorAll('dialog[open]')) { try { d.close(); } catch (_e) { /* ignore */ } }
    const clickIfOpen = (paneSel, btnSel) => {
      const pane = document.querySelector(paneSel);
      if (pane && !pane.classList.contains('hidden')) document.querySelector(btnSel)?.click();
    };
    clickIfOpen('#settings-pane', '#settings-close');
    clickIfOpen('#search-pane', '#search-close');
    clickIfOpen('#pulse-popover', '#pulse-close');
    clickIfOpen('#activity-popover', '#activity-close');
    if (typeof rowsEditor !== 'undefined' && rowsEditor.open && typeof closeRowsEditor === 'function') closeRowsEditor(false);
    const sp = document.getElementById('status-picker-backdrop');
    if (sp && sp.style.display === 'block') sp.click();
    const s = boardState();
    if (s && s.completedView && typeof setCompletedView === 'function') setCompletedView(false);
  }

  /** "PATCH /api/todos/{made:todo1} {…}": a change the tutorial makes itself (demos). */
  async function callApi(spec) {
    const m = resolve(spec).match(/^(\S+)\s+(\S+)(?:\s+(\{.*\}))?$/);
    if (!m || m[2].includes('__missing__') || typeof window.api !== 'function') return;
    await window.api(m[1].toUpperCase(), m[2], m[3] ? JSON.parse(m[3]) : undefined);
    if (typeof reload === 'function') await reload();
  }

  /** Undo whatever a chapter's demos left behind (chapter.cleanup). */
  async function cleanupChapter(chapter) {
    for (const spec of [].concat((chapter && chapter.cleanup) || [])) {
      try { await callApi(spec); } catch (err) { note('cleanupFailed', { spec, error: String(err) }); }
    }
  }

  async function runOnStart(step) {
    for (const action of [].concat(step.onStart || [])) {
      const [verb, ...rest] = action.split(':');
      const arg = rest.join(':');
      try {
        if (verb === 'close') closeBoardOverlays();
        else if (verb === 'blur') { if (document.activeElement && document.activeElement.blur) document.activeElement.blur(); }
        else if (verb === 'focus') {
          // The ring says "type here", so typing should land here, not in
          // whatever box the last step left focused.
          await sleep(30);
          const t = $(arg || step.anchor);
          if (t && typeof t.focus === 'function') t.focus({ preventScroll: true });
        }
        else if (verb === 'zoom') {
          const i = typeof BOARD_ZOOM_STEPS !== 'undefined' ? BOARD_ZOOM_STEPS.indexOf(Number(arg)) : -1;
          if (i >= 0 && typeof setBoardZoomIndex === 'function') setBoardZoomIndex(i, 0, 'tutorial');
        }
        else if (verb === 'rows') { if (typeof rowsEditor !== 'undefined' && !rowsEditor.open) await openRowsEditor(); }
        else if (verb === 'norows') { if (typeof rowsEditor !== 'undefined' && rowsEditor.open) closeRowsEditor(false); }
        else if (verb === 'mark') {
          const [name, ...css] = arg.split('=');
          T.marks[name] = $$(css.join('=')).length;
        }
        else if (verb === 'api') await callApi(arg);
        else if (verb === 'click') {
          // Open what the step teaches the way its own button does, even a
          // button the page hides (the Mac app hides some header buttons).
          const target = document.querySelector(resolve(arg));
          if (target) target.click();
        }
        else if (verb === 'top') window.scrollTo({ top: 0, behavior: 'auto' });
        else if (verb === 'scroll') {
          await sleep(30);
          const target = $(arg);
          if (target) bringIntoView(target, false);
        }
        else if (verb === 'settings') {
          const pane = document.getElementById('settings-pane');
          if (pane && pane.classList.contains('hidden')) document.getElementById('settings-btn')?.click();
        } else if (verb === 'collapse' || verb === 'expand') {
          const s = boardState(), id = resolve(arg);
          if (s && s.subtodosExpanded) {
            if (verb === 'expand') s.subtodosExpanded.add(id); else s.subtodosExpanded.delete(id);
            if (typeof saveExpandedSubtodos === 'function') saveExpandedSubtodos();
            if (typeof render === 'function') render();
          }
        } else if (verb === 'later') {
          const s = boardState(), id = resolve(arg);
          if (s && s.laterOpen) {
            s.laterOpen.delete(id);
            if (typeof saveOpenLater === 'function') saveOpenLater();
            if (typeof render === 'function') render();
          }
        }
      } catch (err) { note('onStartFailed', { action, error: String(err) }); }
    }
    if (step.anchor && !step.noScroll) {
      await sleep(60);
      const target = $(step.anchor);
      if (target) {
        const also = inViewToo(step, target);
        if (!onScreen(target) || also.some(n => !onScreen(n))) bringIntoView(target, true, also);
      }
    }
  }

  async function enterStep(i, dir) {
    clearTimeout(T.idleTimer);
    T.idx = i;
    T.phase = 'step';
    T.missing = false; T.missingSince = 0; T.showMe = false; T.menuOpen = false; T.lastTarget = null;
    T.stepStarted = performance.now();
    T.entering = true;   // until onStart and `when` have run; the step isn't shown yet
    T.hold = false;
    const step = T.steps[i];
    T.progress.current = { chapter: T.chapter.id, step: step.id };
    saveProgress();
    note('step', { chapter: T.chapter.id, step: step.id });
    await runOnStart(step);
    if (T.idx !== i || T.phase !== 'step') return;
    if (step.when && !evalJs(step.when)) {
      note('stepSkipped', { step: step.id, reason: 'when' });
      // Going back past a step that doesn't apply keeps going back, or Back
      // would land on the step it just left.
      if (dir === 'back' && i > 0) return enterStep(i - 1, 'back');
      return advanceFrom(i, 'when');
    }
    T.entering = false;
    T.stepStarted = performance.now();
    // A step the learner already passed (they came back to it) whose state
    // condition still holds would complete at once and bounce them forward.
    // Hold it until they press Next, or undo and redo the action.
    T.hold = i < T.reached && stepDone(step);
    T.reached = Math.max(T.reached, i);
    renderCard(true);
    if (step.completeOn && step.show) {
      T.idleTimer = setTimeout(() => { if (T.phase === 'step' && T.idx === i) { T.showMe = true; renderCard(true); } }, IDLE_HINT_MS);
    }
  }

  function advanceFrom(i, how) {
    if (i + 1 < T.steps.length) return enterStep(i + 1);
    return finishChapter(false, how);
  }

  async function succeed() {
    T.advancing = true;
    const i = T.idx, step = T.steps[i];
    note('stepDone', { step: step.id, how: 'done' });
    spot.classList.add('done');
    dockRing.classList.add('done');
    await sleep(reducedMotion ? 150 : 520);
    spot.classList.remove('done');
    dockRing.classList.remove('done');
    T.advancing = false;
    if (T.phase === 'step' && T.idx === i) await advanceFrom(i, 'done');
  }

  function next(how) {
    if (T.phase !== 'step' || T.advancing) return;
    note('stepDone', { step: T.steps[T.idx].id, how });
    advanceFrom(T.idx, how);
  }
  function back() {
    if (T.phase !== 'step' || T.idx === 0) return;
    enterStep(T.idx - 1, 'back');
  }

  function finishChapter(skipped) {
    clearTimeout(T.idleTimer);
    cleanupChapter(T.chapter);
    const id = T.chapter.id;
    if (T.chapter.firstRun) T.setupAvailable = false;   // replays skip setup
    note('chapterDone', { chapter: id, skipped: !!skipped });
    if (!skipped && !T.progress.completed.includes(id)) T.progress.completed.push(id);
    T.progress.current = null;
    saveProgress();
    // A feature's chapter ends on its own "done" card, not the Learn Agenda finale.
    T.phase = nextChapter() || T.chapter.feature ? 'done' : 'finished';
    closeBoardOverlays();
    renderCard(true);
  }

  function continueOn() {
    const following = nextChapter();
    if (T.chapter && T.chapter.feature) exitTutorial();
    else if (following) runChapter(following.id, 0);
    else { T.phase = 'finished'; renderCard(true); }
  }

  function runChapter(id, stepIndex) {
    const chapter = T.content.chapters.find(c => c.id === id);
    if (!chapter) { note('unknownChapter', { id }); return; }
    hideMap();
    const resuming = T.progress.current && T.progress.current.chapter === id && stepIndex > 0;
    if (T.chapter && T.chapter !== chapter) cleanupChapter(T.chapter);
    T.chapter = chapter;
    T.steps = chapter.steps.slice();
    if (!resuming) T.made = { todo: [], project: [] };
    T.marks = {};
    T.reached = 0;
    note('chapter', { chapter: id });
    closeBoardOverlays();
    loop();
    enterStep(Math.max(0, Math.min(stepIndex || 0, T.steps.length - 1)));
  }

  function startChapter(id) { runChapter(id, 0); }

  function exitTutorial() {
    clearTimeout(T.idleTimer);
    note('exit', {});
    T.progress.current = null;
    saveProgress();
    T.phase = 'idle';
    cancelAnimationFrame(T.raf);
    clearInterval(T.poll);
    hideMap();
    if (dock) { dock.remove(); dockRing.remove(); }
    if (root) root.classList.add('hidden');
    cleanupChapter(T.chapter);
    T.chapter = null;
  }

  function toastSafe(msg) { if (typeof toast === 'function') toast(msg); }

  // ---------------------------------------------------------------------
  // The chapter map and the first-run offer
  // ---------------------------------------------------------------------
  let mapEl = null;
  function hideMap() {
    if (mapEl) { mapEl.remove(); mapEl = null; }
    if (scrim) { scrim.remove(); scrim = null; }
  }

  function openMap() {
    ensureRoot();
    hideMap();
    if (T.phase === 'step' || T.phase === 'done' || T.phase === 'finished') {
      T.phase = 'map';
    } else {
      T.phase = 'map';
    }
    clearTimeout(T.idleTimer);
    loop();
    const chapters = T.content.chapters.filter(inMainRun);
    const firstOpen = chapters.find(c => !T.progress.completed.includes(c.id));
    const canStart = true;
    scrim = h('div', { class: 'tut-scrim', 'data-tutorial-ui': '', onclick: closeMap });
    const tiles = chapters.map((c, i) => {
      const done = T.progress.completed.includes(c.id);
      return h('button', {
        class: 'tut-tile' + (done ? ' done' : c === firstOpen ? ' next' : ''), type: 'button',
        'data-tut-chapter': c.id, disabled: !canStart,
        onclick: () => startChapter(c.id),
      },
      h('span', { class: 'num' }, done ? '✓' : String(i + 1)),
      h('strong', {}, c.title),
      h('span', { class: 'sum' }, c.summary));
    });
    const resume = T.progress.current && chapters.find(c => c.id === T.progress.current.chapter);
    mapEl = shield(h('div', { class: 'tut-map', role: 'dialog', 'aria-label': 'Learn Agenda', 'data-tutorial-ui': '' },
      h('div', { class: 'tut-head' },
        h('span', { class: 'tut-chapter' }, 'Learn Agenda'),
        h('span', { class: 'tut-spacer' }),
        h('button', { class: 'tut-icon-btn', type: 'button', 'aria-label': 'Close', 'data-tut': 'map-close', onclick: closeMap }, '✕')),
      h('h2', {}, T.content.mapTitle || 'Learn by doing'),
      h('p', { class: 'sub', html: T.content.mapIntro || '' }),
      h('div', { class: 'tut-tiles' }, tiles),
      h('div', { class: 'tut-foot' },
        h('span', { class: 'tut-count' }, `${chapters.filter(c => T.progress.completed.includes(c.id)).length} of ${chapters.length} done`),
        h('span', { class: 'tut-spacer' }),
        resume && canStart ? h('button', { class: 'tut-btn', type: 'button', 'data-tut': 'resume', onclick: () => startChapter(resume.id) }, `Resume: ${resume.title}`) : null,
        canStart ? h('button', { class: 'tut-btn primary', type: 'button', 'data-tut': 'start-all', onclick: () => startChapter((firstOpen || chapters[0]).id) },
          !firstOpen ? 'Start over' : chapters.some(c => T.progress.completed.includes(c.id)) ? 'Continue' : 'Start from the beginning') : null)));
    shield(scrim);
    document.body.append(scrim, mapEl);
    requestAnimationFrame(() => scrim && scrim.classList.add('show'));
    note('map', {});
  }

  function closeMap() {
    hideMap();
    if (T.phase === 'map') {
      T.phase = 'idle';
      if (root) root.classList.add('hidden');
    }
  }

  function showOffer() {
    ensureRoot();
    T.phase = 'offer';
    scrim = h('div', { class: 'tut-scrim', 'data-tutorial-ui': '' });
    document.body.insertBefore(scrim, root);
    requestAnimationFrame(() => scrim && scrim.classList.add('show'));
    loop();
    renderCard(true);
    note('offer', {});
  }

  function closeOffer(accepted) {
    if (scrim) { scrim.remove(); scrim = null; }
    T.phase = 'idle';
    if (root) root.classList.add('hidden');
    note('offerClosed', { accepted });
    if (!accepted) T.setupAvailable = false;
    if (typeof finishOnboarding === 'function') finishOnboarding();
  }

  // ---------------------------------------------------------------------
  // Boot
  // ---------------------------------------------------------------------
  async function boot() {
    ensureRoot();
    try {
      const content = await fetch(CONTENT_URL, { cache: 'no-cache' }).then(r => r.json());
      T.content = content && Array.isArray(content.chapters) ? content : { chapters: [] };
    } catch (err) {
      note('bootFailed', { error: String(err) });
    }
    await loadProgress();
    hookApi();
    T.booted = true;
    note('boot', {});
  }

  async function boardLoaded(settings) {
    if (!T.booting) T.booting = boot();
    await T.booting;
    if (settings && settings.onboarding_pending) T.setupAvailable = true;
    if (T.started) return;
    T.started = true;
    // The first-run offer is still unanswered, so this is a new board: any
    // stored progress belongs to an older one (web storage outlives the data
    // folder) and would resume a chapter whose todos no longer exist.
    if (settings && settings.onboarding_pending && (T.progress.current || T.progress.completed.length)) {
      T.progress.completed = []; T.progress.current = null; T.made = { todo: [], project: [] };
      saveProgress();
    }

    const params = new URLSearchParams(location.search);
    const want = params.get('tutorial');
    if (params.has('tutorial')) {
      params.delete('tutorial');
      const q = params.toString();
      history.replaceState(null, '', location.pathname + (q ? '?' + q : '') + location.hash);
    }
    if (want === 'map') return openMap();
    // ?tutorial=none: don't resume a chapter this browser left unfinished (a
    // dev board on a reused address, say). A brand-new board still gets its
    // first-run offer below.
    if (want === 'none') {
      T.progress.current = null; T.made = { todo: [], project: [] };
      saveProgress();
    }
    if (want && T.content.chapters.some(c => c.id === want)) return runChapter(want, 0);

    // A reload in the middle of a chapter picks up at the same step.
    const cur = T.progress.current;
    const ch = cur && T.content.chapters.find(c => c.id === cur.chapter);
    if (ch) {
      const i = Math.max(0, ch.steps.findIndex(s => s.id === cur.step));
      return runChapter(ch.id, i);
    }
    if (settings && settings.onboarding_pending && !T.offered && T.content.chapters.length) {
      T.offered = true;
      return showOffer();
    }
  }

  window.Tutorial = {
    boardLoaded: (settings) => { boardLoaded(settings).catch(err => note('error', { error: String(err) })); },
    openMap: () => {
      if (!T.booting) T.booting = boot();
      T.booting.then(openMap);
    },
    startChapter: (id) => {
      if (!T.booting) T.booting = boot();
      T.booting.then(() => { ensureRoot(); runChapter(id, 0); });
    },
    emit: (name, param) => { if (T.phase === 'step') record({ kind: 'event', name: String(name), param }); },
  };

  // For the walkthrough test (tests/browser/tutorial_walkthrough.mjs).
  window.__tutorial = {
    snapshot: () => {
      const step = T.steps[T.idx];
      return {
        phase: T.phase === 'step' && T.entering ? 'entering' : T.phase, made: { todo: T.made.todo.slice(), project: T.made.project.slice() },
        chapter: T.chapter && T.chapter.id, step: T.phase === 'step' && step ? step.id : null,
        index: T.idx, total: T.steps.length, missing: T.missing, showMe: T.showMe,
        waiting: !!(step && step.completeOn), hold: T.hold, docked: T.cardHost === dock && !!dock.isConnected,
        completed: T.progress.completed.slice(),
      };
    },
    // For tests: what the floating card covers right now that the step needs
    // (its target, or something open over the board). Empty when clear.
    covers: () => {
      const step = T.steps[T.idx];
      if (T.phase !== 'step' || !step || !step.completeOn) return [];
      if (T.cardHost === dock && dock.isConnected) {
        // Docked on a dialog: the target must sit whole between the card and
        // the bottom of whatever scrolls it.
        const t = currentTarget(step);
        if (!t || !dock.parentNode.contains(t)) return [];
        const r = t.getBoundingClientRect(), d = dock.getBoundingClientRect();
        let sc = t.parentElement;
        while (sc && sc !== dock.parentNode && !/(auto|scroll)/.test(getComputedStyle(sc).overflowY)) sc = sc.parentElement;
        const bottom = (sc || dock.parentNode).getBoundingClientRect().bottom;
        const out = [];
        if (r.top < d.bottom - 1) out.push('target under the docked card');
        if (r.bottom > bottom + 1) out.push('target cut off by the dialog');
        return out;
      }
      if (T.cardHost !== card || card.style.display === 'none') return [];
      const c = card.getBoundingClientRect();
      const out = [];
      const t = currentTarget(step);
      if (t && overlap(c, t.getBoundingClientRect()) > 0) out.push('target ' + resolve(step.anchor));
      if (t && !t.closest('#topbar') && !step.noScroll && t.getBoundingClientRect().top < topClear() - 12) out.push('target under the top bar');
      for (const ring of alsoRings) {
        if (ring.style.display !== 'none' && ring.getBoundingClientRect().top < topClear() - 12) out.push('a ring over the top bar');
      }
      for (const sel of OPEN_UI) {
        for (const n of document.querySelectorAll(sel)) {
          if (t && (n === t || n.contains(t) || t.contains(n))) continue;
          const b = n.getBoundingClientRect();
          if (b.width && overlap(c, b) > 0) out.push(sel);
        }
      }
      return out;
    },
    log: () => T.log.slice(),
    records: () => T.records.map(r => ({ kind: r.kind, method: r.method, path: r.path, name: r.name, body: r.body, t: Math.round(r.t), since: Math.round(T.stepStarted) })),
    chapters: () => T.content.chapters.map(c => ({ id: c.id, feature: c.feature || null, steps: c.steps.map(s => s.id) })),
    resolve,
  };
})();
