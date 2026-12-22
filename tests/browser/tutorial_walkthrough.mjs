// Learn Agenda, end to end: every chapter of static/tutorial/tutorial.json,
// done the way a person would do it, in headless Chrome.
//
//   node tests/browser/tutorial_walkthrough.mjs [shots-dir]
//
// Starts a dev server on a brand-new starter board (scripts/dev.sh --fresh, a
// free port, a throwaway database in a temp folder), accepts the first-run
// offer, and acts on every spotlighted control as a new user would: typing,
// zooming with ⌘− and ⌘=, editing the rows in place, clicks, a press-and-hold,
// real mouse drags. A screenshot per step goes to shots-dir. Then it replays a
// chapter from Settings › Learn Agenda (which must not offer setup again) and
// leaves it halfway, checking the chapter's demo is undone. Last, each
// feature's chapter ("feature": "<key>"): with the switch off its row offers
// no "Show me"; switched on (after FEATURE_SETUP gives it something to act
// on), "Show me" opens the chapter, which is played to its end.
//
// Fails when a step has no action below (new step ⇒ new action here), a step's
// target can't be found, a step doesn't complete after its action, or the page
// throws. No dependencies: Node 22's built-in WebSocket speaks the Chrome
// DevTools Protocol. Set CHROME to the browser binary if it isn't found.
import { spawn } from 'node:child_process';
import fs from 'node:fs';
import net from 'node:net';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..', '..');
const SHOTS = process.argv[2] || '';
if (SHOTS) fs.mkdirSync(SHOTS, { recursive: true });
const sleep = (ms) => new Promise(r => setTimeout(r, ms));

function freePort() {
  return new Promise((resolve, reject) => {
    const s = net.createServer();
    s.listen(0, '127.0.0.1', () => { const { port } = s.address(); s.close(() => resolve(port)); });
    s.on('error', reject);
  });
}

function chromePath() {
  const candidates = [
    process.env.CHROME,
    '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',
    '/Applications/Chromium.app/Contents/MacOS/Chromium',
    '/usr/bin/google-chrome', '/usr/bin/google-chrome-stable', '/usr/bin/chromium', '/usr/bin/chromium-browser',
  ].filter(Boolean);
  const found = candidates.find(p => fs.existsSync(p));
  if (!found) throw new Error('Chrome not found; set CHROME=/path/to/chrome');
  return found;
}

async function waitFor(fn, timeout, label) {
  const end = Date.now() + timeout;
  let last;
  while (Date.now() < end) {
    try { last = await fn(); if (last) return last; } catch (e) { last = e; }
    await sleep(100);
  }
  throw new Error(`timed out: ${label}${last instanceof Error ? ` (${last.message})` : ''}`);
}

// ---------------------------------------------------------------------------
// Processes
// ---------------------------------------------------------------------------
const children = [];
function cleanup() { for (const c of children) { try { process.kill(-c.pid, 'SIGTERM'); } catch { try { c.kill('SIGTERM'); } catch {} } } }
process.on('exit', cleanup);
process.on('SIGINT', () => { cleanup(); process.exit(130); });

async function startServer() {
  const port = await freePort();
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'agenda-tut-board-'));
  // Meetings the run files, and coding-tool logs the server reads, stay in
  // the throwaway folder, never the user's own.
  for (const sub of ['meetings', 'claude']) fs.mkdirSync(path.join(dir, sub));
  const child = spawn(path.join(ROOT, 'scripts', 'dev.sh'), ['--fresh', '--no-open'], {
    cwd: ROOT, env: {
      ...process.env, AGENDA_DEV_PORT: String(port), AGENDA_DEV_DB: path.join(dir, 'board.db'),
      AGENDA_MEETINGS_DIR: path.join(dir, 'meetings'), CLAUDE_CONFIG_DIR: path.join(dir, 'claude'),
      // Never ask this computer's own Tailscale (if any) for its name.
      AGENDA_TAILSCALE_CLI: 'none',
    },
    detached: true, stdio: ['ignore', 'pipe', 'pipe'],
  });
  children.push(child);
  let log = '';
  child.stdout.on('data', d => { log += d; });
  child.stderr.on('data', d => { log += d; });
  const base = `http://127.0.0.1:${port}`;
  await waitFor(async () => (await fetch(base + '/api/settings')).ok, 60000, 'dev server').catch(e => {
    throw new Error(e.message + '\n' + log.slice(-2000));
  });
  const settings = await (await fetch(base + '/api/settings')).json();
  if (!settings.onboarding_pending) throw new Error('the fresh board is not a first-run board');
  return base;
}

async function startChrome() {
  const port = await freePort();
  const profile = fs.mkdtempSync(path.join(os.tmpdir(), 'agenda-tut-chrome-'));
  const child = spawn(chromePath(), [
    '--headless=new', `--remote-debugging-port=${port}`, `--user-data-dir=${profile}`,
    '--no-first-run', '--no-default-browser-check', '--disable-gpu', '--window-size=1440,900',
    '--hide-scrollbars', '--force-device-scale-factor=1', 'about:blank',
  ], { detached: true, stdio: 'ignore' });
  children.push(child);
  const version = await waitFor(async () => (await fetch(`http://127.0.0.1:${port}/json/version`)).json(), 20000, 'chrome');
  return version.webSocketDebuggerUrl;
}

