// Open todos from links (Labs switch todo_links), end to end in headless Chrome.
//
//   node tests/browser/todo_links.mjs [shots-dir]
//
// Starts a dev server on a throwaway starter board and a second little web
// site on another port, then clicks that site's links to #todo=<number>:
//   - switch off: the board opens and nothing else happens;
//   - switch on: the todo's window opens, on a fresh page and on one already
//     open, for an open, a nested, a parked and a completed todo;
//   - a number that isn't on the board, or isn't a number, only says so;
//   - an unsaved edit in the dialog survives a link, a clean one is replaced;
//   - agendaOpenTodo(), which the Mac app calls, does the same;
//   - following links sends no request that could change anything.
// Screenshots go to shots-dir. No dependencies: Node 22's WebSocket speaks the
// Chrome DevTools Protocol. Set CHROME to the browser binary if it isn't found.
import { spawn } from 'node:child_process';
import fs from 'node:fs';
import http from 'node:http';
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
  const found = [
    process.env.CHROME,
    '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',
    '/Applications/Chromium.app/Contents/MacOS/Chromium',
    '/usr/bin/google-chrome', '/usr/bin/google-chrome-stable', '/usr/bin/chromium', '/usr/bin/chromium-browser',
  ].filter(Boolean).find(p => fs.existsSync(p));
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

const children = [];
function cleanup() { for (const c of children) { try { process.kill(-c.pid, 'SIGTERM'); } catch { try { c.kill('SIGTERM'); } catch {} } } }
process.on('exit', cleanup);
process.on('SIGINT', () => { cleanup(); process.exit(130); });

async function startServer() {
  const port = await freePort();
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'agenda-todo-links-board-'));
  const child = spawn(path.join(ROOT, 'scripts', 'dev.sh'), ['--fresh', '--no-open'], {
    cwd: ROOT, env: { ...process.env, AGENDA_DEV_PORT: String(port), AGENDA_DEV_DB: path.join(dir, 'board.db'),
      CLAUDE_CONFIG_DIR: fs.mkdtempSync(path.join(os.tmpdir(), 'agenda-todo-links-claude-')) },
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
  await fetch(base + '/api/onboarding/complete', { method: 'POST' });  // no Learn Agenda offer
  await seedTodos(base);
  return base;
}

// The starter board's projects are empty; give each a few todos to look at.
async function seedTodos(base) {
  const { projects } = await (await fetch(base + '/api/projects')).json();
  const texts = [
    ['Reply to the venue about dates', { in_progress: true }],
    ['Draft the outline', {}],
    ['Check the figures before sending', { flagged: true }],
    ['Waiting on the printer quote', { is_blocker: true }],
  ];
  let n = 0;
  for (const p of Object.values(projects).flat()) {
    for (const [text, extra] of texts.slice(0, 2 + (n++ % 3))) {
      await fetch(base + '/api/todos', { method: 'POST', headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ project_id: p.id, text, ...extra }) });
    }
  }
}

async function startChrome() {
  const port = await freePort();
  const profile = fs.mkdtempSync(path.join(os.tmpdir(), 'agenda-todo-links-chrome-'));
  const child = spawn(chromePath(), [
    '--headless=new', `--remote-debugging-port=${port}`, `--user-data-dir=${profile}`,
    '--no-first-run', '--no-default-browser-check', '--disable-gpu', '--window-size=1440,900',
    '--hide-scrollbars', '--force-device-scale-factor=1', 'about:blank',
  ], { detached: true, stdio: 'ignore' });
  children.push(child);
  const version = await waitFor(async () => (await fetch(`http://127.0.0.1:${port}/json/version`)).json(), 20000, 'chrome');
  return version.webSocketDebuggerUrl;
}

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
const S = (method, params) => Promise.race([
  cdp.send(method, params, sid),
  new Promise((_, reject) => setTimeout(() => reject(new Error(`browser did not answer ${method} within 20 s`)), 20000)),
]);
async function evaluate(expr) {
  const r = await S('Runtime.evaluate', { expression: expr, awaitPromise: true, returnByValue: true });
  if (r.exceptionDetails) throw new Error(`eval: ${r.exceptionDetails.exception?.description || r.exceptionDetails.text}`);
  return r.result.value;
}
async function click(selector) {
  const r = await waitFor(() => evaluate(`(() => { const n = document.querySelector(${JSON.stringify(selector)});
    if (!n || n.closest('[hidden], .hidden')) return null; n.scrollIntoView({ block: 'nearest' });
    const r = n.getBoundingClientRect(); return r.width ? { x: r.left + r.width / 2, y: r.top + r.height / 2 } : null; })()`),
  4000, `element ${selector}`);
  for (const type of ['mouseMoved', 'mousePressed', 'mouseReleased']) {
    await S('Input.dispatchMouseEvent', { type, x: r.x, y: r.y, button: 'left', buttons: type === 'mousePressed' ? 1 : 0, clickCount: 1 });
  }
  await sleep(150);
}
let shotN = 0;
async function shot(name) {
  if (!SHOTS) return;
  await sleep(500);
  const { data } = await S('Page.captureScreenshot', { format: 'png' });
  fs.writeFileSync(path.join(SHOTS, `${String(++shotN).padStart(2, '0')}-${name}.png`), Buffer.from(data, 'base64'));
}
function check(ok, what) {
  if (!ok) throw new Error(`FAILED: ${what}`);
  console.log(`  ok  ${what}`);
}

