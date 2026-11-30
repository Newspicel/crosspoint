// Runs the extension's background script against a fake browser and checks
// what happens to a tab's volume when the app goes away and comes back, and
// that the extension reloads itself when the app ships a newer version.
//
//   node Extension/test/restart.test.js Extension/background.js
const fs = require('fs'), vm = require('vm');
let now = 1_000_000;
const sent = [];              // gains pushed to tabs
const alarms = new Map();     // name -> when
const store = {};
const local = {};
let reloads = 0;
let ports = [];
let alarmHandler = null;
function makePort() {
  const p = { msg: [], dis: [], posted: [],
    onMessage: { addListener: f => p.msg.push(f) }, onDisconnect: { addListener: f => p.dis.push(f) },
    postMessage: m => p.posted.push(m), disconnect() {} };
  ports.push(p); return p;
}
const chrome = {
  runtime: { connectNative: () => makePort(), lastError: null, onMessage: { addListener() {} }, onInstalled: { addListener() {} }, onStartup: { addListener() {} }, getManifest: () => ({ content_scripts: [], version: '0.1.1' }), reload: () => { reloads++; } },
  alarms: { create: (n, o) => alarms.set(n, o.when), clear: async n => alarms.delete(n), onAlarm: { addListener: f => { alarmHandler = f; } } },
  storage: { local: { get: async k => ({ [k]: local[k] }), set: async o => Object.assign(local, o), remove: async k => { delete local[k]; } },
             session: { get: async () => ({ ...store }), set: async o => Object.assign(store, o), remove: async k => { delete store[k]; } } },
  tabs: { query: async () => [{ id: 7, title: 'Video', url: 'https://example.com', audible: true, mutedInfo: { muted: false } }],
          sendMessage: async (id, m) => { sent.push([id, m.gain]); }, update: async () => {},
          onUpdated: { addListener() {} }, onRemoved: { addListener() {} }, onCreated: { addListener() {} }, onReplaced: { addListener() {} }, onActivated: { addListener() {} } },
  scripting: { executeScript: async () => [] },
};
const timers = [];
const ctx = { chrome, console, URL, Promise, Number, Math, JSON, Object, Map, Set, String, Boolean, Array,
  Date: class extends Date { static now() { return now; } },
  setTimeout: (f, ms) => { timers.push({ f, at: now + (ms || 0) }); return timers.length; }, clearTimeout: id => { if (timers[id - 1]) timers[id - 1].f = null; } };
vm.createContext(ctx);
// The worker loads the table of synced sites from the file next to it.
ctx.importScripts = (file) => vm.runInContext(fs.readFileSync(require('path').join(require('path').dirname(process.argv[2]), file), 'utf8'), ctx);
vm.runInContext(fs.readFileSync(process.argv[2], 'utf8'), ctx);
const tick = () => new Promise(r => setImmediate(r));
async function advance(ms) {
  now += ms;
  for (const t of timers) if (t.f && t.at <= now) { const f = t.f; t.f = null; f(); }
  for (const [name, when] of [...alarms]) if (when <= now) { alarms.delete(name); alarmHandler({ name }); }
  for (let i = 0; i < 8; i++) await tick();
}
const last = () => sent.length ? sent[sent.length - 1][1] : null;
let failed = 0;
const check = (what, ok) => { console.log((ok ? 'PASS ' : 'FAIL ') + what); if (!ok) failed++; };
(async () => {
  await advance(0);
  const first = ports[ports.length - 1];
  first.msg.forEach(f => f({ type: 'hello' }));
  first.msg.forEach(f => f({ type: 'setTabVolume', tabId: 7, volume: 0.3 }));
  await advance(200);
  check('tab plays at the volume the app set', last() === 0.3);

  // The app quits (restart, update).
  first.dis.forEach(f => f());
  await advance(9_000);
  check('nine seconds after the app went away the tab is still quiet', last() === 0.3);
  // For a minute every attempt to reach the app fails, the way it does while
  // the app is not running: the helper starts, finds nothing, and exits.
  let attempts = 0, seen = ports.length;
  for (let second = 0; second < 60; second++) {
    await advance(1_000);
    if (ports.length > seen) { attempts += ports.length - seen; seen = ports.length; }
    const open = ports[ports.length - 1];
    if (!open.closed) { open.closed = true; open.dis.forEach(f => f()); }
  }
  check('a minute later it is still quiet', last() === 0.3);
  check('it kept looking for the app every few seconds (' + attempts + ' attempts in a minute)', attempts >= 8);
  await advance(6_000);

  // The app is back.
  const back = ports[ports.length - 1];
  back.msg.forEach(f => f({ type: 'hello' }));
  await advance(200);
  check('reconnecting does not touch the volume', last() === 0.3);
  check('the countdown is cancelled', !alarms.has('crosspoint-release'));
  await advance(10 * 60_000);
  check('ten minutes with the app connected: still the set volume', last() === 0.3);

  // The app goes away for good.
  back.dis.forEach(f => f());
  await advance(2 * 60_000);
  check('two minutes without the app: still quiet', last() === 0.3);
  await advance(90_000);
  check('after the grace period the tab returns to full volume', last() === 1);

  // And it comes back much later: the stored volume applies again.
  const late = ports[ports.length - 1];
  late.msg.forEach(f => f({ type: 'hello' }));
  await advance(200);
  check('when the app returns later the stored volume is applied again', last() === 0.3);
  // The app ships a newer extension than the one running.
  late.msg.forEach(f => f({ type: 'hello', extensionVersion: '0.1.2' }));
  await advance(200);
  check('a newer shipped version makes the extension reload itself', reloads === 1);
  check('the tab volume is put aside for after the reload', local.carry && local.carry.volumes['7'] === 0.3 && local.carry.gainsActive === true);
  late.msg.forEach(f => f({ type: 'hello', extensionVersion: '0.1.2' }));
  await advance(200);
  check('the same version is only tried once, so no reload loop', reloads === 1);
  late.msg.forEach(f => f({ type: 'hello', extensionVersion: '0.1.1' }));
  await advance(200);
  check('the version already running causes no reload', reloads === 1);
  console.log(failed === 0 ? 'ALL PASS' : failed + ' FAILED');
  process.exit(failed ? 1 : 0);
})();
