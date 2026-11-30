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

  function publish() {
    if (gain === null) return;
    // A number survives the trip between the two JavaScript worlds as is.
    document.dispatchEvent(new CustomEvent(EVENT, { detail: gain }));
  }

  function accept(value) {
    if (typeof value !== 'number' || !Number.isFinite(value)) return;
    gain = Math.min(1, Math.max(0, value));
    publish();
  }

  function ask() {
    try {
      chrome.runtime.sendMessage({ type: GET_GAIN_MESSAGE }).then(
        (response) => accept(response && response.gain),
        () => {}, // Background not reachable: stay at the current gain.
      );
    } catch (error) {
      // The extension was reloaded or removed; this copy of the script is orphaned.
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
    // Orphaned, see above.
  }

  // The page's own player reports its volume; pass it on to the extension.
  document.addEventListener(SYNC_REPORT, (event) => {
    let report;
    try {
      report = JSON.parse(event.detail);
    } catch (error) {
      return;
    }
    if (!report || typeof report.volume !== 'number' || !Number.isFinite(report.volume)) return;
    try {
      chrome.runtime.sendMessage({
        type: PAGE_VOLUME_MESSAGE,
        volume: Math.min(1, Math.max(0, report.volume)),
        muted: report.muted === true,
        playing: report.playing === true,
      }).catch(() => {});
    } catch (error) {
      // Orphaned.
    }
  }, true);

  // A page restored from the back/forward cache missed every change meanwhile.
  window.addEventListener('pageshow', (event) => {
    if (event.persisted) ask();
  });

  ask();
  // Tell page.js this side is listening, so a synced player reports now.
  document.dispatchEvent(new CustomEvent(READY_EVENT + '-relay'));
})();