async function main() {
  const base = await startServer();
  const post = async (url, body, method = 'POST') => (await fetch(base + url, { method,
    headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(body) })).json();
  const { projects } = await (await fetch(base + '/api/projects')).json();
  const project = Object.values(projects).flat()[0];
  const open = project.todos[0].id;
  const add = async (text, extra) => (await post('/api/todos', { project_id: project.id, text, ...extra })).id;
  const nested = await add('Call the second venue', { parent_id: open });
  const parked = await add('Look into a photographer', { for_later: true });
  const done = await add('Send the invitations', {});
  await post(`/api/todos/${done}/complete`, {});
  const missing = done + 1000;

  // Another web site, with links to this board.
  const links = { open, nested, parked, done, missing, word: 'abc' };
  const site = http.createServer((_q, r) => { r.setHeader('Content-Type', 'text/html'); r.end('<title>Another site</title>'
    + Object.entries(links).map(([k, v]) => `<p><a id="${k}" href="${base}/#todo=${v}">${k}</a>`).join('')); });
  await new Promise(r => site.listen(0, '127.0.0.1', r));
  const other = `http://localhost:${site.address().port}/`;

  cdp = new CDP(await startChrome());
  await cdp.open();
  const { targetId } = await cdp.send('Target.createTarget', { url: 'about:blank' });
  ({ sessionId: sid } = await cdp.send('Target.attachToTarget', { targetId, flatten: true }));
  const writes = [], errors = [];
  cdp.listeners.push(msg => {
    if (msg.sessionId !== sid) return;
    if (msg.method === 'Network.requestWillBeSent' && !['GET', 'HEAD'].includes(msg.params.request.method)) {
      writes.push(`${msg.params.request.method} ${msg.params.request.url}`);
    }
    if (msg.method === 'Runtime.exceptionThrown') errors.push(msg.params.exceptionDetails.exception?.description || msg.params.exceptionDetails.text);
  });
  await S('Page.enable'); await S('Runtime.enable'); await S('Network.enable');
  const scheme = (v) => S('Emulation.setEmulatedMedia', { features: [{ name: 'prefers-color-scheme', value: v }] });
  await scheme('light');

  const board = () => waitFor(() => evaluate(`typeof _boardReady !== 'undefined' && _boardReady`), 20000, 'the board');
  // Click a link on the other site, as someone reading it would.
  const follow = async (name) => {
    await S('Page.navigate', { url: other });
    await waitFor(() => evaluate(`document.title === 'Another site'`), 10000, 'the other site');
    await click('#' + name);
    await board();
  };
  const shown = () => evaluate(`document.getElementById('project-modal').open ? state.modalTodoId : null`);
  const opened = (id, what) => waitFor(async () => (await shown()) === id, 5000, what);
  const toastText = () => evaluate(`document.querySelector('#toast.show')?.textContent || ''`);
  const said = (text) => waitFor(async () => (await toastText()).includes(text), 5000, `"${text}"`);
  const hash = () => evaluate('location.hash');
  // A project's activity score fades by the minute on its own.
  const boardData = async () => JSON.stringify(await (await fetch(base + '/api/projects')).json(), (k, v) => (k === 'activity' ? undefined : v));
  const before = await boardData();

  console.log('Switch off (as shipped)');
  await follow('open');
  await sleep(800);
  check(await shown() === null && await toastText() === '', 'the board opens and nothing else happens');
  check(await hash() === `#todo=${open}`, 'the address is left alone');

  console.log('Switch on, from another site');
  await post('/api/features', { todo_links: true }, 'PATCH');
  for (const name of ['open', 'nested', 'parked', 'done']) {
    await follow(name);
    await opened(links[name], `the ${name} todo's window`);
    check(await hash() === '', `${name}: its window is open, and the address is clean again`);
    if (name === 'open') { await shot('opened-light'); await scheme('dark'); await shot('opened-dark'); await scheme('light'); }
  }
  await follow('missing');
  await said(`There's no todo #${missing} on this board`);
  await shot('no-such-todo');
  check(await shown() === null, 'an unknown number only says so');
  await follow('word');
  await said("That link doesn't name a todo");
  check(await shown() === null, 'a word instead of a number only says so');

  console.log('On a page already open');
  await evaluate(`location.hash = '#todo=${open}'`);
  await opened(open, 'the todo from a changed address');
  await evaluate(`location.hash = '#todo=${nested}'`);
  await opened(nested, 'the next one');
  check(true, 'a second link replaces a window with no edits');
  await evaluate(`document.getElementById('f-note-input').value = 'Half a thought'`);
  await evaluate(`location.hash = '#todo=${open}'`);
  await said("Finish what's open here first");
  await shot('unsaved-edit');
  check(await shown() === nested && await evaluate(`document.getElementById('f-note-input').value`) === 'Half a thought',
    'an unsaved note stays where it is');
  await click('#f-cancel');

  console.log('From the Mac app');
  await evaluate(`agendaOpenTodo(${parked})`);
  await opened(parked, 'the todo from agendaOpenTodo');
  check(true, 'agendaOpenTodo opens it');
  await click('#f-cancel');
  await sleep(500);
  check(await evaluate(`(() => { const r = document.querySelector('[data-todo-id="${parked}"]')?.getBoundingClientRect();
    return !!r && r.top >= 0 && r.bottom <= innerHeight; })()`), 'and the board behind is showing it');

  check(writes.length === 0, `no request that could change anything (${writes.join(', ') || 'none'})`);
  const after = await boardData();
  if (after !== before) { let i = 0; while (after[i] === before[i]) i++; console.error('before', before.slice(i - 200, i + 80), '\nafter ', after.slice(i - 200, i + 80)); }
  check(after === before, 'the board is exactly as it was');
  check(errors.length === 0, `no page errors${errors.length ? ': ' + errors.join(' | ') : ''}`);
  console.log('PASS');
}

main().then(() => { cleanup(); process.exit(0); }, (e) => { console.error(e.message || e); cleanup(); process.exit(1); });