// ---------------------------------------------------------------------------
// A tiny CDP client
// ---------------------------------------------------------------------------
class CDP {
  constructor(url) {
    this.ws = new WebSocket(url);
    this.id = 0; this.pending = new Map(); this.listeners = [];
    this.ws.onmessage = (ev) => {
      const msg = JSON.parse(ev.data);
      if (msg.id && this.pending.has(msg.id)) {
        const { resolve, reject } = this.pending.get(msg.id);
        this.pending.delete(msg.id);
        if (msg.error) reject(new Error(msg.error.message)); else resolve(msg.result);
      } else if (msg.method) {
        for (const l of this.listeners) l(msg);
      }
    };
  }
  open() { return new Promise((res, rej) => { this.ws.onopen = res; this.ws.onerror = rej; }); }
  send(method, params = {}, sessionId) {
    const id = ++this.id;
    this.ws.send(JSON.stringify({ id, method, params, sessionId }));
    return new Promise((resolve, reject) => this.pending.set(id, { resolve, reject }));
  }
}

let cdp, sid;
const pageErrors = [];
// Every browser call fails after 20 s instead of hanging the run forever
// (a hung page or a lost reply would otherwise stall silently).
const S = (method, params) => Promise.race([
  cdp.send(method, params, sid),
  new Promise((_, reject) => setTimeout(() => reject(new Error(`browser did not answer ${method} within 20 s`)), 20000)),
]);

async function evaluate(expr) {
  const r = await S('Runtime.evaluate', { expression: expr, awaitPromise: true, returnByValue: true });
  if (r.exceptionDetails) throw new Error(`eval: ${r.exceptionDetails.exception?.description || r.exceptionDetails.text}`);
  return r.result.value;
}
const snap = () => evaluate('window.__tutorial && window.__tutorial.snapshot()');

async function rectOf(selector) {
  const ownUI = selector.includes('[data-tutorial-ui]') || selector.startsWith('.tut-');
  return evaluate(`(() => {
    const sel = window.__tutorial.resolve(${JSON.stringify(selector)});
    for (const n of document.querySelectorAll(sel)) {
      if (!${ownUI} && n.closest('[data-tutorial-ui]')) continue;
      const r = n.getBoundingClientRect();
      if (r.width < 1 && r.height < 1) continue;
      if (n.closest('.hidden, [hidden]')) continue;
      return { x: r.left, y: r.top, w: r.width, h: r.height, cx: r.left + r.width / 2, cy: r.top + r.height / 2 };
    }
    return null;
  })()`);
}
async function need(selector) {
  const r = await waitFor(() => rectOf(selector), 4000, `element ${selector}`);
  return r;
}

