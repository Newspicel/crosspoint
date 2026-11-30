# Crosspoint

A menu bar audio router for macOS. Every app and microphone is a row, every
output is a column. Put a pin where two should meet.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/panel-dark.png">
  <img src="docs/panel-light.png" alt="The Crosspoint panel: apps and microphones as rows, outputs and listening apps as columns, pins where they are connected" width="620">
</picture>

## What it does

- **Route anything anywhere.** One app to several outputs, several apps to
  one, each with its own volume.
- **Send sound into other apps.** Pick "Crosspoint Mic" as the microphone in
  Discord, OBS or a call. That app gets its own column and hears only what
  you pin to it.
- **Follow your devices.** Pins on the system output move with macOS when
  headphones connect or run out of battery. A priority list can keep macOS
  on the device you prefer.
- **Switch devices off.** A switched-off output or microphone is hidden,
  unused, and closed to every other app. AirPods with their microphone off
  cannot drop into call quality.
- **Browser tabs.** A small extension gives every playing tab in a Chromium
  browser its own volume. On YouTube it is YouTube's own slider.
- **AirPods.** Battery of both earbuds and the case right in the panel,
  listening mode in the output's controls.

Requires macOS 27 on Apple Silicon.

## Install

```bash
Scripts/build-app.sh
```

```bash
open build/Crosspoint.app
```

A setup guide walks through permissions, your devices, the Crosspoint Mic
driver and the browser extension.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/setup-dark.png">
  <img src="docs/setup-light.png" alt="First step of the setup guide" width="380">
</picture>
<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/controls-dark.png">
  <img src="docs/controls-light.png" alt="Controls of an AirPods output: volume, battery, listening mode" width="220">
</picture>

The build signs with your first "Apple Development" certificate, or ad hoc
if you have none. With an ad hoc signature macOS asks for the permissions
again after every rebuild.

## Limits

- macOS exposes audio per app, not per window. Browser tabs get volume and
  mute, not their own routing.
- An app cannot be handed sound directly. It has to record Crosspoint Mic.
- Conversation Awareness and Spatial Audio of AirPods are reserved for
  Apple's own apps.

## Development

Everything at once:

```bash
Scripts/test.sh
```

Or one part at a time:

```bash
swift test
```

```bash
Driver/test/run.sh
```

```bash
node Extension/test/restart.test.js Extension/background.js
```

```bash
node Extension/test/youtube.test.js Extension
```

`plan.md` describes the design. `Crosspoint --diagnose` prints what Core
Audio reports, `Crosspoint --status` asks the running app what it is
recording right now, and `Crosspoint --snapshot out.png` renders the panel
with sample content.

## License

MIT
