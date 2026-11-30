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

// ---- the script inside the page -------------------------------------------
async function page() {
  const document = new EventTarget();
  const calls = [];
  const player = { volume: 40, muted: false,
    getVolume() { return this.volume; }, setVolume(v) { calls.push('setVolume ' + v); this.volume = v; },
    state: 1, getPlayerState() { return this.state; },
    isMuted() { return this.muted; }, unMute() { calls.push('unMute'); this.muted = false; } };
  document.getElementById = id => (id === 'movie_player' ? player : null);
  document.querySelectorAll = () => [];
  const window = { document, location: { hostname: 'www.youtube.com' } };
  window.top = window; window.window = window;
  const reports = [];
  const EVENT = 'crosspoint-gain-786a961a2be057e38ca51e90';
  document.addEventListener(EVENT + '-page-volume', e => reports.push(JSON.parse(e.detail)));
  const ctx = { window, document, location: window.location, CustomEvent, console, JSON, Math, Number, Object, WeakMap, WeakSet, Set, Array,
    setTimeout: (f) => { setImmediate(f); }, WeakRef, FinalizationRegistry };
  vm.createContext(ctx);
  vm.runInContext(fs.readFileSync(path.join(dir, 'page.js'), 'utf8'), ctx);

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

  window.location.hostname = 'example.com';
  calls.length = 0;
  document.dispatchEvent(new CustomEvent(EVENT + '-set-page-volume', { detail: 0.2 }));
  await tick();
  check('on any other site the player is left alone', calls.length === 0);
}

(async () => {
  await background();
  await page();
  console.log(failed === 0 ? 'ALL PASS' : failed + ' FAILED');
  process.exit(failed ? 1 : 0);
})();
