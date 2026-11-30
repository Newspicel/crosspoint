// Checks the table of synced sites (sites.js): which addresses belong to which
// site, and that each site's player is read and set the way that site needs,
// against fake pages.
//
//   node Extension/test/sites.test.js Extension
const fs = require('fs'), vm = require('vm'), path = require('path');
const dir = process.argv[2] || 'Extension';
const EVENT = 'crosspoint-gain-786a961a2be057e38ca51e90';
const SITES = '__crosspoint_sites_786a961a2be057e38ca51e90';
let failed = 0;
const check = (what, ok) => { console.log((ok ? 'PASS ' : 'FAIL ') + what); if (!ok) failed++; };
const tick = async (n = 8) => { for (let i = 0; i < n; i++) await new Promise(r => setImmediate(r)); };
const source = (file) => fs.readFileSync(path.join(dir, file), 'utf8');
const near = (a, b) => typeof a === 'number' && Math.abs(a - b) < 1e-6;

// ---- a fake page ----------------------------------------------------------
//
// `dom.ids` and `dom.selectors` say what the page contains; they are looked
// up at the time of the call, so a test can add and remove players later.
function loadPage(hostname, dom = {}, { top = true, globals = {} } = {}) {
  const document = new EventTarget();
  document.getElementById = id => (dom.ids && dom.ids[id]) || null;
  document.querySelectorAll = selector => (dom.selectors && dom.selectors[selector]) || [];
  document.querySelector = selector => document.querySelectorAll(selector)[0] || null;
  const window = { document, location: { hostname } };
  window.top = top ? window : {};
  window.window = window;
  const reports = [], intervals = [];
  document.addEventListener(EVENT + '-page-volume', e => reports.push(JSON.parse(e.detail)));
  const ctx = { window, document, location: window.location, CustomEvent, Event, console, JSON, Math, Number, Object,
    WeakMap, WeakSet, Set, Array, String, Boolean, WeakRef, FinalizationRegistry,
    setTimeout: (f) => { setImmediate(f); }, setInterval: (f) => { intervals.push(f); }, ...globals };
  vm.createContext(ctx);
  // The content scripts of one world run in the order the manifest lists them.
  for (const file of ['sites.js', 'page.js']) vm.runInContext(source(file), ctx);
  return {
    reports,
    last: () => reports[reports.length - 1],
    /** relay.js has arrived: the page says where it stands. */
    relayReady: async () => { document.dispatchEvent(new CustomEvent(EVENT + '-ready-relay')); await tick(); },
    /** The app moved the tab's slider. */
    set: async (volume) => { document.dispatchEvent(new CustomEvent(EVENT + '-set-page-volume', { detail: volume })); await tick(); },
    event: async (type) => { document.dispatchEvent(new CustomEvent(type)); await tick(); },
    /** The page's regular look at its player. */
    poll: async () => { intervals.forEach(f => f()); await tick(); },
    polls: () => intervals.length > 0,
    tableLeftBehind: () => SITES in ctx,
  };
}

/** A player element with YouTube's own functions. */
function youtubePlayer(volume) {
  return { volume, muted: false, state: 1, calls: [],
    getVolume() { return this.volume; }, setVolume(v) { this.calls.push('setVolume ' + v); this.volume = v; },
    getPlayerState() { return this.state; },
    isMuted() { return this.muted; }, unMute() { this.calls.push('unMute'); this.muted = false; } };
}

/** What holds a player on a page: answers the queries made inside it. */
function container(contents) {
  return { querySelectorAll: selector => contents[selector] || [], querySelector: selector => (contents[selector] || [])[0] || null };
}

// ---- which address is which site ------------------------------------------
function table() {
  const ctx = {};
  vm.createContext(ctx);
  vm.runInContext(source('sites.js'), ctx);
  const name = (hostname) => { const site = ctx[SITES].siteFor(hostname); return site ? site.name : null; };

  check('youtube.com is YouTube, with or without www', name('www.youtube.com') === 'YouTube' && name('youtube.com') === 'YouTube');
  check('music.youtube.com is its own site, not YouTube', name('music.youtube.com') === 'YouTube Music');
  check('Twitch, Vimeo, Apple Music and Apple Podcasts are known',
    name('www.twitch.tv') === 'Twitch' && name('vimeo.com') === 'Vimeo'
    && name('music.apple.com') === 'Apple Music' && name('podcasts.apple.com') === 'Apple Podcasts');
  check('a name that only ends the same way is another site', name('notyoutube.com') === null && name('twitch.tv.example.com') === null);
  check('any other site is not synced', name('example.com') === null && name('apple.com') === null && name('') === null);
}

