// Checks the volume sync with YouTube's own player, against a fake browser
// and a fake page.
//
//   node Extension/test/youtube.test.js Extension
const fs = require('fs'), vm = require('vm'), path = require('path');
const dir = process.argv[2] || 'Extension';
let failed = 0;
const check = (what, ok) => { console.log((ok ? 'PASS ' : 'FAIL ') + what); if (!ok) failed++; };
const tick = async (n = 8) => { for (let i = 0; i < n; i++) await new Promise(r => setImmediate(r)); };

// ---- the extension's background script ------------------------------------
async function background() {
  const store = {}, toTabs = [];
  let port = null, onMessage = null, onUpdated = null, timers = [];
  let tabs = [{ id: 7, title: 'Video', url: 'https://www.youtube.com/watch?v=x', audible: true, mutedInfo: { muted: false } }];
  const chrome = {
    runtime: { id: 'ext', lastError: null, getManifest: () => ({ version: '0.1.2' }), reload() {},
      connectNative: () => (port = { posted: [], msg: [], onMessage: { addListener: f => port.msg.push(f) },
        onDisconnect: { addListener() {} }, postMessage: m => port.posted.push(m) }),
      onMessage: { addListener: f => { onMessage = f; } }, onInstalled: { addListener() {} }, onStartup: { addListener() {} } },
    alarms: { create() {}, clear: async () => {}, onAlarm: { addListener() {} } },
    storage: { local: { get: async () => ({}), set: async () => {}, remove: async () => {} },
               session: { get: async () => ({ ...store }), set: async o => Object.assign(store, o), remove: async k => { delete store[k]; } } },
    tabs: { query: async () => tabs, update: async () => {},
      sendMessage: async (id, m, options) => { toTabs.push({ id, m, options }); },
      onUpdated: { addListener: f => { onUpdated = f; } }, onRemoved: { addListener() {} }, onCreated: { addListener() {} }, onReplaced: { addListener() {} } },
    scripting: { executeScript: async () => [] },
  };
  const ctx = { chrome, console, URL, Promise, Number, Math, JSON, Object, Map, Set, String, Boolean, Array, Date,
    setTimeout: (f) => { timers.push(f); return timers.length; }, clearTimeout: id => { timers[id - 1] = null; } };
  vm.createContext(ctx);
  ctx.importScripts = (file) => vm.runInContext(fs.readFileSync(path.join(dir, file), 'utf8'), ctx);
  vm.runInContext(fs.readFileSync(path.join(dir, 'background.js'), 'utf8'), ctx);
  const settle = async () => { for (let round = 0; round < 6; round++) { await tick(); const due = timers; timers = []; due.forEach(f => f && f()); } await tick(); };
  const lastTabs = () => { const s = [...port.posted].reverse().find(m => m.type === 'tabs'); return s ? s.tabs : null; };
  const youtube = { id: 'ext', tab: { id: 7, url: tabs[0].url }, frameId: 0, url: tabs[0].url };

  await settle();
  port.msg.forEach(f => f({ type: 'hello' }));
  port.msg.forEach(f => f({ type: 'setTabVolume', tabId: 7, volume: 0.3 }));
  await settle();
  check('before the page reports, the tab uses the separate gain', lastTabs()[0].volume === 0.3);

  onMessage({ type: 'crosspoint:pageVolume', volume: 0.4, muted: false }, youtube, () => {});
  await settle();
  check("the app shows YouTube's own volume", lastTabs()[0].volume === 0.4);
  const gains = toTabs.filter(x => x.m.type === 'crosspoint:gain').map(x => x.m.gain);
  check('the separate gain is taken off, so the volume is not applied twice', gains[gains.length - 1] === 1);

  toTabs.length = 0;
  port.msg.forEach(f => f({ type: 'setTabVolume', tabId: 7, volume: 0.8 }));
  await settle();
  const set = toTabs.find(x => x.m.type === 'crosspoint:setPageVolume');
  check("moving the slider in the app sets YouTube's player", set && set.m.volume === 0.8 && set.options.frameId === 0);
  check('and does not touch the separate gain', !toTabs.some(x => x.m.type === 'crosspoint:gain' && x.m.gain !== 1));
  check('the app shows the new value at once', lastTabs()[0].volume === 0.8);

  onMessage({ type: 'crosspoint:pageVolume', volume: 0.55, muted: false }, youtube, () => {});
  await settle();
  check("moving YouTube's slider shows up in the app", lastTabs()[0].volume === 0.55);

  onMessage({ type: 'crosspoint:pageVolume', volume: 0.55, muted: true }, youtube, () => {});
  await settle();
  check("YouTube's own mute button shows as volume 0", lastTabs()[0].volume === 0);

  // Turned all the way down: silent, so the browser stops calling it audible.
  tabs = [{ ...tabs[0], audible: false }];
  onMessage({ type: 'crosspoint:pageVolume', volume: 0, muted: true, playing: true }, youtube, () => {});
  await settle();
  check('a playing tab at volume 0 stays listed, so it can be turned up again', lastTabs() && lastTabs().length === 1 && lastTabs()[0].volume === 0);
  onMessage({ type: 'crosspoint:pageVolume', volume: 0, muted: true, playing: false }, youtube, () => {});
  await settle();
  check('paused and silent, it leaves the list', lastTabs().length === 0);
  onMessage({ type: 'crosspoint:pageVolume', volume: 0, muted: true, playing: true }, youtube, () => {});
  await settle();
  check('starting the video brings it back, still at 0', lastTabs().length === 1 && lastTabs()[0].volume === 0);
  toTabs.length = 0;
  port.msg.forEach(f => f({ type: 'setTabVolume', tabId: 7, volume: 0.5 }));
  await settle();
  check('and from there it can be turned up', toTabs.some(x => x.m.type === 'crosspoint:setPageVolume' && x.m.volume === 0.5) && lastTabs()[0].volume === 0.5);
  tabs = [{ ...tabs[0], audible: true }];
  onMessage({ type: 'crosspoint:pageVolume', volume: 0.5, muted: true, playing: true }, youtube, () => {});
  await settle();

  onMessage({ type: 'crosspoint:pageVolume', volume: 0.1, muted: false }, { ...youtube, frameId: 4 }, () => {});
  onMessage({ type: 'crosspoint:pageVolume', volume: 0.1, muted: false },
            { id: 'ext', tab: { id: 7, url: 'https://example.com/' }, frameId: 0, url: 'https://example.com/' }, () => {});
  onMessage({ type: 'crosspoint:pageVolume', volume: 0.1, muted: false }, { ...youtube, id: 'someone-else' }, () => {});
  await settle();
  check('an embedded frame, another site or another extension cannot claim the tab', lastTabs()[0].volume === 0);

  tabs = [{ ...tabs[0], url: 'https://example.com/' }];
  onUpdated(7, { url: 'https://example.com/' }, tabs[0]);
  await settle();
  check('leaving YouTube goes back to the separate gain at full volume', lastTabs()[0].volume === 1);
}

