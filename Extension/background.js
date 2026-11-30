// Crosspoint: background service worker.
//
// Keeps a native messaging port to the Crosspoint app open (through the
// CrosspointBridge host), reports audible tabs to it and applies the volume
// and mute the app asks for.
//
//   extension -> app   {type:"tabs", tabs:[{id,title,host,audible,muted,volume,favIconUrl}]}
//   app -> extension   {type:"hello"}                          the app is there
//                      {type:"setTabVolume", tabId, volume}    0...1
//                      {type:"setTabMuted", tabId, muted}
//
// Messages of an unknown type are ignored.
'use strict';

// The table of sites whose own player volume is synced (sites.js).
importScripts('sites.js');
const SITES = globalThis['__crosspoint_sites_786a961a2be057e38ca51e90'];

const HOST_NAME = 'app.crosspoint.bridge';
const RECONNECT_ALARM = 'crosspoint-reconnect';
const RELEASE_ALARM = 'crosspoint-release';
const GAIN_MESSAGE = 'crosspoint:gain';
const GET_GAIN_MESSAGE = 'crosspoint:getGain';
const STATUS_MESSAGE = 'crosspoint:status';
const RECONNECT_MESSAGE = 'crosspoint:reconnect';
const PAGE_VOLUME_MESSAGE = 'crosspoint:pageVolume';
const SET_PAGE_VOLUME_MESSAGE = 'crosspoint:setPageVolume';

const SNAPSHOT_DELAY_MS = 100;
/** Seconds to wait before reconnect attempt 1, 2, 3, … (the last one repeats). */
const RETRY_DELAYS_S = [1, 2, 5, 15, 30, 60];
/** chrome.alarms does not fire sooner than this. */
const MIN_ALARM_S = 30;
/**
 * How long tabs keep their volume after the app went away. Long enough for
 * the app to be restarted or updated without every quiet tab jumping to full
 * volume; short enough that tabs do not stay quiet for good once it is gone.
 */
const RELEASE_DELAY_MS = 3 * 60 * 1000;

const MAX_TITLE_LENGTH = 300;
const MAX_FAVICON_URL_LENGTH = 2048;
const VOLUME_KEY = 'volume:';
const SYNC_KEY = 'sync:';

/** The native messaging port, or null. Open does not mean the app answered yet. */
let port = null;
/** True once the app has sent something on the current port. */
let appConnected = false;
let lastError = '';

/** tabId -> volume below 1. Mirrored in chrome.storage.session so it survives a worker restart. */
const volumes = new Map();
/**
 * tabId -> { site, volume, muted, playing } for tabs whose page reports its
 * own player volume (the sites in sites.js; `site` is the entry's name). For
 * those the slider in the app is the player's own slider, and the separate
 * gain stage stays at 1. Mirrored in session storage.
 */
const synced = new Map();
/**
 * False while the app is gone: tabs then play at full volume, the stored
 * volumes are kept and come back with the app. Mirrored in session storage.
 */
let gainsActive = false;
/** When the tabs go back to full volume unless the app returns; 0 = not counting. */
let releaseAt = 0;

let retryAttempt = 0;
let retryTimer = null;

let snapshotTimer = null;
let snapshotQueue = Promise.resolve();
/** JSON of the last snapshot sent on the current port. */
let lastSnapshot = null;

// ---------------------------------------------------------------------------
// State that outlives the worker
// ---------------------------------------------------------------------------

let nextAttemptAt = 0;

