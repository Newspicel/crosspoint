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
- **Nothing slips out, nothing runs idle.** Apps play into Crosspoint's own
  output device, which hands each one over from its very first sound. When
  nothing plays, nothing runs, and the Mac sleeps as it should.
- **Follow your devices.** Pins on the system output move with macOS when
  headphones connect or run out of battery. A priority list can keep macOS
  on the device you prefer.
- **Pick the output.** The name of the system output is a menu: choose
  another connected output, or headphones that are not connected yet, and
  they are connected first.
- **Switch devices off.** A switched-off output or microphone is hidden,
  unused, and closed to every other app. AirPods with their microphone off
  cannot drop into call quality.
- **Browser tabs.** A small extension gives every playing tab in a Chromium
  browser its own volume. On YouTube, YouTube Music, Twitch, Vimeo, Apple
  Music and Apple Podcasts it is the site's own slider.
- **AirPods.** Battery of both earbuds and the case right in the panel,
  listening mode in the output's controls.
- **Yours.** An accent colour of your choice, and a button in the panel
  when a newer release is out.

Requires macOS 27 on Apple Silicon.

## Install

Download `Crosspoint-x.y.z.dmg` from the
[latest release](https://github.com/Newspicel/crosspoint/releases/latest),
open it and drag Crosspoint to Applications. Or build it yourself:

```bash
Scripts/build-app.sh
```

```bash
open build/Crosspoint.app
```

A setup guide walks through the Crosspoint driver (the output apps play
into, and Crosspoint Mic), your devices and the browser extension. The
driver asks for your password once.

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
- An app that is set to a particular output device in its own settings
  bypasses Crosspoint's output. Set it to "Crosspoint", or allow audio capture
  when the panel asks: then it is recorded, but its first moment of sound
  plays on that device.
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

```bash
node Extension/test/sites.test.js Extension
```

Every push runs these on GitHub (`.github/workflows/tests.yml`).

### Releases

Pushing a tag builds that version and publishes it, as a disk image for
people and a zip for the app's own updater:

```bash
git tag v0.2.0
```

```bash
git push origin v0.2.0
```

Without further setup the build has an ad hoc signature: it runs, but macOS
warns after the download, and the app's own update button opens the release
page instead of installing. With these repository secrets the release is
signed and notarised, and running copies signed by the same team update
themselves:

| Secret | What it is |
| --- | --- |
| `DEVELOPER_ID_P12` | A "Developer ID Application" certificate with its key, exported as .p12, base64-encoded |
| `DEVELOPER_ID_P12_PASSWORD` | The password chosen at export |
| `NOTARY_APPLE_ID` | Apple ID of the developer account |
| `NOTARY_PASSWORD` | An app-specific password for it |
| `NOTARY_TEAM_ID` | The team ID |

`plan.md` describes the design. `Crosspoint --diagnose` prints what Core
Audio reports, `Crosspoint --status` asks the running app what it is
recording right now, and `Crosspoint --snapshot out.png` renders the panel
with sample content. `Crosspoint --measure-switch` and
`Crosspoint --measure-live` open the real panel with sample content and
check that it has the right size after every page switch.

## License

MIT
