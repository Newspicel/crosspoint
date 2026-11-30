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
      if (message && message.type === GAIN_MESSAGE) accept(message.gain);
    });
  } catch (error) {
    // Orphaned, see above.
  }

  // A page restored from the back/forward cache missed every change meanwhile.
  window.addEventListener('pageshow', (event) => {
    if (event.persisted) ask();
  });

  ask();
})();