const ready = (async () => {
  try {
    const stored = await chrome.storage.session.get(null);
    for (const [key, value] of Object.entries(stored)) {
      if (key.startsWith(SYNC_KEY)) {
        const tabId = Number(key.slice(SYNC_KEY.length));
        if (Number.isInteger(tabId) && value && typeof value.volume === 'number') {
          synced.set(tabId, {
            site: typeof value.site === 'string' ? value.site : '',
            volume: value.volume,
            muted: value.muted === true,
            playing: value.playing === true,
          });
        }
        continue;
      }
      if (!key.startsWith(VOLUME_KEY)) continue;
      const tabId = Number(key.slice(VOLUME_KEY.length));
      if (Number.isInteger(tabId) && typeof value === 'number' && value >= 0 && value < 1) {
        volumes.set(tabId, value);
      }
    }
    if (Number.isInteger(stored.retryAttempt) && stored.retryAttempt >= 0) retryAttempt = stored.retryAttempt;
    if (typeof stored.nextAttemptAt === 'number') nextAttemptAt = stored.nextAttemptAt;
    gainsActive = stored.gainsActive === true;
    if (typeof stored.releaseAt === 'number' && stored.releaseAt > 0) releaseAt = stored.releaseAt;

    // Session storage is emptied when the extension reloads itself; what it
    // put aside right before comes from local storage instead.
    const { carry } = await chrome.storage.local.get('carry');
    if (carry && typeof carry === 'object') {
      await chrome.storage.local.remove('carry');
      if (typeof carry.at === 'number' && Date.now() - carry.at < 60_000 && carry.volumes) {
        for (const [key, value] of Object.entries(carry.volumes)) {
          const tabId = Number(key);
          if (Number.isInteger(tabId) && typeof value === 'number' && value >= 0 && value < 1) {
            volumes.set(tabId, value);
            storeSession({ [VOLUME_KEY + tabId]: value });
          }
        }
        gainsActive = carry.gainsActive === true;
        storeSession({ gainsActive });
      }
    }
  } catch (error) {
    // Start empty.
  }
})();

function storeSession(items) {
  chrome.storage.session.set(items).catch(() => {});
}

// ---------------------------------------------------------------------------
// Per-tab volume
// ---------------------------------------------------------------------------

function effectiveGain(tabId) {
  // A synced tab is turned down by its own player; doing it here as well
  // would apply the volume twice.
  if (synced.has(tabId)) return 1;
  if (!gainsActive) return 1;
  const volume = volumes.get(tabId);
  return volume === undefined ? 1 : volume;
}

/** Sends the tab's gain to the relay script of every frame in the tab. */
function pushGain(tabId) {
  chrome.tabs.sendMessage(tabId, { type: GAIN_MESSAGE, gain: effectiveGain(tabId) }).catch(() => {
    // No content script there (browser page, tab still loading, tab closed).
  });
}

function pushAllGains() {
  for (const tabId of volumes.keys()) pushGain(tabId);
}

function forgetVolume(tabId) {
  if (!volumes.delete(tabId)) return;
  chrome.storage.session.remove(VOLUME_KEY + tabId).catch(() => {});
}

function forgetSync(tabId) {
  if (!synced.delete(tabId)) return;
  chrome.storage.session.remove(SYNC_KEY + tabId).catch(() => {});
}

/** The page's own player says what its volume is. */
function pageVolumeReported(tabId, site, volume, muted, playing) {
  const previous = synced.get(tabId);
  if (previous && previous.site === site && previous.volume === volume && previous.muted === muted && previous.playing === playing) return;
  const entry = { site, volume, muted, playing };
  synced.set(tabId, entry);
  storeSession({ [SYNC_KEY + tabId]: entry });
  if (!previous) {
    // From now on the player's volume is the tab's volume.
    forgetVolume(tabId);
    pushGain(tabId);
  }
  scheduleSnapshot();
}

/** The page says its site's player is not there (any more). */
function pagePlayerGone(tabId) {
  if (!synced.has(tabId)) return;
  // Back to the separate gain stage, at full volume.
  forgetSync(tabId);
  pushGain(tabId);
  scheduleSnapshot();
}

