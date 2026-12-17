// Appearance panel (Labs switch appearance_panel), end to end in headless Chrome.
//
//   node tests/browser/appearance_panel.mjs [shots-dir]
//
// Starts a dev server on a throwaway starter board (a free port, a temp
// database), then, the way a person would in Settings: turns the switch on,
// round-trips every preset, changes each control, types hostile custom CSS,
// reloads, tries dark mode, uses Esc ×3 safe mode, and turns the switch off.
// Checks along the way:
//   - with the switch off, and on with nothing changed, the board's computed
//     styles are exactly the classic ones;
//   - presets set the saved look and are marked active; custom CSS survives a
//     reload and a preset change;
//   - no request leaves 127.0.0.1 while the hostile CSS is applied (and, as a
//     control, the same monitor does see a request from an unsanitized rule);
//   - turning the switch off brings back Classic/Alternate and Classic's exact
//     computed styles, keeping the panel's saved choices.
// Screenshots go to shots-dir. No dependencies: Node 22's WebSocket speaks the
// Chrome DevTools Protocol. Set CHROME to the browser binary if it isn't found.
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
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'agenda-appearance-board-'));
  const child = spawn(path.join(ROOT, 'scripts', 'dev.sh'), ['--fresh', '--no-open'], {
    cwd: ROOT, env: { ...process.env, AGENDA_DEV_PORT: String(port), AGENDA_DEV_DB: path.join(dir, 'board.db') },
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
  const profile = fs.mkdtempSync(path.join(os.tmpdir(), 'agenda-appearance-chrome-'));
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
async function key(k) {
  for (const type of ['keyDown', 'keyUp']) {
    await S('Input.dispatchKeyEvent', { type, key: k, code: k, windowsVirtualKeyCode: k === 'Escape' ? 27 : 0 });
  }
}
const paneOpen = () => evaluate(`!document.getElementById('settings-pane').classList.contains('hidden')`);
async function openSettings() {
  if (await paneOpen()) return;
  if (!(await evaluate(`document.getElementById('header-tray').classList.contains('open')`))) {
    await click('#more-btn');
    await sleep(300);
  }
  await click('#settings-btn');
  await waitFor(paneOpen, 3000, 'settings open');
  await sleep(300);
}
async function closeSettings() {
  if (!(await paneOpen())) return;
  await click('#settings-close');
  await sleep(300);
}
let shotN = 0;
async function shot(name, panel = false) {
  if (!SHOTS) return;
  if (panel) await evaluate(`document.getElementById('setting-look').parentElement.scrollIntoView({ block: 'start' })`);
  await sleep(300);
  const { data } = await S('Page.captureScreenshot', { format: 'png' });
  const file = path.join(SHOTS, `${String(++shotN).padStart(2, '0')}-${name}.png`);
  fs.writeFileSync(file, Buffer.from(data, 'base64'));
}
function check(ok, what) {
  if (!ok) throw new Error(`FAILED: ${what}`);
  console.log(`  ok  ${what}`);
}

// Computed styles of the board's main surfaces: the "looks exactly the same" yardstick.
const STYLES = `(() => {
  const pick = (sel, props) => { const n = document.querySelector(sel); if (!n) return null;
    const cs = getComputedStyle(n); return Object.fromEntries(props.map(p => [p, cs.getPropertyValue(p)])); };
  const vars = ['--accent', '--sans', '--serif', '--radius', '--radius-sm', '--card-min-h', '--bg', '--text', '--link'];
  return JSON.stringify({
    root: pick(':root', vars),
    body: pick('body', ['font-family', 'font-size', 'background-color', 'color']),
    card: pick('.card:not(.add-card)', ['border-radius', 'min-height', 'background-color', 'box-shadow']),
    title: pick('.card-title', ['font-family', 'font-size', 'font-weight', 'letter-spacing']),
    row: pick('.row-title', ['font-family', 'font-size']),
    track: pick('.row-track', ['gap', 'padding-top', 'padding-bottom']),
    todo: pick('.todo', ['padding-top', 'padding-bottom']),
    todoText: pick('.todo-text', ['font-size', 'font-family']),
  });
})()`;
const styles = () => evaluate(STYLES);
const ownStyles = () => evaluate(`[!!document.getElementById('appearance-style'), !!document.getElementById('appearance-custom-css')]`);

const HOSTILE = `@import url("https://example.invalid/import.css");
@font-face { font-family: Leak; src: url("https://example.invalid/font.woff2"); }
body { background-image: url("https://example.invalid/bg.png"); }
.card-title { font-family: Leak, serif; background: image-set("https://example.invalid/set.png" 1x); }
:root { --leak: url(//example.invalid/var.png); }
.card { background-image: var(--leak); }
.card { border-image: u\\72l("https://example.invalid/escaped.png") 30; }
.card { outline: 2px dashed var(--accent); outline-offset: 3px; }`;

async function main() {
  const base = await startServer();
  cdp = new CDP(await startChrome());
  await cdp.open();
  const { targetId } = await cdp.send('Target.createTarget', { url: 'about:blank' });
  ({ sessionId: sid } = await cdp.send('Target.attachToTarget', { targetId, flatten: true }));
  const requests = [];
  const errors = [];
  cdp.listeners.push(msg => {
    if (msg.sessionId !== sid) return;
    if (msg.method === 'Network.requestWillBeSent') requests.push(msg.params.request.url);
    if (msg.method === 'Runtime.exceptionThrown') errors.push(msg.params.exceptionDetails.exception?.description || msg.params.exceptionDetails.text);
  });
  await S('Page.enable'); await S('Runtime.enable'); await S('Network.enable');
  await S('Network.setCacheDisabled', { cacheDisabled: true });
  await S('Emulation.setEmulatedMedia', { features: [{ name: 'prefers-color-scheme', value: 'light' }] });
  const load = async (q = '') => {
    await S('Page.navigate', { url: base + '/' + q });
    await waitFor(() => evaluate(`!!document.querySelector('.card .todo') && !!document.querySelector('[data-feature="appearance_panel"]')`), 20000, 'board + features');
    await sleep(400);
  };
  const remote = () => requests.filter(u => !u.startsWith(base) && !u.startsWith('data:') && !u.startsWith('about:'));

  await load();
  console.log('Switch off (as shipped)');
  const classic = await styles();
  check(JSON.stringify(await ownStyles()) === '[false,false]', 'no panel styles on the page');
  await shot('classic-board-light');
  await openSettings();
  check(await evaluate(`!document.getElementById('setting-look').hidden && document.getElementById('setting-appearance-panel').hidden`),
    'Classic/Alternate buttons shown, panel hidden');
  await click('[data-look-btn="alternate"]');
  const alternate = await styles();
  check(alternate !== classic, 'old switch: Alternate still works');
  await shot('alternate-old-switch-light');
  await click('[data-look-btn="classic"]');
  check(await styles() === classic, 'old switch: back to Classic exactly');

  console.log('Switch on');
  await click('#feature-appearance_panel');
  check(await evaluate(`document.getElementById('setting-look').hidden && !document.getElementById('setting-appearance-panel').hidden`),
    'panel replaces the Classic/Alternate buttons');
  check(await styles() === classic, 'on, nothing changed: still Classic exactly');
  check(await evaluate(`document.querySelector('[data-appearance-preset="classic"]').classList.contains('active')`), 'Classic preset marked');

  for (const name of ['alternate', 'compact', 'classic']) {
    await click(`[data-appearance-preset="${name}"]`);
    const [look, active] = await evaluate(`[JSON.parse(localStorage.getItem('agenda.settings')).look,
      document.querySelector('[data-appearance-preset].active')?.dataset.appearancePreset]`);
    check(active === name && look === (name === 'alternate' ? 'alternate' : 'classic'), `preset ${name} round-trips (look=${look})`);
    if (name === 'alternate') check(await styles() === alternate, 'Alternate preset = the old Alternate exactly');
    if (name === 'classic') check(await styles() === classic, 'Classic preset = Classic exactly');
    if (name === 'compact') await shot('compact-preset-light');
  }
  await shot('panel-light', true);

  console.log('Controls');
  await click('[data-appearance-preset="alternate"]');
  await click('[data-appearance="font:serif"]');
  await click('[data-appearance="size:large"]');
  await click('[data-appearance="corners:round"]');
  await click('[data-appearance="accent:#3d7f4c"]');
  const st = await evaluate(`JSON.parse(localStorage.getItem('agenda.appearance'))`);
  check(st.font === 'serif' && st.size === 'large' && st.corners === 'round' && st.accent === '#3d7f4c', 'controls saved');
  check(await evaluate(`!document.querySelector('[data-appearance-preset].active')`), 'no preset marked once customized');
  check(await evaluate(`getComputedStyle(document.querySelector('.card')).borderRadius`) === '18px', 'round corners applied');
  await shot('custom-mix-light');

  console.log('Custom CSS, kept local');
  const before = remote().length;
  await evaluate(`(() => { const d = document.querySelector('.appearance-advanced'); d.open = true;
    const t = document.getElementById('appearance-css'); t.focus(); t.value = ${JSON.stringify(HOSTILE)};
    t.dispatchEvent(new Event('input', { bubbles: true })); })()`);
  await sleep(1200);
  const applied = await evaluate(`document.getElementById('appearance-custom-css')?.textContent || ''`);
  check(applied.includes('dashed') && !applied.includes('example.invalid'), 'safe rules applied, remote ones stripped');
  check(await evaluate(`getComputedStyle(document.querySelector('.card')).outlineStyle === 'dashed'`), 'custom CSS visible on the board');
  check(/ignored/.test(await evaluate(`document.getElementById('appearance-css-status').textContent`)), 'panel says rules were ignored');
  await shot('custom-css-light', true);
  check(remote().length === before, `no request left 127.0.0.1 (${remote().join(', ') || 'none'})`);

  console.log('Reload');
  await load();
  check((await evaluate(`document.getElementById('appearance-custom-css')?.textContent || ''`)).includes('dashed'), 'custom CSS applies on reload');
  check(await evaluate(`document.documentElement.dataset.look`) === 'alternate', 'look kept on reload');
  check(remote().length === before, 'still no remote requests after reload');
  await openSettings();
  await click('[data-appearance-preset="compact"]');
  check((await evaluate(`JSON.parse(localStorage.getItem('agenda.appearance')).css`)).includes('dashed'), 'a preset keeps custom CSS');

  console.log('Dark');
  await click('[data-theme-btn="dark"]');
  await click('[data-appearance="accent:#6e4bb0"]');
  await shot('panel-dark', true);
  await closeSettings();
  await shot('compact-violet-board-dark');
  await openSettings();
  await click('[data-appearance-preset="alternate"]');
  await closeSettings();
  await shot('alternate-board-dark');
  await openSettings();
  await click('[data-theme-btn="light"]');

  console.log('Safe mode');
  await evaluate(`(() => { const t = document.getElementById('appearance-css'); t.focus();
    t.value = '#settings-pane { display: none !important; }'; t.dispatchEvent(new Event('input', { bubbles: true })); t.blur(); })()`);
  await sleep(600);
  check(await evaluate(`getComputedStyle(document.getElementById('settings-pane')).display === 'none'`), 'hostile CSS hid Settings');
  for (let i = 0; i < 3; i++) await key('Escape');
  await sleep(200);
  check(await evaluate(`!document.getElementById('appearance-custom-css') && getComputedStyle(document.getElementById('settings-pane')).display !== 'none'`),
    'Esc ×3 switched custom CSS off');
  await openSettings();
  await evaluate(`(() => { const t = document.getElementById('appearance-css'); t.value = ''; t.dispatchEvent(new Event('input', { bubbles: true })); })()`);
  await sleep(500);
  await evaluate(`(() => { const t = document.getElementById('appearance-css'); t.value = ${JSON.stringify(HOSTILE)}; t.dispatchEvent(new Event('input', { bubbles: true })); t.blur(); })()`);
  await sleep(600);
  check(await evaluate(`!!document.getElementById('appearance-custom-css')`), 'editing the CSS switches it back on');

  console.log('Switch off again');
  await click('#feature-appearance_panel');
  check(JSON.stringify(await ownStyles()) === '[false,false]', 'panel styles gone');
  check(await evaluate(`!document.getElementById('setting-look').hidden && document.querySelector('[data-look-btn="alternate"]').classList.contains('active')`),
    'Classic/Alternate buttons back, showing the base look');
  check(await styles() === alternate, 'switch off = the old Alternate exactly');
  await click('[data-look-btn="classic"]');
  check(await styles() === classic, 'and Classic exactly');
  check((await evaluate(`JSON.parse(localStorage.getItem('agenda.appearance')).css`)).includes('dashed'), 'saved choices kept while off');
  await load();
  check(JSON.stringify(await ownStyles()) === '[false,false]' && await styles() === classic, 'off after reload: Classic exactly');

  console.log('Control: the monitor does see a CSS fetch');
  await evaluate(`(() => { const s = document.createElement('style'); s.textContent = 'body { background-image: url("https://example.invalid/control.png"); }'; document.head.appendChild(s); })()`);
  await waitFor(() => remote().some(u => u.includes('control.png')), 5000, 'control request seen');
  check(true, 'an unsanitized rule is caught by the same monitor');

  check(errors.length === 0, `no page errors${errors.length ? ': ' + errors.join(' | ') : ''}`);
  console.log('PASS');
}

main().then(() => { cleanup(); process.exit(0); }, (e) => { console.error(e.message || e); cleanup(); process.exit(1); });