// ---- the players ------------------------------------------------------------
async function twitch() {
  // Twitch's player does not follow its <video>; it follows its own slider,
  // an <input type="range"> that tells the player through an input event.
  const video = { volume: 0.5, muted: false, paused: false, ended: false };
  const slider = { value: '0.5', min: '0', max: '1', events: [],
    dispatchEvent(event) {
      this.events.push(event.type);
      if (event.type === 'input') { video.volume = Math.fround(Number(this.value)); video.muted = video.volume === 0; }
      return true;
    } };
  const page = loadPage('www.twitch.tv', { selectors: { '[data-a-target="video-player"]': [
    container({ video: [video], '[data-a-target="player-volume-slider"]': [slider] })] } });

  await page.relayReady();
  check("Twitch: the page reports the player's volume", page.reports.length === 1 && page.last().volume === 0.5 && page.last().playing === true);

  await page.set(0.3);
  check("Twitch: a volume from the app moves Twitch's own slider", slider.value === '0.3' && slider.events.includes('input') && slider.events.includes('change'));
  check('Twitch: and the page reports what the player made of it, as a round number', page.last().volume === 0.3 && page.last().muted === false);

  await page.set(0);
  check('Twitch: turned all the way down, the player reports itself muted', page.last().volume === 0 && page.last().muted === true);
}

async function vimeo() {
  // Vimeo's player follows its <video>, and its slider shows the square root
  // of the element's volume.
  const video = { volume: 0.25, muted: false, paused: false, ended: false };
  const page = loadPage('vimeo.com', { selectors: { '.vp-video': [container({ video: [video] })] } });

  await page.relayReady();
  check("Vimeo: the app shows what Vimeo's slider shows, not the element's raw volume", page.last() && near(page.last().volume, 0.5));

  video.muted = true;
  await page.set(0.8);
  check('Vimeo: a volume from the app sets the element and unmutes it', near(video.volume, 0.64) && video.muted === false);
  check('Vimeo: and the page reports it', near(page.last().volume, 0.8) && page.last().muted === false);

  video.paused = true;
  await page.event('pause');
  check('Vimeo: pausing is reported', page.last().playing === false);
}

async function youtubeMusic() {
  // YouTube Music keeps its own volume in the player bar and sets the video
  // player from it, on a curve. Setting the video player directly would leave
  // the bar's slider behind.
  const player = youtubePlayer(16);
  const bar = { volume: 45, calls: [], updateVolume(v) { this.calls.push(v); this.volume = v; } };
  const page = loadPage('music.youtube.com', { ids: { movie_player: player }, selectors: { 'ytmusic-player-bar': [bar] } });

  await page.relayReady();
  check("YouTube Music: the page reports the bar's volume, not the video player's", page.last() && page.last().volume === 0.45 && page.last().playing === true);

  await page.set(0.6);
  check('YouTube Music: a volume from the app goes through the bar', bar.calls.join() === '60' && player.calls.length === 0);
  check('YouTube Music: and the page reports it', page.last().volume === 0.6);
}

async function appleMusic(hostname, label) {
  // Apple's web players are MusicKit; its instance has a volume and says
  // itself when something changed.
  const listeners = {};
  const instance = { volume: 0.4, playbackState: 2, isPlaying: true,
    addEventListener(type, f) { (listeners[type] = listeners[type] || []).push(f); } };
  const MusicKit = { PlaybackStates: { playing: 2, paused: 3, seeking: 6, waiting: 8, stalled: 9 }, getInstance: () => instance };
  const page = loadPage(hostname, {}, { globals: { MusicKit } });

  await page.relayReady();
  check(label + ": the page reports MusicKit's volume", page.last() && page.last().volume === 0.4 && page.last().playing === true);

  await page.set(0.25);
  check(label + ': a volume from the app sets MusicKit', instance.volume === 0.25 && page.last().volume === 0.25);

  instance.volume = 0.7;
  (listeners.playbackVolumeDidChange || []).forEach(f => f());
  await tick();
  check(label + ": moving the site's own slider is reported without waiting", page.last().volume === 0.7);

  instance.playbackState = 3;
  instance.isPlaying = false;
  (listeners.playbackStateDidChange || []).forEach(f => f());
  await tick();
  check(label + ': pausing is reported', page.last().playing === false);
  await page.poll();
  await page.poll();
  check(label + ': the page listens to one instance once', (listeners.playbackVolumeDidChange || []).length === 1);
}