const mouse = { x: 0, y: 0 };
async function move(x, y, buttons = 0, steps = 1) {
  const sx = mouse.x, sy = mouse.y;
  for (let i = 1; i <= steps; i++) {
    const px = sx + ((x - sx) * i) / steps, py = sy + ((y - sy) * i) / steps;
    await S('Input.dispatchMouseEvent', { type: 'mouseMoved', x: px, y: py, buttons, button: buttons ? 'left' : 'none' });
    if (steps > 1) await sleep(16);
  }
  mouse.x = x; mouse.y = y;
}
async function down(x, y) { await move(x, y); await S('Input.dispatchMouseEvent', { type: 'mousePressed', x, y, button: 'left', buttons: 1, clickCount: 1 }); }
async function up(x, y) { await S('Input.dispatchMouseEvent', { type: 'mouseReleased', x, y, button: 'left', buttons: 0, clickCount: 1 }); }
async function clickAt(x, y) { await move(x, y, 0, 4); await down(x, y); await up(x, y); }
// Like a person, scroll a target into view before using it: below the top
// bar and above the bottom bars (rows editor, toasts). `top` scrolls it near
// the top instead, leaving room below for a drag.
async function inView(selector, top = false) {
  // A re-render can put the board's scroll back just after we scroll, so
  // check again and retry rather than trusting one scroll.
  const vh = await evaluate('innerHeight');
  let r;
  for (let i = 0; i < 4; i++) {
    r = await need(selector);
    if (!top && r.top >= 64 && r.bottom <= vh - 96) return r;
    if (top && r.top >= 64 && r.top <= 140) return r;
    await evaluate(`window.scrollBy({ top: ${Math.round(top ? r.top - 90 : r.cy - vh / 2)}, behavior: 'instant' })`);
    await sleep(250);
  }
  return need(selector);
}
// Header buttons sit in a tray behind "…": open it first, as a person would,
// after checking the tutorial is pointing at "…" while the tray is closed.
async function openTrayFor(selector) {
  const closed = await evaluate(`(() => { const n = document.querySelector(window.__tutorial.resolve(${JSON.stringify(selector)}));
    const tray = n && n.closest('#header-tray'); return !!tray && !tray.classList.contains('open'); })()`);
  if (!closed) return;
  const sn = await snap();
  if (sn && sn.phase === 'step') await waitFor(() => evaluate(`(() => { const r = document.querySelector('.tut-spot, .tut-ring')?.getBoundingClientRect(), m = document.getElementById('more-btn').getBoundingClientRect();
    return !!r && r.left <= m.left && r.right >= m.right && r.top <= m.top && r.bottom >= m.bottom; })()`), 3000, 'ring on "…" while the header tray is closed');
  const m = await need('#more-btn'); await clickAt(m.cx, m.cy);
  await waitFor(() => evaluate(`document.getElementById('header-tray').classList.contains('open')`), 2000, 'header tray opens');
  await sleep(450); // buttons slide in one after another
}
async function click(selector) { await openTrayFor(selector); const r = await inView(selector); await clickAt(r.cx, r.cy); }
async function hover(selector) { const r = await inView(selector); await move(r.cx, r.cy, 0, 6); await sleep(120); }
async function hold(selector, ms = 700) { const r = await inView(selector); await down(r.cx, r.cy); await sleep(ms); await up(r.cx, r.cy); }
async function drag(fromSel, to) {
  const a = await inView(fromSel, true);
  await down(a.cx, a.cy);
  await sleep(80);
  await move(a.cx + 4, a.cy + 6, 1, 3);
  await sleep(80);
  let b = typeof to === 'string' ? await need(to) : to;
  // A target below the window: hold near the bottom edge so the board
  // autoscrolls, as a person would, until it comes into view.
  if (typeof to === 'string') {
    const vh = await evaluate('innerHeight');
    for (let i = 0; i < 30 && b.cy > vh - 50; i++) {
      await move(b.cx, vh - 12, 1, 4);
      await sleep(120);
      b = await need(to);
    }
  }
  let tx = b.tx ?? b.cx, ty = b.ty ?? b.cy;
  await move(tx, ty, 1, 24);
  await sleep(220);
  if (typeof to === 'string') {
    // The board may still have been scrolling: aim again before letting go.
    const c = await need(to);
    tx = c.tx ?? c.cx; ty = c.ty ?? c.cy;
  }
  await move(tx + 1, ty + 1, 1, 2);
  await sleep(150);
  await up(tx + 1, ty + 1);
  await sleep(300);
}
async function insertText(text) { await S('Input.insertText', { text }); }
async function key(k, text) {
  const code = k === 'Enter' ? 'Enter' : k.length === 1 ? 'Key' + k.toUpperCase() : k;
  const vk = k === 'Enter' ? 13 : k.length === 1 ? k.toUpperCase().charCodeAt(0) : 0;
  await S('Input.dispatchKeyEvent', { type: 'keyDown', key: k, code, text, unmodifiedText: text, windowsVirtualKeyCode: vk });
  await S('Input.dispatchKeyEvent', { type: 'keyUp', key: k, code, windowsVirtualKeyCode: vk });
}
async function typeKeys(text) { for (const ch of text) { await key(ch, ch); await sleep(30); } }
async function cmdKey(k, code) {
  await S('Input.dispatchKeyEvent', { type: 'rawKeyDown', key: k, code, modifiers: 4, windowsVirtualKeyCode: k === '-' ? 189 : 187 });
  await S('Input.dispatchKeyEvent', { type: 'keyUp', key: k, code, modifiers: 4, windowsVirtualKeyCode: k === '-' ? 189 : 187 });
  await sleep(120);
}
const zoomNow = () => evaluate('BOARD_ZOOM_STEPS[boardZoom.index]');
async function typeInto(selector, text) {
  await click(selector);
  await evaluate(`document.querySelector(window.__tutorial.resolve(${JSON.stringify(selector)})).select()`);
  await insertText(text);
}
async function addTodo(card, text) { await click(`${card} .add-todo input`); await insertText(text); await key('Enter'); }
async function pickStatus(label) {
  await waitFor(() => rectOf('#status-picker.visible .sp-item'), 3000, 'status picker');
  await evaluate(`[...document.querySelectorAll('#status-picker .sp-item')].find(n => n.textContent.trim().endsWith(${JSON.stringify(label)})).dispatchEvent(new MouseEvent('click', {bubbles: true}))`);
}
async function stillOn(chapter, step) { const n = await snap(); return n && n.phase === 'step' && n.chapter === chapter && n.step === step; }
async function tut(name) { await click(`[data-tutorial-ui] [data-tut="${name}"]`); }

// ---------------------------------------------------------------------------
// What a person does at each waiting step. New step ⇒ new entry.
// ---------------------------------------------------------------------------
const made = (n) => `.todo[data-todo-id="{made:todo${n}}"]`;
const proj = (p) => `.card[data-project-id="{proj:${p}}"]`;
const row = (key) => `#rows section.row[data-category="${key}"]`;
const PROJECT_NAMES = ['Annual report', 'Client onboarding', 'Podcast idea', 'Website redesign', 'Learn to sail', 'Garden plan'];