async function setTabVolume(tabId, value) {
  if (!Number.isInteger(tabId) || typeof value !== 'number' || !Number.isFinite(value)) return;
  await ready;
  const volume = Math.min(1, Math.max(0, value));
  if (synced.has(tabId)) {
    // Hand it to the page's player. Shown at once; the player's own report
    // follows and has the last word.
    const before = synced.get(tabId);
    const entry = { ...before, volume, muted: volume > 0 ? false : before.muted };
    synced.set(tabId, entry);
    storeSession({ [SYNC_KEY + tabId]: entry });
    chrome.tabs.sendMessage(tabId, { type: SET_PAGE_VOLUME_MESSAGE, volume }, { frameId: 0 }).catch(() => {});
    scheduleSnapshot();
    return;
  }
  if (volume >= 0.999) {
    forgetVolume(tabId);
  } else {
    volumes.set(tabId, volume);
    storeSession({ [VOLUME_KEY + tabId]: volume });
  }
  pushGain(tabId);
  scheduleSnapshot();
}

function setTabMuted(tabId, muted) {
  if (!Number.isInteger(tabId) || typeof muted !== 'boolean') return;
  // The mute change comes back through tabs.onUpdated and triggers a snapshot.
  chrome.tabs.update(tabId, { muted }).catch(() => {});
}

function activateGains() {
  if (releaseAt !== 0) {
    releaseAt = 0;
    storeSession({ releaseAt });
    chrome.alarms.clear(RELEASE_ALARM).catch(() => {});
  }
  if (gainsActive) return;
  gainsActive = true;
  storeSession({ gainsActive });
  pushAllGains();
}

/**
 * Starts the countdown after which the tabs go back to full volume. Without
 * the app nobody could turn a quiet tab up again, so they are not held for
 * ever. An alarm, not a timer: the worker may be shut down while it waits.
 */
function scheduleGainRelease() {
  if (!gainsActive) return;
  if (releaseAt === 0) {
    releaseAt = Date.now() + RELEASE_DELAY_MS;
    storeSession({ releaseAt });
  }
  chrome.alarms.create(RELEASE_ALARM, { when: releaseAt });
  releaseGainsIfDue();
}

function releaseGainsIfDue() {
  if (appConnected || !gainsActive || releaseAt === 0 || Date.now() < releaseAt) return;
  releaseAt = 0;
  gainsActive = false;
  storeSession({ gainsActive, releaseAt });
  pushAllGains();
}

// ---------------------------------------------------------------------------
// Tab snapshot
// ---------------------------------------------------------------------------

/**
 * The name of the synced site an address belongs to, or null. Those are the
 * sites whose own player volume is kept in step with the tab's slider.
 */
function syncedSite(url) {
  const site = SITES.siteFor(hostOf(url));
  return site ? site.name : null;
}

function hostOf(url) {
  if (typeof url !== 'string' || url === '') return '';
  try {
    const parsed = new URL(url);
    if (parsed.protocol !== 'http:' && parsed.protocol !== 'https:') return '';
    return parsed.hostname.replace(/^www\./, '');
  } catch (error) {
    return '';
  }
}

function cleanTitle(title) {
  if (typeof title !== 'string') return '';
  let text = title.slice(0, MAX_TITLE_LENGTH);
  // Never end on half a surrogate pair; the app's JSON parser rejects those.
  const last = text.charCodeAt(text.length - 1);
  if (last >= 0xd800 && last <= 0xdbff) text = text.slice(0, -1);
  return typeof text.toWellFormed === 'function' ? text.toWellFormed() : text;
}

