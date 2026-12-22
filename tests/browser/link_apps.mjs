// Settings › This Mac › Open links in, end to end in headless Chrome.
//
//   node tests/browser/link_apps.mjs [shots-dir]
//
// Starts a dev server on a throwaway starter board and plays the Mac app's
// side of the settings bridge with a stand-in, then checks that:
//   - in a browser, and in the Mac app before anyone adds a site, a brief and
//     a note show their links exactly as before, and nothing is requested;
//   - adding and removing a site works, and its links say where they open;
//   - Learn Agenda's step about it shows in the Mac app and is skipped elsewhere.
// Where a link really goes is the Mac app's part (LinkAppsTests.swift).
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
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'agenda-link-apps-board-'));
  const child = spawn(path.join(ROOT, 'scripts', 'dev.sh'), ['--fresh', '--no-open'], {
    cwd: ROOT, env: { ...process.env, AGENDA_DEV_PORT: String(port), AGENDA_DEV_DB: path.join(dir, 'board.db'),
      CLAUDE_CONFIG_DIR: fs.mkdtempSync(path.join(os.tmpdir(), 'agenda-link-apps-claude-')) },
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
  const profile = fs.mkdtempSync(path.join(os.tmpdir(), 'agenda-link-apps-chrome-'));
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

// Stands in for the Mac app. It knows the list as LinkApps keeps it, and
// "chooses" Example.app, or nothing when window.cancelPanel is set.
const BRIDGE = `(() => {
  const apps = () => JSON.parse(sessionStorage.getItem('apps') || '[]');
  const state = () => ({ version: '1.2.3', build: '45', localAddress: location.origin + '/',
    sync: { available: false, enabled: false, status: null },
    launchAtLogin: { available: false, enabled: false, message: 'Not available here.', needsApproval: false },
    canCheckForUpdates: false, linkApps: apps() });
  window.webkit = { messageHandlers: { agendaSettings: { postMessage: async m => {
    if (m.action === 'addLinkApp' && !window.cancelPanel) {
      let u; try { u = new URL(m.value); } catch { throw "That isn't a web address. Try one like https://example.com"; }
      sessionStorage.setItem('apps', JSON.stringify([...apps(), { address: u.origin + u.pathname, app: 'Example', installed: true }]));
    }
    if (m.action === 'removeLinkApp') sessionStorage.setItem('apps', JSON.stringify(apps().filter(a => a.address !== m.value)));
    return state();
  } } } };
})()`;

async function main() {
  const base = await startServer();
  const post = async (url, body) => (await fetch(base + url, { method: 'POST',
    headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(body) })).json();
  const { projects } = await (await fetch(base + '/api/projects')).json();
  const project = Object.values(projects).flat()[0];
  const todo = (await post('/api/todos', { project_id: project.id, text: 'Read the draft',
    brief: 'Say which version to keep.\n\n- [Open the draft](https://docs.example.com/#/p/draft%2Fone)\n- [Compare the figures](https://figures.example.org/7)' })).id;
  await post(`/api/todos/${todo}/notes`, { text: 'Also see https://docs.example.com/#/p/older', author: 'agent' });

  cdp = new CDP(await startChrome());
  await cdp.open();
  const { targetId } = await cdp.send('Target.createTarget', { url: 'about:blank' });
  ({ sessionId: sid } = await cdp.send('Target.attachToTarget', { targetId, flatten: true }));
  const outside = [], errors = [];
  cdp.listeners.push(msg => {
    if (msg.sessionId !== sid) return;
    if (msg.method === 'Network.requestWillBeSent' && !/^(data|blob):/.test(msg.params.request.url) && !msg.params.request.url.startsWith(base)) outside.push(msg.params.request.url);
    if (msg.method === 'Runtime.exceptionThrown') errors.push(msg.params.exceptionDetails.exception?.description || msg.params.exceptionDetails.text);
  });
  await S('Page.enable'); await S('Runtime.enable'); await S('Network.enable');
  const scheme = (v) => S('Emulation.setEmulatedMedia', { features: [{ name: 'prefers-color-scheme', value: v }] });
  await scheme('light');
  const load = async () => {
    await S('Page.navigate', { url: 'about:blank' });
    await S('Page.navigate', { url: base + '/' });
    await waitFor(() => evaluate(`typeof _boardReady !== 'undefined' && _boardReady`), 20000, 'the board');
    await sleep(300);
  };
  const openTodo = async () => {
    await evaluate(`agendaOpenTodo(${todo})`);
    await waitFor(() => evaluate(`document.getElementById('project-modal').open`), 5000, "the todo's window");
  };
  // The brief and the notes as drawn, times left out.
  const drawn = () => evaluate(`document.getElementById('f-brief-view').innerHTML + '|' +
    [...document.querySelectorAll('#notes-list a')].map(a => a.outerHTML).join('|')`);
  const titles = () => evaluate(`[...document.querySelectorAll('#f-brief-view a.md-button, #notes-list a')].map(a => a.title)`);
  // The header's buttons sit in a tray behind "…".
  const gear = async () => {
    if (!await evaluate(`document.getElementById('header-tray').classList.contains('open')`)) await click('#more-btn');
    await sleep(500);
    await click('#settings-btn');
  };
  const settings = async () => {
    await gear();
    await sleep(400);
    await evaluate(`document.getElementById('setting-link-apps').scrollIntoView({ block: 'center' })`);
  };
  const listed = () => evaluate(`[...document.querySelectorAll('#setting-link-apps-list span')].map(s => s.textContent)`);
  const step = () => evaluate(`(() => { const s = window.__tutorial.snapshot(); return s.phase === 'step' ? s.step : ''; })()`);
  const next = async () => { await sleep(600); await click('[data-tutorial-ui] [data-tut="next"]'); };  // once the card has settled
  // Play Settings' chapter up to the step after Other devices.
  const afterOtherDevices = async () => {
    await evaluate(`Tutorial.startChapter('settings')`);
    for (let i = 0; i < 40 && (await step()) !== 'other-devices'; i++) {
      const at = await waitFor(step, 8000, 'a tutorial step');
      if (at === 'open-settings') await gear();
      else if (at === 'edit-rows') await click('#setting-edit-rows');
      else if (at === 'rows-done') await click('#rows-edit-bar [data-rows="done"]');
      else await next();
      await waitFor(async () => { const n = await step(); return n && n !== at; }, 8000, `the step after ${at}`);
    }
    await next();
    return waitFor(async () => { const n = await step(); return n && n !== 'other-devices' ? n : null; }, 8000, 'the next step');
  };

  const leaveTutorial = async () => {
    await click('[data-tutorial-ui] [data-tut="menu"]'); await click('[data-tutorial-ui] [data-tut="exit"]'); await sleep(600);
  };

  console.log('In a browser');
  await load(); await openTodo();
  const plain = await drawn();
  check(plain.includes('md-button') && !plain.includes('title='), 'links are drawn as they always were');
  await click('#f-cancel');
  check(await evaluate(`document.getElementById('setting-link-apps').hidden`), 'there is no setting for it');
  check(await afterOtherDevices() === 'replay', 'Learn Agenda skips its step');
  await leaveTutorial();

  console.log('In the Mac app, nothing set up');
  await S('Page.addScriptToEvaluateOnNewDocument', { source: BRIDGE });
  await load(); await openTodo();
  check(await drawn() === plain, 'links are drawn exactly as in a browser');
  await shot('todo-before');
  await click('#f-cancel');
  await settings();
  check(JSON.stringify(await listed()) === '["Your browser"]', 'every link opens in the browser');
  check(await evaluate(`document.getElementById('setting-link-app-form').hidden`), 'one line and one button in Settings');
  await shot('settings-before-light');

  console.log('Adding a site');
  await click('#setting-link-app-add');
  await insert('nonsense');
  await click('#setting-link-app-form button');
  await waitFor(() => evaluate(`document.querySelector('#toast.show')?.textContent.includes("That isn't a web address")`), 5000, 'why it was refused');
  check((await listed()).length === 1, 'something that is no address is refused, and says why');
  await evaluate(`document.getElementById('setting-link-app-address').value = ''; window.cancelPanel = true`);
  await evaluate(`document.getElementById('setting-link-app-address').focus()`);
  await insert('https://docs.example.com/#/p/anything');
  await shot('settings-adding');
  await click('#setting-link-app-form button');
  check((await listed()).length === 1 && await evaluate(`document.getElementById('setting-link-app-address').value !== ''`), 'cancelling the app panel changes nothing');
  await evaluate('window.cancelPanel = false');
  await click('#setting-link-app-form button');
  check(JSON.stringify(await listed()) === '["docs.example.com: Example","Everything else: your browser"]', 'the site and its app are listed');
  await sleep(5500);  // the refusal's toast
  await shot('settings-added-light'); await scheme('dark'); await shot('settings-added-dark'); await scheme('light');
  await click('#settings-close');

  console.log('Its links');
  for (const when of ['at once', 'after a reload']) {
    if (when !== 'at once') await load();
    await openTodo();
    check(JSON.stringify(await titles()) === '["Opens in Example","","Opens in Example"]', `${when}, only that site's links say where they open`);
    check((await drawn()).replaceAll(' title="Opens in Example"', '') === plain, `${when}, nothing else about them changes`);
    if (when === 'at once') { await shot('todo-after-light'); await scheme('dark'); await shot('todo-after-dark'); await scheme('light'); }
    await click('#f-cancel');
  }

  console.log('Learn Agenda');
  check(await afterOtherDevices() === 'link-apps', 'the step shows in the Mac app');
  await shot('tutorial-light'); await scheme('dark'); await shot('tutorial-dark'); await scheme('light');
  await leaveTutorial(); await load();

  console.log('Removing it');
  await settings();
  await click('#setting-link-apps-list button');
  check(JSON.stringify(await listed()) === '["Your browser"]', 'back to the browser');
  await click('#settings-close');
  await openTodo();
  check(await drawn() === plain, 'and links are as they were');

  check(outside.length === 0, `no request to any other site (${outside.join(', ') || 'none'})`);
  check(errors.length === 0, `no page errors${errors.length ? ': ' + errors.join(' | ') : ''}`);
  console.log('PASS');
}

async function insert(text) { await S('Input.insertText', { text }); }

main().then(() => { cleanup(); process.exit(0); }, (e) => { console.error(e.message || e); cleanup(); process.exit(1); });