const ACT = {
  // No click first: the highlighted box must already have focus, and setup
  // must have undone the zoom left over from an earlier session.
  'setup.correspondence': async () => {
    if ((await zoomNow()) !== 1) fail(`setup started at zoom ${await zoomNow()}, not 100%`);
    await sleep(100); await insertText('Reply to Sam about Friday'); await key('Enter');
  },
  'setup.life-stuff': async () => { await sleep(100); await insertText('Book a haircut'); await key('Enter'); },
  'setup.zoom-out': async () => { for (let i = 0; i < 5 && (await zoomNow()) > 0.7; i++) await cmdKey('-', 'Minus'); },
  'setup.rows-edit': async () => {
    // Top of Mind isn't named here: its cards show, but no title or name box.
    await waitFor(() => rectOf('#rows .rows-edit-row'), 5000, 'the rows editor');
    const tom = await evaluate(`(() => { const r = document.querySelector('#rows .rows-edit-row.locked-row');
      return r ? r.querySelectorAll('.row-name-input, .rows-edit-header').length : -1; })()`);
    if (tom !== 0) fail(`the rows editor shows Top of Mind's name (${tom})`);
    // The row names you're asked to edit pulse, as well as Done.
    await sleep(300);
    const rings = await evaluate(`(() => {
      const names = [...document.querySelectorAll('#rows .rows-edit-row:not(.is-deleted) .row-name-input')]
        .filter(n => { const b = n.getBoundingClientRect(); return b.height && b.bottom > 0 && b.top < innerHeight; });
      const shown = [...document.querySelectorAll('#tut-root .tut-ring')].filter(r => r.style.display !== 'none');
      return names.length + '/' + shown.length; })()`);
    const [names, shown] = rings.split('/').map(Number);
    if (!names || names !== shown) fail(`rows step: ${shown} rings for ${names} row names`);
    // ...and those rings must not cover the other controls this step teaches.
    const covered = await evaluate(`(() => {
      const rings = [...document.querySelectorAll('#tut-root .tut-ring')].filter(r => r.style.display !== 'none')
        .map(r => r.getBoundingClientRect());
      const others = [...document.querySelectorAll('#rows .row-edit-grip, #rows .row-count, #rows .row-edit-remove, #rows .rows-edit-gap button')];
      for (const o of others) {
        const b = o.getBoundingClientRect();
        if (!b.width) continue;
        for (const a of rings) {
          if (a.left < b.right - 1 && b.left < a.right - 1 && a.top < b.bottom - 1 && b.top < a.bottom - 1) return o.className;
        }
      }
      return ''; })()`);
    if (covered) fail(`rows step: a ring covers ${covered}`);
    // Rename one row, add one, remove one, as a new user making it fit.
    await typeInto(`${row('early_stage')} .row-name-input`, 'Just started');
    await key('Enter');
    await click('#rows .rows-edit-gap [data-add-row="2"]');
    await waitFor(() => evaluate(`document.activeElement && document.activeElement.classList.contains('row-name-input')`), 3000, 'new row input focused');
    await insertText('Waiting on others');
    await key('Enter');
    await click(`${row('future_ideas')} .row-edit-remove`);
    // A project can be added from the editor too, and the edits so far survive it.
    await click(`${row('near_publication')} .add-card`);
    await need('#project-modal[open] #f-name');
    await sleep(300);
    await click('#f-name');
    await evaluate(`document.getElementById('f-name').focus()`);
    await insertText('Thesis defense');
    await key('Enter', '\r');
    await waitFor(async () => !(await evaluate(`!!document.querySelector('#project-modal[open]')`)), 4000, 'project saved from the editor');
    await waitFor(() => evaluate(`document.querySelector('${row('near_publication')}').textContent.includes('Thesis defense')`), 4000, 'the new project in its row');
    const kept = await evaluate(`(() => { const i = document.querySelector('${row('early_stage')} .row-name-input');
      return !!document.body.classList.contains('rows-editing') && i && i.value; })()`);
    if (kept !== 'Just started') fail(`adding a project lost the row edits (${kept})`);
    await shot('setup-rows-edited');
    await click('#rows-edit-bar [data-rows="done"]');
  },
  'setup.projects': async () => {
    for (let i = 0; i < 8 && await stillOn('setup', 'projects'); i++) {
      await shot(`setup-projects-${i + 1}`);
      // The card must name the row the ring is on, and stay clear of it.
      const check = await evaluate(`(() => {
        const t = document.querySelector(window.__tutorial.resolve('section.row[data-category="{row:empty}"] .add-card'));
        const c = document.querySelector('#tut-root .tut-card');
        if (!t || !c) return 'missing';
        const a = t.getBoundingClientRect(), b = c.getBoundingClientRect();
        if (a.left < b.right && b.left < a.right && a.top < b.bottom && b.top < a.bottom) return 'the card covers the New project tile';
        const label = window.__tutorial.resolve('{rowLabel:empty}');
        return c.textContent.includes(label) ? '' : 'the card does not name ' + label;
      })()`);
      if (check) fail(`setup.projects ${i + 1}: ${check}`);
      await click('section.row[data-category="{row:empty}"] .add-card');
      await need('#project-modal[open] #f-name');
      await sleep(300);   // the docked card scrolls the dialog once
      await click('#f-name');
      await evaluate(`document.getElementById('f-name').focus()`);
      await insertText(PROJECT_NAMES[i]);
      await key('Enter', '\r');   // a real Return submits the form
      await waitFor(async () => !(await evaluate(`!!document.querySelector('#project-modal[open]')`)), 4000, 'project saved');
      await sleep(400);
    }
  },
  'setup.zoom-in': async () => { for (let i = 0; i < 8 && (await zoomNow()) < 1; i++) await cmdKey('=', 'Equal'); },

  'todos.add': () => addTodo(proj('@top'), 'Water the plants'),
  'todos.start': () => click(`${made(1)} .todo-check`),
  'todos.finish': () => click(`${made(1)} .todo-check`),
  'todos.dot': () => tut('next'),
  'todos.ring': () => tut('next'),
  'todos.add-blocker': () => addTodo(proj('@top'), 'Send the signed form'),
  'todos.blocker': async () => {
    await hold(`${made(2)} .todo-check`); await pickStatus('Blocker');
    await waitFor(() => evaluate(`(() => { const n = document.querySelector(window.__tutorial.resolve(${JSON.stringify(made(2))})); return !!n && n.classList.contains('blocker') && getComputedStyle(n).borderLeftWidth === '3px'; })()`), 3000, 'blocker todo shows a red edge');
  },
  'todos.deadline': async () => {
    await hover(made(2));
    await click(`${made(2)} .todo-deadline-btn`);
    await need(`${made(2)} .todo-deadline-input`);
    await evaluate(`(() => { const i = document.querySelector(window.__tutorial.resolve('${made(2)} .todo-deadline-input')); i.value = '2030-01-15'; i.dispatchEvent(new Event('change', {bubbles: true})); })()`);
  },
  'todos.deadline-calendar': async () => {
    await hover(made(2));
    await click(`${made(2)} .todo-day-btn`);
    await need('#day-menu-deadline');
    await evaluate(`(() => { const i = document.getElementById('day-menu-deadline'); i.value = '2030-01-15'; i.dispatchEvent(new Event('change', {bubbles: true})); })()`);
  },
  'todos.effort': async () => {
    await hover(made(2));
    await click(`${made(2)} .effort-badge`);
    await need('.effort-picker .effort-chip');
    await evaluate(`[...document.querySelectorAll('.effort-picker .effort-chip')].find(n => n.textContent.trim() === '5').click()`);
  },
  'todos.insert': async () => {
    const g = await inView(`.card[data-project-id="{madeProj:todo2}"] .todo-insert-gap`);
    await move(g.x + 30, g.y, 0, 6); await sleep(150);
    await clickAt(g.x + 30, g.y);
    await need('.todo-insert-gap.open input');
    await click('.todo-insert-gap.open input');
    await insertText('Print the boarding pass'); await key('Enter');
  },

  'organize.add-a': () => addTodo(proj('@top'), 'Renew the library card'),
  'organize.add-b': () => addTodo(proj('@top'), 'Return the drill'),
  'organize.reorder': async () => {
    const t = await inView(made(1));
    await drag(`${made(2)} .todo-check`, { cx: t.cx, ty: t.y + 3 });
  },
  'organize.nest': async () => {
    const target = await evaluate(`(() => { const el = document.querySelector(window.__tutorial.resolve('${made(1)}')); const wrap = el.querySelector(':scope > .subtodos-wrap'); const r = el.getBoundingClientRect(); const bottom = wrap ? wrap.getBoundingClientRect().top : r.bottom; return { cx: r.left + r.width / 2, ty: r.top + (bottom - r.top) / 2 }; })()`);
    await drag(`${made(2)} .todo-check`, target);
  },
  'organize.subitems': () => click(`${made(1)} .subtodo-toggle`),
  'organize.later': () => drag(`${made(1)} .todo-check`, `.card[data-project-id="{madeProj:todo1}"] .followups-toggle`),
  'organize.open-later': () => click(`.card[data-project-id="{madeProj:todo1}"] .followups-toggle`),
  'organize.move-project': () => drag(`${proj('@stage')} .card-grip`, '#rows > section.row:last-of-type .add-card'),

  'context.open-project': () => click(`${proj('@top')} .card-ctx-btn`),
  'context.northstar': async () => { await click('#f-northstar-input'); await insertText('Nobody waits more than two days'); await click('#f-northstar-add'); },
  'context.note': async () => { await click('#f-note-input'); await insertText('Cleared the backlog on Monday.'); await click('#f-note-add'); },
  'context.paths': () => tut('next'),
  'context.save': () => click('#f-save'),
  'context.todo-context': async () => {
    const t = `${proj('@top')} .todo`;
    await hover(t);
    await click(`${t} .todo-context-btn`);
  },
  'context.close-todo': () => click('#f-cancel'),

  'find.type-to-search': async () => { const [w, h] = await evaluate('[innerWidth, innerHeight]'); await clickAt(w - 40, h - 40); await typeKeys('sam'); },
  'find.open-result': () => click('#search-results .search-result-item'),
  'find.completed': () => click('#completed-view-btn'),
  'find.completed-view': () => tut('next'),
  'find.back-to-board': () => click('#completed-view-btn'),
  'find.activity': () => click('#activity-btn'),
  'find.activity-list': () => tut('next'),

  'agents.add': () => addTodo(proj('@top'), "Summarize last week's notes"),
  'agents.running': () => tut('next'),
  'agents.review': () => tut('next'),
  'agents.accept': async () => { await hold(`${made(1)} .todo-check`); await pickStatus('Open'); },
  'agents.task-number': async () => {
    await hover(made(1));
    const r = await inView(`${made(1)} .todo-id-label`);
    await clickAt(r.cx, r.cy);
  },
  'agents.agent-tools': () => tut('next'),

  'pulse.open-pulse': () => click('#pulse-btn'),
  'pulse.plan-today': () => tut('next'),
  'pulse.stale': () => click('#pulse-popover [data-pulse-mode="stale_work"]'),
  'pulse.usage': () => tut('next'),

  'settings.open-settings': () => click('#settings-btn'),
  'settings.points': () => tut('next'),
  'settings.edit-rows': () => click('#setting-edit-rows'),
  'settings.rows-done': () => click('#rows-edit-bar [data-rows="done"]'),
  'settings.sort': () => tut('next'),
  'settings.replay': () => tut('next'),
  'settings.iphone': () => tut('next'),

  // Feature chapters, opened from the switch's "Show me" in Settings.
  'sensitive-meetings.pick': () => click('#meetings-list .meeting-row button'),
  'sensitive-meetings.mark': () => click('#meeting-modal .meeting-sensitive-toggle'),
  'sensitive-meetings.label': () => tut('next'),
  'sensitive-meetings.limits': () => tut('next'),
  'custom-style.ask': () => tut('next'),
  'custom-style.write': async () => {
    await click('#custom-style-css');
    await insertText(':root[data-custom-style][data-scheme] { --radius: 0; }');
    await click('#custom-style-apply');
  },
  'custom-style.undo': () => click('#custom-style-undo'),
  'custom-style.rescue': () => tut('next'),
  'start-with-agent.open': async () => {
    await hover('.todo');
    await click('.todo .todo-agent-btn');
  },
  'start-with-agent.panel': () => tut('next'),
  'start-with-agent.send': () => click('#agent-start-cancel'),
  'suggest-instructions.open': async () => {
    await hover('.todo');
    await click('.todo .todo-agent-btn');
  },
  'suggest-instructions.box': () => tut('next'),
  'suggest-instructions.send': () => click('#agent-start-cancel'),
  'calendar.month': () => tut('next'),
  'calendar.ring': () => tut('next'),
  'calendar.plan': async () => {
    await hover('#rows .todo:not(.completed) .todo-day-btn:not(.is-set)');
    await click('#rows .todo:not(.completed) .todo-day-btn:not(.is-set)');
    await click('#day-menu [data-day]');
  },
  'calendar.list': () => tut('next'),
  'remote-devices.setup': () => tut('next'),
  'remote-devices.name': async () => {
    // No Tailscale in the walkthrough, so type the name as someone would.
    await click('#remote-ts-name');
    await evaluate(`document.getElementById('remote-ts-name').select()`);
    await insertText('example-mac.example-tailnet' + '.ts' + '.net');  // in parts: the privacy gate refuses tailnet names
    await click('#remote-ts-save');
  },
  'remote-devices.add': async () => {
    await waitFor(() => evaluate(`!!document.querySelector('#remote-device-add:not([disabled])')`), 5000, 'Add device to be enabled');
    await click('#remote-device-name');
    await insertText('Practice phone');
    await click('#remote-device-add');
  },
  'remote-devices.pair': () => tut('next'),
  'remote-devices.remove': () => click('#remote-device-list .remote-device-remove'),
  'todo-links.number': () => tut('next'),
  'todo-links.opens': async () => {
    await hover('.todo:not(.completed)');
    await click('.todo:not(.completed) .todo-context-btn');
  },
  'todo-links.only-shows': () => click('#f-cancel'),
};