/** Audible tabs plus tabs whose volume or mute is not the default. */
async function buildSnapshot() {
  await ready;
  const tabs = await chrome.tabs.query({});
  const existing = new Set();
  const list = [];
  for (const tab of tabs) {
    if (!Number.isInteger(tab.id) || tab.id < 0) continue;
    existing.add(tab.id);
    const stored = volumes.get(tab.id);
    const page = synced.get(tab.id);
    const audible = tab.audible === true;
    const muted = Boolean(tab.mutedInfo && tab.mutedInfo.muted);
    let volume;
    if (page) {
      // The player's own volume. A player muted with its own button shows
      // as 0; it is not the browser's tab mute.
      volume = page.muted ? 0 : page.volume;
      // Listed while it plays or is tab-muted. "Plays" comes from the player
      // itself: a tab turned down to 0 is silent, and the browser no longer
      // calls it audible, but it has to stay listed or it could never be
      // turned up again. A player remembers its volume for every tab, so
      // "not at 100 %" alone says nothing about this one.
      if (!audible && !muted && !page.playing) continue;
    } else {
      volume = stored === undefined ? 1 : stored;
      if (!audible && !muted && volume === 1) continue;
    }
    const entry = {
      id: tab.id,
      title: cleanTitle(tab.title),
      host: hostOf(tab.url || tab.pendingUrl),
      audible: audible || Boolean(page && page.playing),
      muted,
      volume,
    };
    if (typeof tab.favIconUrl === 'string' && tab.favIconUrl !== '' && tab.favIconUrl.length <= MAX_FAVICON_URL_LENGTH) {
      entry.favIconUrl = tab.favIconUrl;
    }
    list.push(entry);
  }
  for (const tabId of [...volumes.keys()]) {
    if (!existing.has(tabId)) forgetVolume(tabId);
  }
  for (const tabId of [...synced.keys()]) {
    if (!existing.has(tabId)) forgetSync(tabId);
  }
  return { type: 'tabs', tabs: list };
}

async function sendSnapshot() {
  const current = port;
  if (!current) return;
  let snapshot;
  try {
    snapshot = await buildSnapshot();
  } catch (error) {
    return;
  }
  if (port !== current) return;
  const encoded = JSON.stringify(snapshot);
  if (encoded === lastSnapshot) return;
  try {
    current.postMessage(snapshot);
    lastSnapshot = encoded;
  } catch (error) {
    // The port closed under us; onDisconnect takes care of it.
  }
}

/** Snapshots are built one after the other so an older one can never overtake a newer one. */
function sendSnapshotSoon() {
  snapshotQueue = snapshotQueue.then(sendSnapshot, sendSnapshot);
}

/** Collects changes for 100 ms, then sends one full snapshot. */
function scheduleSnapshot() {
  if (!port || snapshotTimer !== null) return;
  snapshotTimer = setTimeout(() => {
    snapshotTimer = null;
    sendSnapshotSoon();
  }, SNAPSHOT_DELAY_MS);
}

// ---------------------------------------------------------------------------
// Connection to the app
// ---------------------------------------------------------------------------

function markAppConnected() {
  if (appConnected) return;
  appConnected = true;
  lastError = '';
  retryAttempt = 0;
  nextAttemptAt = 0;
  storeSession({ retryAttempt, nextAttemptAt });
  clearTimeout(retryTimer);
  retryTimer = null;
  chrome.alarms.clear(RECONNECT_ALARM).catch(() => {});
  activateGains();
}

function handleAppMessage(message) {
  if (!message || typeof message !== 'object') return;
  markAppConnected();
  switch (message.type) {
    case 'setTabVolume':
      setTabVolume(message.tabId, message.volume);
      break;
    case 'setTabMuted':
      setTabMuted(message.tabId, message.muted);
      break;
    case 'hello':
      reloadIfOutdated(message.extensionVersion);
      break;
    default:
      break; // Anything newer than this extension.
  }
}

/**
 * The app keeps the extension's folder up to date and says which version it
 * ships. If that differs from the running one, reload from the folder. Tab
 * volumes are carried over, and one target version is only tried once, so a
 * folder that was not updated cannot cause a reload loop.
 */
async function reloadIfOutdated(shipped) {
  if (typeof shipped !== 'string' || shipped === '' || shipped === chrome.runtime.getManifest().version) return;
  try {
    const { reloadedFor } = await chrome.storage.local.get('reloadedFor');
    if (reloadedFor === shipped) return;
    await ready;
    await chrome.storage.local.set({
      reloadedFor: shipped,
      carry: { volumes: Object.fromEntries(volumes), gainsActive, at: Date.now() },
    });
    chrome.runtime.reload();
  } catch (error) {
    // Keep running the version we have.
  }
}

