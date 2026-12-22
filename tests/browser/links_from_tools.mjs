// Links other tools attach to todos, end to end in headless Chrome.
//
//   node tests/browser/links_from_tools.mjs [shots-dir]
//
// Starts a dev server on a throwaway starter board, sends links to it as a
// tool would, and checks the todo's window:
//   - with no links it is drawn, and asks the server, exactly as before;
//   - links show as buttons beside the brief's, never one the brief has;
//   - a todo with no brief gets them too, and many are folded;
//   - saving the todo doesn't write them into it;
//   - Learn Agenda's step about them shows only on such a todo.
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
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'agenda-tool-links-board-'));
  const child = spawn(path.join(ROOT, 'scripts', 'dev.sh'), ['--fresh', '--no-open'], {
    cwd: ROOT, env: { ...process.env, AGENDA_DEV_PORT: String(port), AGENDA_DEV_DB: path.join(dir, 'board.db'),
      CLAUDE_CONFIG_DIR: fs.mkdtempSync(path.join(os.tmpdir(), 'agenda-tool-links-claude-')) },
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
  const profile = fs.mkdtempSync(path.join(os.tmpdir(), 'agenda-tool-links-chrome-'));
  const child = spawn(chromePath(), [
    '--headless=new', `--remote-debugging-port=${port}`, `--user-data-dir=${profile}`, '--use-mock-keychain', '--password-store=basic',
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
  const send = async (method, url, body) => (await fetch(base + url, { method,
    headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(body) })).json();
  const todos = async () => Object.values((await (await fetch(base + '/api/projects')).json()).projects).flat().flatMap(p => p.todos);
  const project = (await todos())[0].project_id;
  const add = async (text, brief = '') => (await send('POST', '/api/todos', { project_id: project, text, brief })).id;
  const bare = await add('Pick a printer');
  const brief = await add('Read the June report', 'Say which figure to keep.\n\n- [Open the report](https://reports.example.com/#/r/2026%2Fjune)');

  cdp = new CDP(await startChrome());
  await cdp.open();
  const { targetId } = await cdp.send('Target.createTarget', { url: 'about:blank' });
  ({ sessionId: sid } = await cdp.send('Target.attachToTarget', { targetId, flatten: true }));
  let asked = [];
  const outside = [], errors = [];
  cdp.listeners.push(msg => {
    if (msg.sessionId !== sid) return;
    if (msg.method === 'Network.requestWillBeSent' && !/^(data|blob):/.test(msg.params.request.url)) {
      asked.push(msg.params.request.url.replace(base, ''));
      if (!msg.params.request.url.startsWith(base)) outside.push(msg.params.request.url);
    }
    if (msg.method === 'Runtime.exceptionThrown') errors.push(msg.params.exceptionDetails.exception?.description || msg.params.exceptionDetails.text);
  });
  await S('Page.enable'); await S('Runtime.enable'); await S('Network.enable');
  const scheme = (v) => S('Emulation.setEmulatedMedia', { features: [{ name: 'prefers-color-scheme', value: v }] });
  await scheme('light');
  await S('Page.navigate', { url: base + '/' });
  await waitFor(() => evaluate(`typeof _boardReady !== 'undefined' && _boardReady`), 20000, 'the board');
  const open = async (id) => {
    await evaluate(`agendaOpenTodo(${id})`);
    await waitFor(() => evaluate(`document.getElementById('project-modal').open && state.modalTodoId === ${id}`), 5000, "the todo's window");
  };
  const section = () => evaluate(`(() => { const s = document.getElementById('f-brief'); return s.hidden ? null : {
    label: document.getElementById('f-brief-label').textContent, edit: !document.getElementById('f-brief-toggle').hidden,
    buttons: [...s.querySelectorAll('a.md-button')].map(a => a.textContent),
    more: document.getElementById('f-brief-links-more')?.textContent || '' }; })()`);
  const same = (got, want, what) => check(JSON.stringify(got) === JSON.stringify(want), `${what}${JSON.stringify(got) === JSON.stringify(want) ? '' : ': ' + JSON.stringify(got)}`);

  console.log('No tool has sent anything');
  await sleep(500); asked = [];
  await open(bare);
  same(await section(), null, 'a todo without a brief has no such section');
  check(await evaluate(`!document.getElementById('f-brief-add').hidden`), 'and still offers to add one');
  await open(brief);
  same(await section(), { label: 'Brief', edit: true, buttons: ['Open the report'], more: '' }, 'a brief is as it was');
  await sleep(300);
  same(asked.filter(u => /links/.test(u)), [], 'the page asks for nothing new');
  check(outside.length === 0, 'and contacts no other site');

  console.log('A tool sends its links');
  const page = (n, title) => ({ url: `https://reports.example.com/#/r/2026%2F${n}`, title });
  await send('PUT', '/api/todo-links/reports', { links: [
    { todo: brief, ...page('june', 'June report') }, { todo: brief, ...page('may', 'May report, for comparison') },
    { todo: bare, ...page('printers', '<img src=x onerror=alert(1)> Printers compared, with a title that goes on for much longer than the window is wide') },
    ...[1, 2, 3, 4].map(n => ({ todo: bare, ...page(`quote${n}`, `Quote ${n}`) })) ] });
  await open(bare); await open(brief);
  same(await section(), { label: 'Brief', edit: true, buttons: ['Open the report', 'May report, for comparison'], more: '' },
    'the new page is a button beside the brief\'s, and the one the brief has is not repeated');
  await shot('with-brief-light'); await scheme('dark'); await shot('with-brief-dark'); await scheme('light');
  await click('#f-brief-toggle');
  check(await evaluate(`!document.getElementById('f-brief-input').value.includes('May report')`), 'it is not part of the brief being edited');
  await click('#f-brief-toggle');

  await open(bare);
  const few = await section();
  same([few.label, few.edit, few.buttons.length, few.more], ['Links', false, 3, '2 more'], 'a todo without a brief gets them too, the rest folded');
  check(few.buttons[0].startsWith('<img src=x') && await evaluate(`!document.querySelector('#f-brief-links img')`), 'a title is only ever text');
  check(await evaluate(`(() => { const b = document.querySelector('#project-modal .modal-body'), edge = b.getBoundingClientRect().right;
    return b.scrollWidth <= b.clientWidth + 1 && [...document.querySelectorAll('#f-brief, #f-brief-links a')].every(e => e.getBoundingClientRect().right <= edge); })()`), 'a long title stays inside the window');
  check(await evaluate(`!document.getElementById('f-brief-add').hidden`), 'and a brief can still be added');
  await shot('no-brief-light'); await scheme('dark'); await shot('no-brief-dark'); await scheme('light');
  await click('#f-brief-links-more');
  same((await section()).buttons.length, 5, '"2 more" shows the rest');
  await click('#f-save');
  await waitFor(async () => !(await evaluate(`document.getElementById('project-modal').open`)), 5000, 'saving');
  same((await todos()).find(t => t.id === bare).brief, '', 'saving the todo writes none of it into the todo');

  console.log('Learn Agenda');
  const step = () => evaluate(`(() => { const s = window.__tutorial.snapshot(); return s.phase === 'step' ? s.step : ''; })()`);
  const leave = async () => { await click('[data-tutorial-ui] [data-tut="menu"]'); await click('[data-tutorial-ui] [data-tut="exit"]'); await sleep(600); };
  const afterTodoContext = async (id) => {
    await evaluate(`Tutorial.startChapter('context')`);
    for (let i = 0; i < 12; i++) {
      const at = await waitFor(step, 8000, 'a tutorial step');
      await sleep(600);
      if (at === 'todo-context') { await open(id); return waitFor(async () => { const n = await step(); return n && n !== at ? n : null; }, 8000, 'the step after it'); }
      await click('[data-tutorial-ui] [data-tut="skip"], [data-tutorial-ui] [data-tut="next"]');
      await waitFor(async () => { const n = await step(); return n && n !== at; }, 8000, `the step after ${at}`);
    }
    throw new Error('never reached the todo step');
  };
  same(await afterTodoContext((await todos()).find(t => t.id !== bare && t.id !== brief).id), 'close-todo', 'skips the step on an ordinary todo');
  await leave(); await evaluate(`document.getElementById('project-modal').close()`);
  same(await afterTodoContext(brief), 'todo-links', 'shows it on a todo that has some');
  await shot('tutorial-light'); await scheme('dark'); await shot('tutorial-dark'); await scheme('light');

  check(outside.length === 0, `no request to any other site (${outside.join(', ') || 'none'})`);
  check(errors.length === 0, `no page errors${errors.length ? ': ' + errors.join(' | ') : ''}`);
  console.log('PASS');
}

main().then(() => { cleanup(); process.exit(0); }, (e) => { console.error(e.message || e); cleanup(); process.exit(1); });
