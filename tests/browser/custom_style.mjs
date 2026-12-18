// Custom style (Labs switch custom_style), end to end in headless Chrome.
//
//   node tests/browser/custom_style.mjs [shots-dir]
//
// Starts a dev server on a throwaway starter board (a free port, a temp
// database), then, as a person and as their agent would:
//   - with the switch off: no style, no hooks, no /api/style request, and the
//     board's computed styles are the plain Classic/Alternate ones;
//   - on with no style: still exactly Classic;
//   - an agent's PUT /api/style shows on the open page without a reload, and
//     tokens written under the style root win in Classic and Alternate, light
//     and dark (explicit and following the system);
//   - hostile CSS applied from Settings: the safe parts show, the server lists
//     what it removed, and no request leaves 127.0.0.1 (a control proves the
//     monitor sees one from unsanitized CSS);
//   - Undo, Clear and Revert; unapplied edits survive an agent's change;
//   - Esc x3 pauses a style that hides Settings, across a reload, until the
//     style changes;
//   - switched off again: exactly Classic, the style kept on the server.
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
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'agenda-custom-style-board-'));
  const child = spawn(path.join(ROOT, 'scripts', 'dev.sh'), ['--fresh', '--no-open'], {
    cwd: ROOT, env: { ...process.env, AGENDA_DEV_PORT: String(port), AGENDA_DEV_DB: path.join(dir, 'board.db'),
      CLAUDE_CONFIG_DIR: fs.mkdtempSync(path.join(os.tmpdir(), 'agenda-custom-style-claude-')) },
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
  const profile = fs.mkdtempSync(path.join(os.tmpdir(), 'agenda-custom-style-chrome-'));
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
  if (panel) await evaluate(`document.getElementById('setting-custom-style').scrollIntoView({ block: 'center' })`);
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
const hooks = () => evaluate(`[!!document.getElementById('custom-style'), document.documentElement.hasAttribute('data-custom-style'),
  document.documentElement.getAttribute('data-scheme')]`);
const ROOT_SEL = ':root[data-custom-style][data-scheme]';
const TOKENS = `${ROOT_SEL} { --radius: 3px; --card-title-size: 13px; --card-gap: 30px; }
:root[data-custom-style][data-scheme="light"] { --bg: rgb(250, 240, 230); }
:root[data-custom-style][data-scheme="dark"] { --bg: rgb(1, 2, 3); }
${ROOT_SEL} .todo.flagged .todo-text { font-weight: 700; }`;
const HOSTILE = `@import url("https://example.invalid/import.css");
@font-face { font-family: Leak; src: url("https://example.invalid/font.woff2"); }
body { background-image: url("https://example.invalid/bg.png"); }
.card-title { background: image-set("https://example.invalid/set.png" 1x); }
${ROOT_SEL} { --leak: url(//example.invalid/var.png); --radius: 3px; }
.card { background-image: var(--leak); }
.card { border-image: u\\72l("https://example.invalid/escaped.png") 30; }
${ROOT_SEL} .card { outline: 2px dashed var(--accent); outline-offset: 3px; }`;
const tokenState = () => evaluate(`JSON.stringify([getComputedStyle(document.querySelector('.card:not(.add-card)')).borderTopLeftRadius,
  getComputedStyle(document.querySelector('.card-title')).fontSize, getComputedStyle(document.querySelector('.row-track')).columnGap,
  getComputedStyle(document.body).backgroundColor])`);

async function main() {
  const base = await startServer();
  cdp = new CDP(await startChrome());
  await cdp.open();
  const { targetId } = await cdp.send('Target.createTarget', { url: 'about:blank' });
  ({ sessionId: sid } = await cdp.send('Target.attachToTarget', { targetId, flatten: true }));
  const requests = [];
  const gets = [];
  const errors = [];
  cdp.listeners.push(msg => {
    if (msg.sessionId !== sid) return;
    if (msg.method === 'Network.requestWillBeSent') {
      requests.push(msg.params.request.url);
      if (msg.params.request.method === 'GET') gets.push(msg.params.request.url);
    }
    if (msg.method === 'Runtime.exceptionThrown') errors.push(msg.params.exceptionDetails.exception?.description || msg.params.exceptionDetails.text);
  });
  await S('Page.enable'); await S('Runtime.enable'); await S('Network.enable');
  await S('Network.setCacheDisabled', { cacheDisabled: true });
  const scheme = (v) => S('Emulation.setEmulatedMedia', { features: [{ name: 'prefers-color-scheme', value: v }] });
  await scheme('light');
  const load = async (q = '') => {
    await S('Page.navigate', { url: base + '/' + q });
    await waitFor(() => evaluate(`!!document.querySelector('.card .todo') && !!document.querySelector('[data-feature="custom_style"]')`), 20000, 'board + features');
    await sleep(500);
  };
  const remote = () => requests.filter(u => !u.startsWith(base) && !u.startsWith('data:') && !u.startsWith('about:'));
  const styleRequests = () => gets.filter(u => u.startsWith(base + '/api/style')).length;
  const put = (css, summary = 'test', source = 'agent') => evaluate(`fetch('/api/style', { method: 'PUT',
    headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(${JSON.stringify({ css, summary, source })}) }).then(r => r.json())`);
  const shown = (text) => waitFor(async () => (await evaluate(`document.getElementById('custom-style')?.textContent || ''`)).includes(text), 5000, `style containing ${text}`);
  const look = async (name) => { await openSettings(); await click(`[data-look-btn="${name}"]`); };

  await load();
  console.log('Switch off (as shipped)');
  const classic = await styles();
  check(JSON.stringify(await hooks()) === '[false,false,null]', 'no style element, no hooks on <html>');
  await openSettings();
  check(await evaluate(`document.getElementById('setting-custom-style').hidden`), 'Settings section hidden');
  await click('[data-look-btn="alternate"]');
  const alternate = await styles();
  check(alternate !== classic, 'Alternate still works');
  await click('[data-look-btn="classic"]');
  check(await styles() === classic, 'back to Classic exactly');
  await put('.card { outline: 5px solid red; }', 'stored while off');
  await sleep(800);
  check(JSON.stringify(await hooks()) === '[false,false,null]' && await styles() === classic, 'a style stored while off does not show');
  check(styleRequests() === 0, 'no /api/style request while off');

  console.log('Switch on');
  await put('', 'empty');
  await click('#feature-custom_style');
  await waitFor(async () => (await hooks())[1], 5000, 'hooks on');
  check(await evaluate(`!document.getElementById('setting-custom-style').hidden`), 'Settings section shown');
  check(await styles() === classic, 'on, no style: still Classic exactly');
  check((await hooks())[2] === 'light', 'data-scheme="light"');
  await shot('settings-empty-light', true);

  console.log('An agent changes the style (live, no reload)');
  await evaluate('window.__sameLoad = 1');
  await put(TOKENS, 'Square corners, small titles, warm paper');
  await shown('--card-gap');
  check(await evaluate('window.__sameLoad === 1'), 'picked up live, without a reload');
  const lightClassic = await tokenState();
  check(lightClassic === JSON.stringify(['3px', '13px', '30px', 'rgb(250, 240, 230)']), `tokens win in Classic light ${lightClassic}`);
  check((await evaluate(`document.getElementById('custom-style-css').value`)).includes('--card-gap'), 'Settings box shows the new style');
  check(/Changed by your agent/.test(await evaluate(`document.getElementById('custom-style-status').textContent`)), 'status names the agent');
  await shot('settings-agent-style-light', true);
  await closeSettings();
  await shot('board-agent-style-light');
  await look('alternate');
  check(await tokenState() === lightClassic, 'tokens win in Alternate light');
  await click('[data-theme-btn="dark"]');
  const darkState = JSON.stringify(['3px', '13px', '30px', 'rgb(1, 2, 3)']);
  check(await tokenState() === darkState, 'tokens win in Alternate dark (explicit)');
  await click('[data-look-btn="classic"]');
  check(await tokenState() === darkState, 'tokens win in Classic dark (explicit)');
  await shot('settings-agent-style-dark', true);
  await closeSettings();
  await shot('board-agent-style-dark');
  await openSettings();
  await click('[data-theme-btn="auto"]');
  await scheme('dark');
  await sleep(300);
  check((await hooks())[2] === 'dark' && await tokenState() === darkState, 'follows the system into dark (Classic)');
  await click('[data-look-btn="alternate"]');
  check(await tokenState() === darkState, 'and Alternate');
  await click('[data-look-btn="classic"]');
  await scheme('light');
  await sleep(300);
  check((await hooks())[2] === 'light' && await tokenState() === lightClassic, 'and back to light');

  console.log('Hostile CSS from Settings, kept local');
  const remoteBefore = remote().length;
  await evaluate(`(() => { const t = document.getElementById('custom-style-css'); t.focus(); t.value = ${JSON.stringify(HOSTILE)};
    t.dispatchEvent(new Event('input', { bubbles: true })); })()`);
  check(/Not applied yet/.test(await evaluate(`document.getElementById('custom-style-status').textContent`)), 'edits wait for Apply');
  await click('#custom-style-apply');
  await shown('dashed');
  const applied = await evaluate(`document.getElementById('custom-style').textContent`);
  check(!applied.includes('example.invalid') && !applied.includes('\\\\'), 'remote parts never reach the page');
  check(!(await evaluate(`document.getElementById('custom-style-css').value`)).includes('example.invalid'), 'the box shows the cleaned style');
  check(/6 parts removed/.test(await evaluate(`document.getElementById('custom-style-status').textContent`)), 'status lists what was removed');
  check(await evaluate(`getComputedStyle(document.querySelector('.card')).outlineStyle === 'dashed'`), 'safe parts show');
  await shot('settings-removed-light', true);
  check(remote().length === remoteBefore, `no request left 127.0.0.1 (${remote().join(', ') || 'none'})`);

  console.log('Undo, Clear, Revert');
  await click('#custom-style-undo');
  await shown('--card-gap');
  check(await tokenState() === lightClassic, 'Undo brings back the agent\'s style');
  await click('#custom-style-clear');
  await waitFor(async () => !(await hooks())[0], 5000, 'cleared');
  check(await styles() === classic, 'Clear: exactly Classic');
  await click('#custom-style-undo');
  await shown('--card-gap');
  await evaluate(`(() => { const t = document.getElementById('custom-style-css'); t.value += '\\n/* mine */';
    t.dispatchEvent(new Event('input', { bubbles: true })); })()`);
  await put(TOKENS.replace('13px', '12px'), 'Even smaller titles');
  await waitFor(async () => (await tokenState()).includes('12px'), 5000, 'agent change while editing');
  check((await evaluate(`document.getElementById('custom-style-css').value`)).includes('/* mine */'), 'unapplied edits survive an agent change');
  check(/changed while you were editing/.test(await evaluate(`document.getElementById('custom-style-status').textContent`)), 'and the status says so');
  await click('#custom-style-revert');
  check(!(await evaluate(`document.getElementById('custom-style-css').value`)).includes('/* mine */'), 'Revert drops the edits');

  console.log('Esc x3');
  await put(`${ROOT_SEL} #settings-pane { display: none !important; }`, 'Hide settings');
  await waitFor(() => evaluate(`getComputedStyle(document.getElementById('settings-pane')).display === 'none'`), 5000, 'settings hidden');
  for (let i = 0; i < 3; i++) await key('Escape');
  await sleep(200);
  check(await evaluate(`!document.getElementById('custom-style') && getComputedStyle(document.getElementById('settings-pane')).display !== 'none'`),
    'Esc x3 paused the style');
  await load();
  check(!(await hooks())[0], 'still paused after a reload');
  await load('?safe');
  check(!(await hooks())[0], '?safe skips it too');
  await load();
  await put(TOKENS, 'Back to the good one');
  await shown('--card-gap');
  check(true, 'a new version ends the pause');

  console.log('Reload');
  await load();
  check(await tokenState() === lightClassic, 'style applies on reload');

  console.log('Switch off again');
  await openSettings();
  await click('#feature-custom_style');
  await waitFor(async () => !(await hooks())[1], 5000, 'hooks off');
  check(JSON.stringify(await hooks()) === '[false,false,null]', 'no style, no hooks');
  check(await styles() === classic, 'switch off = Classic exactly');
  check(await evaluate(`document.getElementById('setting-custom-style').hidden`), 'section hidden');
  await click('[data-look-btn="alternate"]');
  check(await styles() === alternate, 'and Alternate exactly');
  await click('[data-look-btn="classic"]');
  await load();
  check(JSON.stringify(await hooks()) === '[false,false,null]' && await styles() === classic, 'off after reload: Classic exactly');
  check(await evaluate(`localStorage.getItem('agenda.customStyle')`) === null, 'no cached copy while off');
  check((await evaluate(`fetch('/api/style').then(r => r.json()).then(d => d.css)`)).includes('--card-gap'), 'the style is kept on the server');

  console.log('Control: the monitor does see a CSS fetch');
  await evaluate(`(() => { const s = document.createElement('style'); s.textContent = 'body { background-image: url("https://example.invalid/control.png"); }'; document.head.appendChild(s); })()`);
  await waitFor(() => remote().some(u => u.includes('control.png')), 5000, 'control request seen');
  check(true, 'an unsanitized rule is caught by the same monitor');

  check(errors.length === 0, `no page errors${errors.length ? ': ' + errors.join(' | ') : ''}`);
  console.log('PASS');
}

main().then(() => { cleanup(); process.exit(0); }, (e) => { console.error(e.message || e); cleanup(); process.exit(1); });