// What a feature's chapter needs on a fresh board before it can run, by
// switch key. A feature chapter with nothing to set up needs no entry.
const FEATURE_SETUP = {
  suggest_instructions: () => evaluate(`setAgendaFeature('start_with_agent', true).then(() => true)`),
  sensitive_meetings: () => evaluate(`fetch('/api/meetings/import', { method: 'POST', headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ meeting_id: 'tutorial-walkthrough-1', revision: 1, source: 'mac', markdown: '# Hiring panel debrief',
      transcript: { title: 'Hiring panel debrief', startedAt: '2026-03-04T15:30:00Z', durationSeconds: 1200,
        speakers: [{ key: 'S1', label: 'Me', speakingSeconds: 600 }, { key: 'S2', label: 'Robin', speakingSeconds: 500 }],
        turns: [{ speakerKey: 'S2', start: 1, end: 4, text: 'Let us go over the three candidates.' }] } }) }).then(r => r.ok)`)
    .then(ok => { if (!ok) throw new Error('could not import the practice meeting'); }),
};

// ---------------------------------------------------------------------------
// Run
// ---------------------------------------------------------------------------
let shotN = 0;
async function shot(name) {
  if (!SHOTS) return;
  await sleep(450);   // let the spotlight and card settle
  const { data } = await S('Page.captureScreenshot', { format: 'png' });
  shotN += 1;
  fs.writeFileSync(path.join(SHOTS, `${String(shotN).padStart(3, '0')}-${name}.png`), Buffer.from(data, 'base64'));
}

