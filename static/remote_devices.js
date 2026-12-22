// Use Agenda on your other devices (Settings › Other devices;
// docs/remote_devices.md). Tailscale setup, this Mac's ts.net
// name, pairing a device (QR code and copyable code, shown once) and the
// list of paired devices.
//
// Until the user presses Set up (or has saved a name or paired a device),
// the section is one line and a button, and Tailscale isn't asked anything.
// Everything the panel shows lives in `RD` and the panel is redrawn from it.
// The pairing code stays only in this page's memory, until Done or Settings
// closes.
// The QR encoder (static/vendor/qrcode-generator.js, MIT) is loaded only
// when a code is first drawn, and runs in the page: nothing is sent anywhere.
(function () {
  'use strict';
  const RD = {
    status: null,      // GET /api/remote
    loadedAt: 0,
    loading: null,
    pairing: null,     // POST /api/remote/devices result, until Done
    nameDraft: '',
    tsDraft: null,
    error: '',
    panel: null,       // the panel currently on screen
    open: false,       // the steps and devices are showing
  };

  const h = (...a) => el(...a);

  function load(force) {
    if (RD.loading) return RD.loading;
    if (!force && RD.status && Date.now() - RD.loadedAt < 60000) return Promise.resolve(RD.status);
    RD.loading = api('GET', '/api/remote')
      .then(s => { RD.status = s; RD.loadedAt = Date.now(); RD.error = ''; return s; })
      .catch(err => { RD.error = err.message || String(err); })
      .finally(() => { RD.loading = null; redraw(); });
    return RD.loading;
  }

  function redraw() {
    if (RD.panel && RD.panel.isConnected) draw(RD.panel);
  }

  function ago(iso) {
    if (!iso) return 'Not connected yet';
    const s = Math.max(0, (Date.now() - new Date(iso).getTime()) / 1000);
    if (s < 90) return 'Last seen just now';
    if (s < 3600) return `Last seen ${Math.round(s / 60)} min ago`;
    if (s < 86400) return `Last seen ${Math.round(s / 3600)} h ago`;
    return 'Last seen ' + new Date(iso).toLocaleDateString(undefined, { month: 'short', day: 'numeric', year: 'numeric' });
  }

  function copy(text, what) {
    navigator.clipboard.writeText(text).then(() => toast(`Copied ${what}`), () => toast(`Couldn't copy ${what}`));
  }

  let qrLib = null;
  function loadQr() {
    if (window.qrcode) return Promise.resolve(window.qrcode);
    if (!qrLib) {
      qrLib = new Promise((resolve, reject) => {
        const s = document.createElement('script');
        s.src = '/static/vendor/qrcode-generator.js';
        s.onload = () => resolve(window.qrcode);
        s.onerror = () => { qrLib = null; reject(new Error('QR encoder missing')); };
        document.head.appendChild(s);
      });
    }
    return qrLib;
  }

  // Dark modules on white with a quiet zone, in light and dark mode alike:
  // phone cameras read that reliably.
  function qrSvg(qrcode, text) {
    qrcode.stringToBytes = qrcode.stringToBytesFuncs['UTF-8'];
    const qr = qrcode(0, 'M');
    qr.addData(text, 'Byte');
    qr.make();
    const n = qr.getModuleCount(), q = 4, size = n + 2 * q;
    let d = '';
    for (let r = 0; r < n; r++) for (let c = 0; c < n; c++) if (qr.isDark(r, c)) d += `M${c + q} ${r + q}h1v1h-1z`;
    const ns = 'http://www.w3.org/2000/svg';
    const svg = document.createElementNS(ns, 'svg');
    svg.setAttribute('viewBox', `0 0 ${size} ${size}`);
    svg.setAttribute('role', 'img');
    svg.setAttribute('aria-label', 'Pairing QR code');
    svg.setAttribute('shape-rendering', 'crispEdges');
    const bg = document.createElementNS(ns, 'rect');
    bg.setAttribute('width', size); bg.setAttribute('height', size); bg.setAttribute('fill', '#fff');
    const p = document.createElementNS(ns, 'path');
    p.setAttribute('d', d); p.setAttribute('fill', '#000');
    svg.append(bg, p);
    return svg;
  }

  async function saveName(value) {
    try {
      const r = await api('PUT', '/api/remote/config', { tailscale_name: value });
      RD.tsDraft = null;
      if (RD.status) RD.status.tailscale_name = r.tailscale_name;
      toast('Saved this Mac’s Tailscale name');
    } catch (err) { RD.error = err.message.replace(/^.*-> \d+: /, ''); }
    redraw();
  }

  async function addDevice() {
    const name = RD.nameDraft.trim();
    if (!name) { RD.error = 'Give the device a name, like “Pixel”.'; redraw(); return; }
    try {
      RD.pairing = await api('POST', '/api/remote/devices', { name });
      RD.nameDraft = ''; RD.error = '';
      if (RD.status) RD.status.devices = [RD.pairing.device, ...(RD.status.devices || [])];
    } catch (err) { RD.error = err.message.replace(/^.*-> \d+: /, ''); }
    redraw();
  }

  async function revoke(dev) {
    try {
      const r = await api('DELETE', `/api/remote/devices/${dev.id}`);
      if (RD.status) RD.status.devices = r.devices;
      if (RD.pairing && RD.pairing.device.id === dev.id) RD.pairing = null;
      toast(`Removed ${dev.name}. It can’t reach this Mac any more.`);
    } catch (err) { RD.error = err.message.replace(/^.*-> \d+: /, ''); }
    redraw();
  }

  function setupSteps(s) {
    const detected = s.detected || {};
    const current = RD.tsDraft != null ? RD.tsDraft : (s.tailscale_name || detected.name || '');
    const input = h('input', { type: 'text', id: 'remote-ts-name', spellcheck: 'false', autocomplete: 'off',
      placeholder: 'Ends in ts.net', 'aria-label': 'This Mac’s Tailscale name', value: current });
    input.addEventListener('input', () => { RD.tsDraft = input.value; });
    input.addEventListener('keydown', e => { if (e.key === 'Enter') saveName(input.value); });
    const save = h('button', { type: 'button', class: 'rows-btn small', id: 'remote-ts-save' }, ['Save']);
    save.addEventListener('click', () => saveName(input.value));
    let note;
    if (s.tailscale_name && current === s.tailscale_name) note = 'Saved.';
    else if (detected.name) note = s.tailscale_name ? `Tailscale reports ${detected.name}.` : 'Found by Tailscale. Click Save to use it.';
    else note = (detected.error ? detected.error + ' ' : '') + 'Copy the name from the Tailscale app (it ends in ts.net).';
    const cmd = s.serve_command || 'tailscale serve --bg http://127.0.0.1:8552';
    const copyCmd = h('button', { type: 'button', class: 'rows-btn small ghost', id: 'remote-serve-copy' }, ['Copy']);
    copyCmd.addEventListener('click', () => copy(cmd, 'the command'));
    return h('ol', { class: 'remote-steps', id: 'remote-setup' }, [
      h('li', {}, ['Install ', h('b', {}, ['Tailscale']), ' on this Mac and on your phone, and sign in to the same account on both.']),
      h('li', {}, [
        'This Mac’s Tailscale name:',
        h('div', { class: 'remote-inline' }, [input, save]),
        h('span', { class: 'settings-hint' }, [note]),
      ]),
      h('li', {}, [
        'Run this once in Terminal. It shares Agenda with your own devices only:',
        h('div', { class: 'remote-inline' }, [h('code', { id: 'remote-serve-cmd' }, [cmd]), copyCmd]),
        h('span', { class: 'settings-hint' }, ['Never use ', h('code', {}, ['tailscale funnel']), ': that would put your board on the internet.']),
      ]),
    ]);
  }

  function pairingBox(p) {
    const box = h('div', { class: 'remote-pair', id: 'remote-pair' });
    const qrHolder = h('div', { class: 'remote-qr', id: 'remote-pair-qr' });
    loadQr().then(lib => { qrHolder.replaceChildren(qrSvg(lib, p.qr_text)); })
      .catch(() => { qrHolder.textContent = 'Couldn’t draw the QR code. Use the code below.'; });
    const code = h('input', { type: 'text', readonly: true, class: 'remote-code', id: 'remote-pair-code',
      value: p.code, 'aria-label': 'Pairing code' });
    code.addEventListener('focus', () => code.select());
    const copyBtn = h('button', { type: 'button', class: 'rows-btn small', id: 'remote-pair-copy' }, ['Copy code']);
    copyBtn.addEventListener('click', () => copy(p.code, 'the pairing code'));
    const done = h('button', { type: 'button', class: 'rows-btn small primary', id: 'remote-pair-done' }, ['Done']);
    done.addEventListener('click', () => { RD.pairing = null; redraw(); });
    box.append(
      h('div', { class: 'remote-pair-title' }, [`Pair ${p.device.name}`]),
      qrHolder,
      h('p', { class: 'settings-hint' }, ['Scan this with Agenda on the phone, or copy the code and paste it there. ',
        h('b', {}, ['It’s shown only this once']), ', and it lets the phone in, so don’t share it.']),
      h('div', { class: 'remote-inline' }, [code, copyBtn]),
      h('div', {}, [done]),
    );
    return box;
  }

  function deviceList(devices) {
    if (!devices.length) return h('p', { class: 'settings-hint', id: 'remote-device-list' }, ['No devices paired yet.']);
    return h('ul', { class: 'remote-devices', id: 'remote-device-list' }, devices.map(d => {
      const rm = h('button', { type: 'button', class: 'rows-btn small danger remote-device-remove' }, ['Remove']);
      rm.addEventListener('click', () => revoke(d));
      return h('li', { 'data-device-id': String(d.id) }, [
        h('span', { class: 'remote-device-name' }, [d.name]),
        h('span', { class: 'settings-hint' }, [ago(d.last_seen_at)]),
        rm,
      ]);
    }));
  }

  function draw(panel) {
    const s = RD.status;
    if (!s) {
      panel.replaceChildren(h('p', { class: 'settings-hint' }, [RD.error || 'Checking Tailscale…']));
      return;
    }
    const count = (s.devices || []).length;
    // The server's rule (remote_devices.enabled), kept current as devices
    // are added and removed here: a saved name and a paired device.
    const state = s.tailscale_name && count
      ? `Open: ${count === 1 ? 'one paired device' : count + ' paired devices'} can reach this Mac.`
      : 'Closed: no other device can reach this Mac yet.';
    const nameInput = h('input', { type: 'text', id: 'remote-device-name', autocomplete: 'off',
      placeholder: 'Device name, like Pixel', 'aria-label': 'Device name', value: RD.nameDraft, maxlength: '60' });
    nameInput.addEventListener('input', () => { RD.nameDraft = nameInput.value; });
    nameInput.addEventListener('keydown', e => { if (e.key === 'Enter') addDevice(); });
    const add = h('button', { type: 'button', class: 'rows-btn small', id: 'remote-device-add', disabled: !s.tailscale_name }, ['Add device']);
    add.addEventListener('click', addDevice);
    panel.replaceChildren(
      h('p', { class: 'settings-hint', id: 'remote-state' }, [state]),
      setupSteps(s),
      h('div', { class: 'remote-section-title' }, ['Paired devices']),
      RD.pairing ? pairingBox(RD.pairing) : h('div', { class: 'remote-inline', id: 'remote-add' }, [nameInput, add]),
      ...(s.tailscale_name || RD.pairing ? [] : [h('p', { class: 'settings-hint' }, ['Save this Mac’s Tailscale name first.'])]),
      ...(RD.error ? [h('p', { class: 'settings-hint remote-error', role: 'status' }, [RD.error])] : []),
      deviceList(s.devices || []),
    );
  }

  function panel() {
    const p = h('div', { class: 'remote-panel', id: 'remote-devices-panel' });
    RD.panel = p;
    draw(p);
    load(false);
    return p;
  }

  /** Fill Settings' Other devices section (called when Settings opens). */
  function mount() {
    const holder = document.getElementById('setting-other-devices-panel');
    const button = document.getElementById('setting-open-other-devices');
    if (!holder || !button) return;
    if (!button.dataset.wired) {
      button.dataset.wired = '1';
      button.addEventListener('click', () => { RD.open = true; mount(); });
    }
    button.hidden = RD.open;
    if (!RD.open) {
      holder.replaceChildren();
      RD.panel = null;
      // Already set up? Then show it at once. (detect=false: no Tailscale call.)
      api('GET', '/api/remote?detect=false').then(s => {
        if (!RD.open && (s.tailscale_name || (s.devices || []).length)) { RD.open = true; mount(); }
      }).catch(() => {});
      return;
    }
    if (!RD.panel || !RD.panel.isConnected) holder.replaceChildren(panel());
    else load(false);
  }

  // The code is shown once: closing Settings drops it. A section that was
  // never set up folds back to its one line.
  function forget() { RD.pairing = null; RD.error = ''; RD.status = null; RD.loadedAt = 0; RD.open = false; }

  window.RemoteDevices = { mount, panel, forget, _state: RD };
})();