// ---- a worker that the browser started for a navigation ---------------------
async function wokenByNavigation() {
  // What the previous worker left behind: tab 7 was on YouTube and synced.
  const store = { 'sync:7': { volume: 0.4, muted: false, playing: true } };
  let port = null, onUpdated = null, timers = [];
  const tabs = [{ id: 7, title: 'Elsewhere', url: 'https://example.com/', audible: true, mutedInfo: { muted: false } }];
  const chrome = {
    runtime: { id: 'ext', lastError: null, getManifest: () => ({ version: '0.1.2' }), reload() {},
      connectNative: () => (port = { posted: [], msg: [], onMessage: { addListener: f => port.msg.push(f) },
        onDisconnect: { addListener() {} }, postMessage: m => port.posted.push(m) }),
      onMessage: { addListener() {} }, onInstalled: { addListener() {} }, onStartup: { addListener() {} } },
    alarms: { create() {}, clear: async () => {}, onAlarm: { addListener() {} } },
    storage: { local: { get: async () => ({}), set: async () => {}, remove: async () => {} },
               session: { get: async () => ({ ...store }), set: async o => Object.assign(store, o), remove: async k => { delete store[k]; } } },
    tabs: { query: async () => tabs, update: async () => {}, sendMessage: async () => {},
      onUpdated: { addListener: f => { onUpdated = f; } }, onRemoved: { addListener() {} }, onCreated: { addListener() {} }, onReplaced: { addListener() {} } },
    scripting: { executeScript: async () => [] },
  };
  const ctx = { chrome, console, URL, Promise, Number, Math, JSON, Object, Map, Set, String, Boolean, Array, Date,
    setTimeout: (f) => { timers.push(f); return timers.length; }, clearTimeout: id => { timers[id - 1] = null; } };
  vm.createContext(ctx);
  ctx.importScripts = (file) => vm.runInContext(fs.readFileSync(path.join(dir, file), 'utf8'), ctx);
  vm.runInContext(fs.readFileSync(path.join(dir, 'background.js'), 'utf8'), ctx);
  // The event that woke the worker arrives before it has read its storage.
  onUpdated(7, { url: 'https://example.com/' }, tabs[0]);
  const settle = async () => { for (let round = 0; round < 6; round++) { await tick(); const due = timers; timers = []; due.forEach(f => f && f()); } await tick(); };
  await settle();
  port.msg.forEach(f => f({ type: 'hello' }));
  await settle();
  const last = [...port.posted].reverse().find(m => m.type === 'tabs');
  check('a tab that left YouTube while the worker slept is no longer synced', !('sync:7' in store));
  check('and the app shows it at full volume, not at the old player volume', last && last.tabs[0].volume === 1);
}