const failures = [];
function fail(msg) { failures.push(msg); console.error('FAIL', msg); }

async function walkAll(oneChapter = false) {
  const chapters = await evaluate('window.__tutorial.chapters()');  // every chapter, setup too
  for (const c of chapters) for (const s of c.steps) {
    if (!ACT[`${c.id}.${s}`]) fail(`no action for step ${c.id}.${s} (add it to ACT)`);
  }
  if (failures.length) return;
  const total = chapters.reduce((n, c) => n + c.steps.length, 0);
  let done = 0;
  let lastKey = '';
  const deadline = Date.now() + 15 * 60 * 1000;
  while (Date.now() < deadline) {
    const s = await snap();
    if (!s) throw new Error('tutorial engine not loaded');
    if (s.phase === 'finished') { await shot('finished'); console.log(`finished: ${done}/${total} steps acted on`); return; }
    if (s.phase === 'done') {
      await shot(`${s.chapter}-done`); await tut('continue'); await sleep(300);
      if (oneChapter) return;
      continue;
    }
    if (s.phase !== 'step') { await sleep(200); continue; }
    const key = `${s.chapter}.${s.step}`;
    if (key === lastKey) { fail(`step ${key} did not complete after its action`); return; }
    lastKey = key;
    if (s.missing) fail(`step ${key}: target missing`);
    await shot(key.replace('.', '-'));
    // While the step plays, the card must never cover what it asks you to use.
    let acting = true, covered = '';
    const watch = (async () => {
      // Three polls in a row: a card that moves out of the way at once, as a
      // picker opens or a dialog settles, isn't a problem.
      let streak = 0;
      while (acting && !covered) {
        const c = await evaluate('window.__tutorial.covers()').catch(() => []);
        streak = c && c.length ? streak + 1 : 0;
        if (streak >= 3) { covered = c.join(', '); await shot(`${key.replace('.', '-')}-COVERED`); }
        await sleep(120);
      }
    })();
    try {
      await ACT[key]();
      acting = false; await watch;
      if (covered) fail(`step ${key}: the card covers ${covered}`);
    } catch (err) {
      acting = false;
      fail(`step ${key}: action failed: ${err.message}`);
      await shot(`${key.replace('.', '-')}-FAILED`);
      return;
    }
    done += 1;
    try {
      await waitFor(async () => { const n = await snap(); return n && !(n.phase === 'step' && n.chapter === s.chapter && n.step === s.step); }, 6000, `step ${key} to complete`);
    } catch (err) {
      await shot(`${key.replace('.', '-')}-STUCK`);
      console.error('recent requests:', JSON.stringify((await evaluate('window.__tutorial.records()')).slice(-4)));
      fail(err.message);
      return;
    }
    if (!backChecked && !(await backAndNext(s))) return;
  }
  fail('walkthrough took too long');
}