function connect() {
  if (port) return;
  clearTimeout(retryTimer);
  retryTimer = null;

  let opened;
  try {
    opened = chrome.runtime.connectNative(HOST_NAME);
  } catch (error) {
    lastError = String((error && error.message) || error);
    scheduleReconnect();
    return;
  }
  port = opened;
  lastSnapshot = null;

  opened.onMessage.addListener((message) => {
    if (port === opened) handleAppMessage(message);
  });
  opened.onDisconnect.addListener(() => {
    const error = chrome.runtime.lastError;
    if (port !== opened) return;
    lastError = (error && error.message) || '';
    port = null;
    lastSnapshot = null;
    clearTimeout(snapshotTimer);
    snapshotTimer = null;
    if (appConnected) {
      // The app was there a moment ago (quit or restart): start over quickly.
      appConnected = false;
      retryAttempt = 0;
    }
    scheduleGainRelease();
    scheduleReconnect();
  });

  // The host queues this until it has reached the app.
  sendSnapshotSoon();
}

/**
 * Tries again later, with growing pauses. The alarm survives the worker being
 * shut down; the timer covers the pauses that are shorter than an alarm can be.
 */
function scheduleReconnect() {
  let delay = RETRY_DELAYS_S[Math.min(retryAttempt, RETRY_DELAYS_S.length - 1)];
  // While tabs are still holding their volume for an app that just went
  // away, keep looking for it often: it is probably being restarted.
  if (releaseAt !== 0) delay = Math.min(delay, 5);
  retryAttempt += 1;
  nextAttemptAt = Date.now() + delay * 1000;
  storeSession({ retryAttempt, nextAttemptAt });
  armReconnect(delay * 1000);
}

function armReconnect(delayMs) {
  chrome.alarms.create(RECONNECT_ALARM, { when: Date.now() + Math.max(MIN_ALARM_S * 1000, delayMs) });
  clearTimeout(retryTimer);
  retryTimer = null;
  if (delayMs < MIN_ALARM_S * 1000) {
    retryTimer = setTimeout(() => {
      retryTimer = null;
      connect();
    }, Math.max(0, delayMs));
  }
}

chrome.alarms.onAlarm.addListener((alarm) => {
  if (alarm.name === RELEASE_ALARM) {
    ready.then(releaseGainsIfDue);
    return;
  }
  if (alarm.name !== RECONNECT_ALARM) return;
  ready.then(() => {
    if (!port) connect();
  });
});

// Worker start: browser launch, install, or woken by an event after idling.
ready.then(() => {
  // The app was connected when the previous worker stopped. Unless it answers
  // again within the grace period, let the tabs go back to full volume.
  scheduleGainRelease();
  const wait = nextAttemptAt - Date.now();
  if (wait > 0 && wait <= RETRY_DELAYS_S[RETRY_DELAYS_S.length - 1] * 1000) {
    armReconnect(wait); // Still inside a pause that an earlier worker started.
  } else {
    connect();
  }
});

// ---------------------------------------------------------------------------
// Tab events
// ---------------------------------------------------------------------------

chrome.tabs.onUpdated.addListener((tabId, changeInfo, tab) => {
  // This event may be what started the worker; which tabs are synced or
  // turned down is only known once the stored state has been read.
  ready.then(() => {
    if (typeof changeInfo.url === 'string' && synced.has(tabId)) {
      const before = synced.get(tabId).site;
      const now = syncedSite(changeInfo.url);
      // An entry stored without a site is kept as long as the tab is on any
      // synced site.
      if (now === null || (before !== '' && before !== now)) {
        // The tab left the site whose player this was: back to the separate
        // gain stage. If it is on another synced site now, that one's player
        // reports for itself.
        forgetSync(tabId);
        pushGain(tabId);
        scheduleSnapshot();
      }
    }
    if ('audible' in changeInfo || 'mutedInfo' in changeInfo) {
      scheduleSnapshot();
      return;
    }
    if ('title' in changeInfo || 'favIconUrl' in changeInfo || 'url' in changeInfo) {
      // Only tabs that are in the snapshot matter.
      if (tab.audible || (tab.mutedInfo && tab.mutedInfo.muted) || volumes.has(tabId) || synced.has(tabId)) {
        scheduleSnapshot();
      }
    }
  });
});

