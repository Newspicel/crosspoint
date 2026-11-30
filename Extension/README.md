# Crosspoint browser extension

macOS exposes audio per process, and a Chromium browser plays every tab
through one process. This extension tells the Crosspoint app which tabs are
playing and gives each of them its own volume and mute. The tabs appear under
the browser's row in the Crosspoint panel.

Works in Chromium browsers from version 120: Chrome, Chromium, Helium, Brave,
Edge, Vivaldi, Arc, Opera.

## Install

1. Open `chrome://extensions` (in other browsers the same page under their own
   scheme, for example `helium://extensions`).
2. Turn on **Developer mode**.
3. Click **Load unpacked** and pick this `Extension` folder.
4. In the Crosspoint app, open the settings and install the browser helper.
   That writes the native messaging host manifest
   (`app.crosspoint.bridge.json`) into the browser's `NativeMessagingHosts`
   folder, which is what allows the extension to reach the app.

The extension ID is fixed by the `key` in `manifest.json`:
`ibolmokjmpghfclellfcepelkeogmiee`. The helper only accepts this ID, so load
the folder as it is.

The toolbar popup shows whether the app is reachable. If Crosspoint is not
running, the extension retries by itself, at the latest once a minute; the
popup has a button to retry at once.

## What it can do

- List tabs that are audible, plus tabs that are muted or turned down.
- Set a volume from 0 to 100 % per tab.
- Mute and unmute a tab (the browser's own tab mute).

## What it cannot do

- **No per-tab routing.** A tab cannot be sent to a different output than the
  rest of the browser. Route the browser as a whole in Crosspoint.
- **No boost.** 100 % is the page's own level.
- **No volume on pages extensions are kept out of**: `chrome://` pages, the
  Web Store, the built-in PDF viewer, and `file://` pages unless "Allow access
  to file URLs" is on. Mute works everywhere.
- **Private windows** are only covered if you allow the extension there.
- Tab volumes only apply while Crosspoint is around. If it quits, tabs keep
  their volume for three minutes, so restarting or updating the app does not
  make a quiet tab jump to full volume. After that they return to full
  volume, and the values come back when the app starts again. Mutes stay,
  since the browser shows and controls them itself.
- **YouTube is synced.** On youtube.com the tab's slider in Crosspoint is
  YouTube's own volume slider: moving either one moves the other. Other
  sites keep a separate volume stage, because their players do not offer a
  dependable way to set their volume from outside.
- Crosspoint keeps this folder up to date and tells the extension when it
  ships a newer version. The extension then reloads itself and keeps the
  tab volumes.
- Tab volumes are forgotten when the browser quits.

## How the volume works

There is no browser API to set a tab's volume without capturing it (which
needs a click on the extension for every tab). So the extension scales the
sound inside the page:

- `page.js` runs in the page's own JavaScript world, in every frame, before
  the page's scripts. It replaces the `volume` property of `<audio>` and
  `<video>` so the page keeps seeing the value it set while the element plays
  at that value times the tab's volume. Web Audio output is passed through one
  extra gain node per audio context.
- `relay.js` runs in the extension's isolated world of the same frame, gets
  the tab's volume from the background worker and hands it to `page.js`.
- `background.js` keeps the connection to the app, watches the tabs and stores
  the volumes for the browser session.

Known gaps of this approach:

- Tabs that were open before the extension was installed get the scripts
  injected late. Their `<audio>`/`<video>` elements work right away; Web Audio
  that was already wired up needs a reload of the page.
- A page restored with a tab volume may play at full level for a moment until
  the stored value has arrived in the new page.
- Sound that does not come from a media element or Web Audio in the page (for
  example speech synthesis) is not affected.

## Permissions

| Permission | Why |
|---|---|
| `tabs` | Title, address and icon of the tabs that play sound; muting. |
| `nativeMessaging` | Talking to the Crosspoint app on this Mac. |
| `storage` | Remembering tab volumes for the browser session. |
| `alarms` | Reconnecting to the app after it was closed. |
| `scripting` | Adding the volume scripts to tabs that were already open at install. |
| Access to all sites | The volume scripts have to run in whatever page plays sound. |

Nothing leaves the computer. The only thing the extension talks to is the
Crosspoint app, through the local helper `CrosspointBridge`.