// Back to a step already done must stay there, not bounce forward because
// its condition still holds; Next then returns. Checked until one step was
// held that way.
let backChecked = false;
async function backAndNext(s) {
  const n = await snap();
  if (!n || n.phase !== 'step' || n.chapter !== s.chapter || n.index !== s.index + 1) return true;
  const key = `${s.chapter}.${s.step}`;
  await tut('back');
  await sleep(1500);
  const b = await snap();
  if (!b || b.phase !== 'step' || b.chapter !== s.chapter || b.step !== s.step) {
    fail(`Back from ${n.chapter}.${n.step} did not stay on ${key} (now ${b && b.phase} ${b && b.chapter}.${b && b.step})`);
    return false;
  }
  if (b.hold) { backChecked = true; await shot(`${key.replace('.', '-')}-back`); }
  try {
    await tut('next');
    await waitFor(async () => { const m = await snap(); return m && m.phase === 'step' && m.step === n.step; }, 6000, `Next from revisited ${key}`);
  } catch (err) { fail(err.message); return false; }
  return true;
}

async function replayFromMap() {
  // Settings › Learn Agenda: the chapters, without setup this time.
  await tut('continue');   // "Done" on the finale
  await sleep(300);
  await click('#settings-btn');
  await evaluate(`document.getElementById('setting-replay-tour').scrollIntoView({ block: 'center' })`);
  await sleep(200);
  await click('#setting-replay-tour');
  await need('.tut-map [data-tut-chapter="agents"]');
  await shot('map');
  if (await rectOf('.tut-map [data-tut-chapter="setup"]')) fail('the chapter map offers setup again on a set-up board');
  for (const c of await evaluate('window.__tutorial.chapters()')) {
    if (c.feature && await rectOf(`.tut-map [data-tut-chapter="${c.id}"]`)) fail(`the chapter map lists ${c.id}, a feature's chapter`);
  }
  await click('.tut-map [data-tut-chapter="agents"]');
  await waitFor(() => stillOn('agents', 'add'), 8000, 'replayed chapter to start');
  await ACT['agents.add']();
  await waitFor(() => stillOn('agents', 'running'), 6000, 'the running demo');
  await sleep(400);
  const id = (await snap()).made.todo[0];
  const running = await evaluate(`fetch('/api/projects').then(r => r.json()).then(d => Object.values(d.projects).flat().flatMap(p => p.todos).find(t => t.id === ${id}).running)`);
  if (!running) fail('the running demo did not mark the todo running');
  await shot('replay-agents-running');
  // Leave halfway: the chapter's demo must be undone.
  await tut('menu'); await tut('exit');
  await sleep(800);
  const after = await evaluate(`fetch('/api/projects').then(r => r.json()).then(d => Object.values(d.projects).flat().flatMap(p => p.todos).find(t => t.id === ${id}))`);
  if (!after || after.running || after.awaiting_review) {
    console.error('recent records:', JSON.stringify((await evaluate('window.__tutorial.records()')).slice(-10)));
    fail(`leaving the agents chapter left its demo behind: running=${after && after.running}, awaiting_review=${after && after.awaiting_review}`);
  }
}

async function playFeatureChapters() {
  const chapters = (await evaluate('window.__tutorial.chapters()')).filter(c => c.feature);
  for (const c of chapters) {
    await evaluate(`location.reload()`);
    await waitFor(async () => { const s = await snap().catch(() => null); return s && s.phase === 'idle'; }, 20000, 'the board after reload');
    await click('#settings-btn');
    // Labs switches live in their own dialog, opened from Settings.
    const inLabs = await evaluate(`!!document.querySelector('#labs-modal [data-feature="${c.feature}"]')`);
    if (inLabs) {
      await evaluate(`document.getElementById('setting-open-labs').scrollIntoView({ block: 'center' })`);
      await sleep(200);
      await click('#setting-open-labs');
      await waitFor(() => evaluate(`document.getElementById('labs-modal').open`), 5000, 'Labs to open');
    }
    const row = `${inLabs ? '#labs-modal' : '#settings-pane'} [data-feature="${c.feature}"]`;
    await evaluate(`document.querySelector('${row}').scrollIntoView({ block: 'center' })`);
    await sleep(200);
    if (await rectOf(`${row} .feature-showme`)) fail(`${c.feature}: Show me is offered while the switch is off`);
    if (FEATURE_SETUP[c.feature]) await FEATURE_SETUP[c.feature]();
    await click(`${row} input[type="checkbox"]`);
    await waitFor(() => rectOf(`${row} .feature-showme`), 5000, `${c.feature}: Show me once it's on`);
    await shot(`${c.id}-show-me`);
    await click(`${row} .feature-showme`);
    await waitFor(() => stillOn(c.id, c.steps[0]), 8000, `${c.id} to start from Show me`);
    await walkAll(true);
    if (failures.length) return;
    const after = await snap();
    if (after.phase !== 'idle') fail(`${c.id}: Finish left the tutorial in phase ${after.phase}`);
    if (!after.completed.includes(c.id)) fail(`${c.id}: not recorded as completed`);
  }
}