chrome.tabs.onCreated.addListener(() => {
  scheduleSnapshot();
});

chrome.tabs.onRemoved.addListener((tabId) => {
  ready.then(() => {
    forgetVolume(tabId);
    forgetSync(tabId);
    scheduleSnapshot();
  });
});

// A prerendered or restored page can take over under a new tab id.
chrome.tabs.onReplaced.addListener((addedTabId, removedTabId) => {
  ready.then(() => {
    const volume = volumes.get(removedTabId);
    if (volume !== undefined) {
      forgetVolume(removedTabId);
      volumes.set(addedTabId, volume);
      storeSession({ [VOLUME_KEY + addedTabId]: volume });
      pushGain(addedTabId);
    }
    scheduleSnapshot();
  });
});

// ---------------------------------------------------------------------------
// Messages from our own pages: relay.js in every frame, and the popup
// ---------------------------------------------------------------------------

function status() {
  return {
    state: appConnected ? 'connected' : port ? 'connecting' : 'disconnected',
    error: lastError,
  };
}

chrome.runtime.onMessage.addListener((message, sender, sendResponse) => {
  if (!message || typeof message !== 'object' || sender.id !== chrome.runtime.id) return false;
  switch (message.type) {
    case GET_GAIN_MESSAGE: {
      // A frame just loaded and wants the gain of its tab. It is also told
      // whether it speaks for a synced site: relay.js has no table of its
      // own, and passes a player's reports on only after this.
      const tabId = sender.tab && sender.tab.id;
      const synced = Number.isInteger(tabId) && sender.frameId === 0 && syncedSite(sender.url || (sender.tab && sender.tab.url)) !== null;
      ready.then(() => sendResponse({ gain: Number.isInteger(tabId) ? effectiveGain(tabId) : 1, synced }));
      return true;
    }
    case PAGE_VOLUME_MESSAGE: {
      // Only the top frame of a synced site speaks for its tab.
      const tabId = sender.tab && sender.tab.id;
      const site = syncedSite(sender.url || (sender.tab && sender.tab.url));
      if (!Number.isInteger(tabId) || sender.frameId !== 0 || site === null) return false;
      if (message.gone === true) {
        ready.then(() => pagePlayerGone(tabId));
        return false;
      }
      if (typeof message.volume !== 'number' || !Number.isFinite(message.volume)) return false;
      const volume = Math.min(1, Math.max(0, message.volume));
      ready.then(() => pageVolumeReported(tabId, site, volume, message.muted === true, message.playing === true));
      return false;
    }
    case STATUS_MESSAGE:
      ready.then(() => sendResponse(status()));
      return true;
    case RECONNECT_MESSAGE:
      ready.then(() => {
        if (!port) {
          retryAttempt = 0;
          connect();
        }
        sendResponse(status());
      });
      return true;
    default:
      return false;
  }
});

// ---------------------------------------------------------------------------
// Install and browser start
// ---------------------------------------------------------------------------

// Registered so the worker starts with the browser and connects right away.
chrome.runtime.onStartup.addListener(() => {});

// Tabs that were open before the extension was installed (or reloaded) have
// no content scripts yet. Put them in, so volume works without a page reload.
chrome.runtime.onInstalled.addListener(async (details) => {
  if (details.reason !== 'install' && details.reason !== 'update') return;
  let tabs;
  try {
    tabs = await chrome.tabs.query({});
  } catch (error) {
    return;
  }
  for (const tab of tabs) {
    if (!Number.isInteger(tab.id) || tab.discarded || !/^(https?|file):/.test(tab.url || '')) continue;
    const target = { tabId: tab.id, allFrames: true };
    try {
      await chrome.scripting.executeScript({ target, files: ['sites.js', 'page.js'], world: 'MAIN', injectImmediately: true });
      await chrome.scripting.executeScript({ target, files: ['relay.js'], injectImmediately: true });
    } catch (error) {
      // Pages the browser does not let extensions into.
    }
  }
});
