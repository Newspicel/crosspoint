// Crosspoint: the toolbar popup. Shows whether the app is reachable.
'use strict';

const dot = document.getElementById('dot');
const label = document.getElementById('label');
const hint = document.getElementById('hint');
const reconnect = document.getElementById('reconnect');

let pollTimer = null;

function render(status) {
  const state = status && typeof status.state === 'string' ? status.state : 'disconnected';
  const error = status && typeof status.error === 'string' ? status.error : '';
  dot.className = state;
  reconnect.hidden = state !== 'disconnected';

  if (state === 'connected') {
    label.textContent = 'Connected to Crosspoint';
    hint.textContent = 'Tabs that play sound appear under this browser in the Crosspoint panel.';
  } else if (state === 'connecting') {
    label.textContent = 'Looking for Crosspoint…';
    hint.textContent = '';
  } else if (/not found/i.test(error)) {
    label.textContent = 'Helper not installed';
    hint.textContent = 'Open the Crosspoint settings and install the browser helper for this browser, then reconnect.';
  } else if (/forbidden/i.test(error)) {
    label.textContent = 'Helper refuses this extension';
    hint.textContent = 'The helper only accepts the extension loaded from the unmodified Extension folder (its ID is fixed by the key in manifest.json).';
  } else {
    label.textContent = 'Crosspoint is not running';
    hint.textContent = 'Start the app. The extension retries by itself, at the latest every minute.';
  }

  clearTimeout(pollTimer);
  // "Looking" settles within a few seconds; keep the popup current meanwhile.
  if (state === 'connecting') pollTimer = setTimeout(refresh, 500);
}

async function ask(type) {
  try {
    render(await chrome.runtime.sendMessage({ type }));
  } catch (error) {
    render(null);
  }
}

function refresh() {
  ask('crosspoint:status');
}

reconnect.addEventListener('click', () => ask('crosspoint:reconnect'));
refresh();