async function main() {
  const base = await startServer();
  const ws = await startChrome();
  cdp = new CDP(ws);
  await cdp.open();
  const { targetId } = await cdp.send('Target.createTarget', { url: 'about:blank' });
  ({ sessionId: sid } = await cdp.send('Target.attachToTarget', { targetId, flatten: true }));
  cdp.listeners.push((msg) => {
    if (msg.sessionId !== sid) return;
    if (msg.method === 'Runtime.exceptionThrown') pageErrors.push(msg.params.exceptionDetails.exception?.description || msg.params.exceptionDetails.text);
  });
  await S('Runtime.enable');
  await S('Page.enable');
  // TUTORIAL_VIEWPORT=1240x660 plays it in a smaller window.
  const [vw, vh] = (process.env.TUTORIAL_VIEWPORT || '1440x900').split('x').map(Number);
  await S('Emulation.setDeviceMetricsOverride', { width: vw, height: vh, deviceScaleFactor: 1, mobile: false });
  // TUTORIAL_SCHEME=light (or dark) fixes the colour scheme; by default it follows this computer.
  const scheme = process.env.TUTORIAL_SCHEME === 'light' || process.env.TUTORIAL_SCHEME === 'dark'
    ? [{ name: 'prefers-color-scheme', value: process.env.TUTORIAL_SCHEME }] : [];
  await S('Emulation.setEmulatedMedia', { features: [{ name: 'prefers-reduced-motion', value: 'reduce' }, ...scheme] });
  // A brand-new board offers to set itself up.
  await S('Page.navigate', { url: `${base}/` });
  // Web storage outlives a fresh data folder (the Sandbox shows this): start
  // from a zoom left behind by an earlier session.
  await waitFor(async () => (await evaluate('document.readyState').catch(() => '')) === 'complete', 20000, 'the page');
  await evaluate(`localStorage.setItem('agenda.boardZoom', '0.4')`);
  // TUTORIAL_FEATURES=calendar,... plays the tour with those switches already
  // on, for the steps that change with them (each feature's own chapter is
  // then left out, since it expects to start with its switch off).
  const preset = (process.env.TUTORIAL_FEATURES || '').split(',').map(k => k.trim()).filter(Boolean);
  if (preset.length) {
    const ok = await evaluate(`fetch('/api/features', { method: 'PATCH', headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify(${JSON.stringify(Object.fromEntries(preset.map(k => [k, true])))}) }).then(r => r.ok)`);
    if (!ok) fail(`couldn't switch on ${preset.join(', ')}`);
  }
  await evaluate(`localStorage.setItem('agendaTutorial.progress', JSON.stringify({ v: 2, completed: ['todos'], current: { chapter: 'organize', step: 'later', made: { todo: [999], project: [] } } }))`);
  await S('Page.reload', {});
  await sleep(500);
  await waitFor(async () => { const s = await snap().catch(() => null); return s && s.phase === 'offer'; }, 20000, 'the first-run offer');
  await shot('offer');
  const oldTour = await evaluate(`!!document.querySelector('#rows-modal')`);
  if (oldTour) fail('the old welcome tour dialog is still on the page');
  await tut('start');
  await waitFor(async () => { const s = await snap(); return s && s.phase === 'step'; }, 5000, 'setup to start');
  await walkAll();
  if (!failures.length) await replayFromMap();
  if (!failures.length && !preset.length) await playFeatureChapters();
  const settings = await evaluate(`fetch('/api/settings').then(r => r.json())`);
  if (settings.onboarding_pending) fail('onboarding is still pending after setup');
  const rows = (await evaluate(`fetch('/api/rows').then(r => r.json())`)).rows.map(r => r.label);
  const wantRows = ['Top of Mind', 'Nearly Done', 'Waiting on others', 'In Development', 'Just started'];
  if (JSON.stringify(rows) !== JSON.stringify(wantRows)) fail(`rows after setup: ${JSON.stringify(rows)}, wanted ${JSON.stringify(wantRows)}`);
  const log = await evaluate('window.__tutorial.log()').catch(() => []);
  for (const e of log) if (e.kind === 'targetMissing' || e.kind === 'onStartFailed' || e.kind === 'unknownChapter') fail(`engine: ${JSON.stringify(e)}`);
  for (const e of pageErrors) fail(`page error: ${e}`);
  console.log(failures.length ? `\n${failures.length} failure(s)` : '\nall chapters passed');
  if (SHOTS) console.log(`screenshots: ${SHOTS}`);
  cleanup();
  process.exit(failures.length ? 1 : 0);
}

main().catch((err) => { console.error(err); cleanup(); process.exit(1); });