// ---- the script inside the page -------------------------------------------
async function page() {
  const EVENT = 'crosspoint-gain-786a961a2be057e38ca51e90';
  const calls = [];
  const player = { volume: 40, muted: false,
    getVolume() { return this.volume; }, setVolume(v) { calls.push('setVolume ' + v); this.volume = v; },
    state: 1, getPlayerState() { return this.state; },
    isMuted() { return this.muted; }, unMute() { calls.push('unMute'); this.muted = false; } };
  // The content scripts of one world run in the order the manifest lists them.
  const load = (hostname) => {
    const document = new EventTarget();
    document.getElementById = id => (id === 'movie_player' ? player : null);
    document.querySelector = () => null;
    document.querySelectorAll = () => [];
    const window = { document, location: { hostname } };
    window.top = window; window.window = window;
    const reports = [];
    document.addEventListener(EVENT + '-page-volume', e => reports.push(JSON.parse(e.detail)));
    const ctx = { window, document, location: window.location, CustomEvent, Event, console, JSON, Math, Number, Object, WeakMap, WeakSet, Set, Array,
      setTimeout: (f) => { setImmediate(f); }, setInterval() {}, WeakRef, FinalizationRegistry };
    vm.createContext(ctx);
    for (const file of ['sites.js', 'page.js']) vm.runInContext(fs.readFileSync(path.join(dir, file), 'utf8'), ctx);
    return { document, reports };
  };
  const { document, reports } = load('www.youtube.com');

  document.dispatchEvent(new CustomEvent('volumechange'));
  await tick();
  check("the page reports the player's volume and that it plays", reports.length === 1 && reports[0].volume === 0.4 && reports[0].muted === false && reports[0].playing === true);

  player.state = 2;
  document.dispatchEvent(new CustomEvent('pause'));
  await tick();
  check('pausing is reported too', reports.length === 2 && reports[1].playing === false);
  player.state = 1;
  document.dispatchEvent(new CustomEvent('playing'));
  await tick();

  const before = reports.length;
  document.dispatchEvent(new CustomEvent('volumechange'));
  await tick();
  check('an unchanged state is not reported again', reports.length === before);

  player.muted = true;
  document.dispatchEvent(new CustomEvent(EVENT + '-set-page-volume', { detail: 0.8 }));
  await tick();
  check("a volume from the app unmutes and sets the player", calls.join(', ') === 'unMute, setVolume 80');
  check('and the page reports what the player now has', reports[reports.length - 1].volume === 0.8 && reports[reports.length - 1].muted === false);

  const elsewhere = load('example.com');
  calls.length = 0;
  elsewhere.document.dispatchEvent(new CustomEvent(EVENT + '-set-page-volume', { detail: 0.2 }));
  elsewhere.document.dispatchEvent(new CustomEvent('volumechange'));
  await tick();
  check('on any other site the player is left alone', calls.length === 0 && elsewhere.reports.length === 0);
}

// ---- the script between the page and the extension --------------------------
async function relay() {
  const EVENT = 'crosspoint-gain-786a961a2be057e38ca51e90';
  // `synced` is what the extension answers: whether this frame is the top
  // frame of a synced site.
  const load = (hostname, { top = true, orphaned = false, synced = true } = {}) => {
    const document = new EventTarget(), window = new EventTarget();
    window.top = top ? window : {};
    const sent = [];
    let attempts = 0;
    const chrome = { runtime: { id: 'ext',
      sendMessage: (m) => {
        attempts++;
        if (orphaned) throw new Error('Extension context invalidated.');
        sent.push(m);
        return Promise.resolve(m.type === 'crosspoint:getGain' ? { gain: 1, synced } : undefined);
      },
      onMessage: { addListener() {} } } };
    const ctx = { document, window, location: { hostname }, chrome, CustomEvent, JSON, Math, Number, Promise };
    vm.createContext(ctx);
    vm.runInContext(fs.readFileSync(path.join(dir, 'relay.js'), 'utf8'), ctx);
    const report = (volume) => document.dispatchEvent(
      new CustomEvent(EVENT + '-page-volume', { detail: JSON.stringify({ volume, muted: false, playing: true }) }));
    return { report, reports: () => sent.filter(m => m.type === 'crosspoint:pageVolume'), attempts: () => attempts };
  };

  let frame = load('www.youtube.com');
  await tick();
  frame.report(0.3);
  check("YouTube's own page gets its player volume passed on", frame.reports().length === 1 && frame.reports()[0].volume === 0.3);

  frame = load('example.com', { synced: false });
  await tick();
  frame.report(0.3);
  check('any other site cannot wake the extension with made-up reports', frame.reports().length === 0);

  frame = load('www.youtube.com', { top: false });
  await tick();
  frame.report(0.3);
  check('nor can a frame embedded in another page', frame.reports().length === 0);

  frame = load('www.youtube.com', { orphaned: true });
  await tick();
  const afterStart = frame.attempts();
  frame.report(0.3);
  frame.report(0.5);
  check('a copy left behind by a reloaded extension stops listening', frame.attempts() === afterStart);
}

(async () => {
  await background();
  await relay();
  await wokenByNavigation();
  await page();
  console.log(failed === 0 ? 'ALL PASS' : failed + ' FAILED');
  process.exit(failed ? 1 : 0);
})();
