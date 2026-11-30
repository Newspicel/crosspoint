// Crosspoint: per-tab volume, extension side of the page.
//
// Runs in the isolated content-script world of every frame. It is the only
// script in the page that can talk to the extension. It asks the background
// for the tab's gain when the frame loads, listens for changes, and hands the
// number to page.js (MAIN world) as a CustomEvent on `document`. The event
// name is shared by the two files and only has to be unlikely to collide.
(() => {
  'use strict';

  const EVENT = 'crosspoint-gain-786a961a2be057e38ca51e90';
  const READY_EVENT = EVENT + '-ready';
  const GAIN_MESSAGE = 'crosspoint:gain';
  const GET_GAIN_MESSAGE = 'crosspoint:getGain';
  // For sites whose own volume is synced with the tab's slider (see page.js).
  const SYNC_REPORT = EVENT + '-page-volume';
  const SYNC_SET = EVENT + '-set-page-volume';
  const PAGE_VOLUME_MESSAGE = 'crosspoint:pageVolume';
  const SET_PAGE_VOLUME_MESSAGE = 'crosspoint:setPageVolume';

  /** Last gain received from the background, null until the first answer. */
  let gain = null;
  /** True once the extension that put this copy here was reloaded or removed. */
  let orphaned = false;
  // Only the top frame of a synced site (sites.js, which ran right before
  // this file) has a player to report; page.js and the background apply the
  // same rule. Checked here as well, so that no other page can start the
  // extension's worker by sending reports.
  const sites = globalThis['__crosspoint_sites_786a961a2be057e38ca51e90'];
  const reportsPlayer = window === window.top && Boolean(sites && sites.siteFor(location.hostname));

  function publish() {
    if (orphaned || gain === null) return;
    // A number survives the trip between the two JavaScript worlds as is.
    document.dispatchEvent(new CustomEvent(EVENT, { detail: gain }));
  }

  function accept(value) {
    if (typeof value !== 'number' || !Number.isFinite(value)) return;
    gain = Math.min(1, Math.max(0, value));
    publish();
  }

  /**
   * The extension was reloaded or removed: this copy can no longer reach it,
   * and a new copy has taken over or will. Stop listening, so the old gain
   * is not handed out again and nothing is tried on every event. The
   * handlers check `orphaned` as well, so this holds even where taking a
   * listener off does not (some event targets ignore the capture flag when
   * it is given as a plain `true`).
   */
  function retire() {
    if (orphaned) return;
    orphaned = true;
    document.removeEventListener(READY_EVENT, publish, true);
    document.removeEventListener(SYNC_REPORT, passOnReport, true);
    window.removeEventListener('pageshow', askAfterRestore);
  }

  function ask() {
    if (orphaned) return;
    try {
      chrome.runtime.sendMessage({ type: GET_GAIN_MESSAGE }).then(
        (response) => accept(response && response.gain),
        () => {}, // Background not reachable: stay at the current gain.
      );
    } catch (error) {
      retire();
    }
  }

  // page.js announces itself when it starts; answer with what we know.
  document.addEventListener(READY_EVENT, publish, true);

  try {
    chrome.runtime.onMessage.addListener((message) => {
      if (!message) return;
      if (message.type === GAIN_MESSAGE) accept(message.gain);
      if (message.type === SET_PAGE_VOLUME_MESSAGE && typeof message.volume === 'number') {
        document.dispatchEvent(new CustomEvent(SYNC_SET, { detail: message.volume }));
      }
    });
  } catch (error) {
    retire();
  }

  // The page's own player reports its volume, or that it is gone; pass it on
  // to the extension.
  function passOnReport(event) {
    if (orphaned) return;
    let report;
    try {
      report = JSON.parse(event.detail);
    } catch (error) {
      return;
    }
    let message;
    if (report && report.gone === true) {
      // The site has no player on this page (any more).
      message = { type: PAGE_VOLUME_MESSAGE, gone: true };
    } else if (report && typeof report.volume === 'number' && Number.isFinite(report.volume)) {
      message = {
        type: PAGE_VOLUME_MESSAGE,
        volume: Math.min(1, Math.max(0, report.volume)),
        muted: report.muted === true,
        playing: report.playing === true,
      };
    } else {
      return;
    }
    try {
      chrome.runtime.sendMessage(message).catch(() => {});
    } catch (error) {
      retire();
    }
  }
  if (reportsPlayer) document.addEventListener(SYNC_REPORT, passOnReport, true);

  // A page restored from the back/forward cache missed every change meanwhile.
  function askAfterRestore(event) {
    if (event.persisted) ask();
  }
  window.addEventListener('pageshow', askAfterRestore);

  ask();
  // Tell page.js this side is listening, so a synced player reports now.
  document.dispatchEvent(new CustomEvent(READY_EVENT + '-relay'));
})();