// ---- a player that comes and goes -------------------------------------------
async function comingAndGoing() {
  const dom = { ids: {} };
  const page = loadPage('www.youtube.com', dom);

  await page.relayReady();
  check('a synced site without a player says so, so an older page of the tab is not kept', page.reports.length === 1 && page.last().gone === true);

  dom.ids.movie_player = youtubePlayer(40);
  await page.poll();
  check('a player that appears later is found without any event', page.last().volume === 0.4 && page.last().playing === true);

  dom.ids.movie_player = null;
  await page.poll();
  check('a player that disappears is reported as gone', page.last().gone === true);
  const count = page.reports.length;
  await page.poll();
  check('and only once', page.reports.length === count);
}

async function otherPages() {
  const video = { volume: 0.5, muted: false, paused: false, ended: false };
  const dom = { ids: { movie_player: youtubePlayer(40) }, selectors: { '.vp-video': [container({ video: [video] })] } };

  let page = loadPage('example.com', dom);
  await page.relayReady();
  await page.event('volumechange');
  await page.set(0.2);
  check('a site that is not in the table reports nothing and is left alone',
    page.reports.length === 0 && dom.ids.movie_player.calls.length === 0 && video.volume === 0.5);
  check('and its page is not looked at regularly', page.polls() === false);

  page = loadPage('vimeo.com', dom, { top: false });
  await page.relayReady();
  await page.set(0.2);
  check('a synced site embedded in another page stays out of it', page.reports.length === 0 && video.volume === 0.5);

  page = loadPage('vimeo.com', dom);
  check('the table is not left behind where the page could find it', page.tableLeftBehind() === false);
}

// ---- what the browser is given to load ---------------------------------------
function manifest() {
  const entries = JSON.parse(source('manifest.json')).content_scripts;
  const files = entries.flatMap(entry => entry.js);
  // Chromium runs a file once per frame, even when two entries list it for
  // two different worlds: the second world never gets it.
  check('no file is listed for more than one world', new Set(files).size === files.length);
  const page = entries.find(entry => entry.world === 'MAIN').js;
  check("the table is loaded in front of page.js, in the page's world",
    page.indexOf('sites.js') !== -1 && page.indexOf('sites.js') < page.indexOf('page.js'));
}

// ---- the script between the page and the extension --------------------------
//
// It runs in another world than page.js and does not get the table. Whether
// its frame speaks for a synced site is what the extension tells it, in the
// answer to its first question.
async function relay() {
  const load = (hostname, { synced = true, top = true } = {}) => {
    const document = new EventTarget(), window = new EventTarget();
    window.top = top ? window : {};
    const sent = [];
    let announced = 0;
    document.addEventListener(EVENT + '-ready-relay', () => { announced++; });
    const chrome = { runtime: { id: 'ext',
      sendMessage: (m) => { sent.push(m); return Promise.resolve(m.type === 'crosspoint:getGain' ? { gain: 1, synced } : undefined); },
      onMessage: { addListener() {} } } };
    const ctx = { document, window, location: { hostname }, chrome, CustomEvent, JSON, Math, Number, Promise };
    vm.createContext(ctx);
    vm.runInContext(source('relay.js'), ctx);
    const report = (detail) => document.dispatchEvent(new CustomEvent(EVENT + '-page-volume', { detail: JSON.stringify(detail) }));
    return { report, reports: () => sent.filter(m => m.type === 'crosspoint:pageVolume'), announced: () => announced };
  };

  let frame = load('www.twitch.tv');
  frame.report({ volume: 0.2, muted: false, playing: true });
  check('until the extension has answered, nothing is passed on', frame.reports().length === 0);
  await tick();
  check('a frame the extension calls synced tells the page it is listening, so the page says where it stands', frame.announced() === 1);
  frame.report({ volume: 0.3, muted: false, playing: true });
  check('and gets its reports passed on', frame.reports().length === 1 && frame.reports()[0].volume === 0.3);

  frame.report({ gone: true });
  check('so does the news that the player is gone', frame.reports().length === 2 && frame.reports()[1].gone === true);

  frame = load('example.com', { synced: false });
  await tick();
  frame.report({ gone: true });
  frame.report({ volume: 0.3, muted: false, playing: true });
  check('a frame the extension does not call synced passes nothing on', frame.reports().length === 0 && frame.announced() === 0);

  frame = load('www.twitch.tv', { top: false });
  await tick();
  frame.report({ volume: 0.3, muted: false, playing: true });
  check('nor does a frame embedded in another page, whatever it is told', frame.reports().length === 0);
}

