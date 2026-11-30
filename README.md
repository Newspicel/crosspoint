# Crosspoint

A menu bar audio router for macOS. Every app and every microphone is a row,
every output is a column, and a click on a crosspoint connects them.

![Crosspoint in light mode](docs/panel-light.png)

- Send any app or microphone to any number of outputs at once.
- Volume and mute per app, with real names and icons (Minecraft, not `java`).
- Virtual microphones that every app can record from, so you can send game
  sound, music or a mix into Discord, OBS or a call. The column is named
  after the app that is listening, so a pin reads "TeamSpeak to Discord".
- Pins on the system output follow macOS: when your headphones run out of
  battery, sound moves to the next device and comes back when they return.
  A pin on any other device stays on that device.
- The Mac's own volume sits in the panel and stays in step with the volume
  keys and the controls on your headphones.
- Optionally keeps the macOS default input and output on your priority
  list, so connecting headphones no longer takes over the microphone.
- Switch any output or microphone off. It disappears from the matrix, is
  never played to or recorded from, macOS is moved off it if it picks it as
  the default, and no other app can open it either. With the AirPods
  microphone off, nothing can drop them into the low-quality call mode.
- Listening mode (noise cancellation, transparency, adaptive) and battery
  of AirPods, in the output's own controls.
- Volume and mute per browser tab in Chromium browsers, through a small
  extension.
- Lives in the menu bar, starts at login, follows light and dark mode.

Requires macOS 27 on Apple Silicon.

## Build and run

```bash
Scripts/build-app.sh
```

```bash
open build/Crosspoint.app
```

On first launch a short setup guide walks through the permissions, your
devices, the virtual microphone and the browser extension. It is also in
Settings and in the menu bar icon's right-click menu.

The build signs with your first "Apple Development" certificate if you have
one, otherwise ad hoc. With an ad hoc signature macOS asks for the
permissions again after every rebuild.

### Virtual microphones

The "Crosspoint Mic" devices come from a small audio driver. Install it from
Settings in the app, or from the terminal:

```bash
Scripts/install-driver.sh
```

This needs an administrator password and restarts audio for a second.
`Scripts/uninstall-driver.sh` removes it again.

### Browser tabs

Chromium browsers only accept an extension that is added by hand, unless it
comes from the Chrome Web Store. The setup guide does the rest: it registers
the helper with every installed browser, puts the extension folder in place
and opens the browser's extensions page. You turn on Developer mode there
and drag the folder onto the page. The browser shows a checkmark in
Crosspoint as soon as its extension reports in.

## How it works

Apps are captured with Core Audio process taps. An app you have not touched
is left completely alone. Once you change its volume or routing, its own
output is silenced and Crosspoint replays it where the matrix says.

Each connection has its own lock-free buffer. The reading side resamples
and slowly adjusts its speed to hold a steady fill, which is what lets two
devices with different sample rates and drifting clocks share one signal.

| Part | Path | |
|---|---|---|
| RouteCore | `Sources/RouteCore` | Routing model, priority rules, app naming. No Apple APIs. |
| RTAudio | `Sources/RTAudio` | Real-time mixer in C. |
| AudioPlatform | `Sources/AudioPlatform` | Core Audio: devices, taps, apps. |
| Crosspoint | `Sources/Crosspoint` | The menu bar app. |
| BrowserBridge, CrosspointBridge | `Sources/` | Connection to the browser extension. |
| Driver | `Driver/` | The virtual microphones. |
| Extension | `Extension/` | Chromium extension. |

`plan.md` has the design in more detail.

## Limits

- macOS exposes audio per app, not per window.
- Browser tabs get volume and mute, not separate routing, and only in
  Chromium browsers.
- macOS has no per-app input setting. An app left on "Default" uses the
  system default input; pick "Crosspoint Mic" in the app itself, or make it
  the system default.

## Development

```bash
swift test
```

```bash
Driver/test/run.sh
```

`Crosspoint --diagnose` prints the devices and audio apps Core Audio
reports. `Crosspoint --snapshot out.png [--light] [--settings]` renders the
panel with sample content.

## License

MIT