// ---- the extension's background script ---------------------------------------
async function background() {
  const YOUTUBE = 'https://www.youtube.com/watch?v=x', TWITCH = 'https://www.twitch.tv/someone';
  const store = {}, toTabs = [];
  let port = null, onMessage = null, onUpdated = null, timers = [];
  let tabs = [{ id: 7, title: 'Stream', url: TWITCH, audible: true, mutedInfo: { muted: false } }];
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
  ctx.importScripts = (file) => vm.runInContext(source(file), ctx);
  vm.runInContext(source('background.js'), ctx);
  const settle = async () => { for (let round = 0; round < 6; round++) { await tick(); const due = timers; timers = []; due.forEach(f => f && f()); } await tick(); };
  const shown = () => { const s = [...port.posted].reverse().find(m => m.type === 'tabs'); return s && s.tabs[0] ? s.tabs[0].volume : null; };
  const from = (url) => ({ id: 'ext', tab: { id: 7, url }, frameId: 0, url });
  const app = (message) => port.msg.forEach(f => f(message));

  await settle();
  app({ type: 'hello' });

  // relay.js asks for its tab's gain when a frame loads; the answer also says
  // whether that frame speaks for a synced site.
  const answerTo = async (sender) => { let answer; onMessage({ type: 'crosspoint:getGain' }, sender, (a) => { answer = a; }); await settle(); return answer || {}; };
  check('the top frame of a synced site is told that it is one', (await answerTo(from(TWITCH))).synced === true);
  check('a frame inside it and a page of another site are told they are not',
    (await answerTo({ ...from(TWITCH), frameId: 3 })).synced === false && (await answerTo(from('https://example.com/'))).synced === false);

  onMessage({ type: 'crosspoint:pageVolume', volume: 0.4, muted: false, playing: true }, from(TWITCH), () => {});
  await settle();
  check("a site from the table is synced: the app shows its player's volume", shown() === 0.4);

  toTabs.length = 0;
  app({ type: 'setTabVolume', tabId: 7, volume: 0.8 });
  await settle();
  check('and the slider in the app sets that player', toTabs.some(x => x.m.type === 'crosspoint:setPageVolume' && x.m.volume === 0.8));

  onMessage({ type: 'crosspoint:pageVolume', gone: true }, from(TWITCH), () => {});
  await settle();
  check('when the player is gone, the tab is back at full volume on the separate gain', shown() === 1 && !('sync:7' in store));
  toTabs.length = 0;
  app({ type: 'setTabVolume', tabId: 7, volume: 0.3 });
  await settle();
  check('where the slider in the app works as on any other site',
    shown() === 0.3 && toTabs.some(x => x.m.type === 'crosspoint:gain' && x.m.gain === 0.3) && !toTabs.some(x => x.m.type === 'crosspoint:setPageVolume'));

  // From one synced site to another: the first one's volume says nothing
  // about the second one's player.
  onMessage({ type: 'crosspoint:pageVolume', volume: 0.6, muted: false, playing: true }, from(TWITCH), () => {});
  await settle();
  tabs = [{ ...tabs[0], url: YOUTUBE }];
  onUpdated(7, { url: YOUTUBE }, tabs[0]);
  await settle();
  check("moving on to another synced site drops the first one's volume", shown() === 1 && !('sync:7' in store));
  onMessage({ type: 'crosspoint:pageVolume', volume: 0.2, muted: false, playing: true }, from(YOUTUBE), () => {});
  await settle();
  check("until the new site's player reports its own", shown() === 0.2);

  tabs = [{ ...tabs[0], url: YOUTUBE + '2' }];
  onUpdated(7, { url: YOUTUBE + '2' }, tabs[0]);
  await settle();
  check('moving around inside one site keeps the sync', shown() === 0.2);
}

(async () => {
  table();
  manifest();
  await twitch();
  await vimeo();
  await youtubeMusic();
  await appleMusic('music.apple.com', 'Apple Music');
  await appleMusic('podcasts.apple.com', 'Apple Podcasts');
  await comingAndGoing();
  await otherPages();
  await relay();
  await background();
  console.log(failed === 0 ? 'ALL PASS' : failed + ' FAILED');
  process.exit(failed ? 1 : 0);
})();
