# Crosspoint — plan

A menu bar audio router for macOS 27 (Apple Silicon). Every app and every
microphone is a row, every output is a column, a click on a crosspoint
connects them. Open source, Swift, native.

## What it does

- **Matrix routing**: any source to any number of destinations at once.
- **Per-app volume and mute**, real app names and icons (Minecraft, not `java`).
- **Inputs too**: microphones and interfaces are sources like apps.
- **Send sound into apps**: "Crosspoint Mic" is one microphone every app can
  pick. The driver knows which process is reading and serves each from its
  own slot, so every listening app is a column with its own mix. A new
  listener starts out with the system microphone pinned to it.
- **Survives device changes**: routes are stored by device identity. A device
  that disappears goes dormant and comes back by itself. A pin on the system
  output (or the system input) follows macOS when it moves to another
  device, so dead AirPods fall through to the next one.
- **System volume**: the Mac's own volume is in the panel, shared with the
  volume keys and headphone controls. Media keys are never intercepted.
- **Setup guide**: a window that walks through the driver, devices, the
  virtual mic and the browser extension, with the matrix acting out each
  step.
- **Keeps the system default where you want it**: optional enforcement of the
  priority list as the macOS default input/output, so connecting AirPods no
  longer hijacks the mic.
- **Pick the system output**: the output's name in the corner is a menu of
  the connected outputs and of known Bluetooth headphones that are not
  connected; those are asked to connect first (the one thing that needs
  Bluetooth access, asked for on first use). With the priority list
  enforced, a pick made by hand goes ahead of the list until that device
  disconnects or one the list ranks higher connects.
- **Switch devices off**: an output or microphone that is switched off is
  hidden, never used, never the system device, and the system default is moved away
  from it. Outputs and inputs are separate (keep the AirPods as speakers,
  drop them as a microphone).
- **Browser tabs**: a Chromium extension lists audible tabs under the browser
  row with their own volume and mute.
- **One stereo row per source.** Channel handling (stereo, mono, left only,
  right only) is a per-source option instead of separate L/R rows.
- Runs in the menu bar, starts at login.
- **Accent colour**: the system's, one of a few fixed ones, or any hue.
- **Updates**: asks GitHub once a day for the latest release (nothing else
  is sent) and shows a button in the panel. A release is installed in place
  only if its app is signed by the same team as the running copy; otherwise
  the button opens the release page.

## How it is built

| Part | Path | Language | Job |
|---|---|---|---|
| RouteCore | `Sources/RouteCore` | Swift, no Apple APIs | Routing model, priority resolution, persistence, app naming rules. The portable piece for a later port. |
| RTAudio | `Sources/RTAudio` | C | Real-time safe mixer: lock-free ring buffers, resampler with drift correction, meters. Nothing allocates on the audio thread. |
| AudioPlatform | `Sources/AudioPlatform` | Swift + Core Audio | Devices, process taps, app discovery, default-device control. Implements the platform side of RouteCore. |
| BrowserBridge | `Sources/BrowserBridge` | Swift | Local socket server that the browser extension talks to. |
| CrosspointBridge | `Sources/CrosspointBridge` | Swift CLI | Native messaging host started by the browser, relays to the app. |
| Crosspoint | `Sources/Crosspoint` | SwiftUI + AppKit | Menu bar item, glass panel, matrix, settings. |
| Driver | `Driver/` | C | Audio server plug-in: Crosspoint Mic, with a slot per recording process, and the "Crosspoint" output with a slot per playing process. |
| Extension | `Extension/` | JS (Manifest V3) | Tab list and per-tab volume for Chromium browsers. |

### Audio path

```
app ─► "Crosspoint" ─► slot of the Return ─┐                       ┌── output device (IOProc)
app ─process tap (picked its own device)───┼─► per-route ring ─────┼── output device
mic ─device IOProc─────────────────────────┘   (resample + gain)   └── feed slot ─► driver ─► the app
                                                                                     that reads that slot
```

- While Crosspoint runs, the driver's output device "Crosspoint" is the
  system output, and apps play into it. The driver sees every client's
  sound before the mix: the moment a process starts playing it gets a
  stereo slot of the hidden Return device of its own, its sound goes there
  from the first buffer on, and the app is told at once (a custom property
  with a change notification). Crosspoint records each slot and plays it
  where the matrix says. An app without settings of its own, or one not even
  listed yet, plays on the main output at 100 %.
- Nothing reaches a speaker without Crosspoint, so nothing is heard in the
  wrong place while it catches up. Crosspoint starts the outputs first and
  the Return after them; the Return then reads from where the sound began
  (up to half a second back) and gives that delay back wherever everything
  is silent.
- When nothing plays, nothing runs: no IO on any device, so Core Audio idles
  and the Mac can sleep. A slot stays recorded for 15 s after its app went
  quiet, so a run of short sounds does not start and stop it each time.
- The main output is the real device behind "Crosspoint", and what the panel
  shows as the system output. A device that becomes the system output by
  any other way (Control Center, Sound settings, headphones connecting)
  takes over as the main output, and "Crosspoint" is the system output
  again. When it disappears, the one used before it takes over. The volume
  keys move the volume of "Crosspoint", which is handed on to the main
  output, or applied by Crosspoint on one without a volume of its own. The
  latency of the main output is reported to the apps, so video stays in
  sync.
- The driver offers "Crosspoint" only while the app is registered on the
  Return. When it quits or crashes, the device disappears and macOS moves to
  a real output by itself. On a normal quit the main output is made the
  system output first.
- Apps that pick an output device themselves (a DAW, a call app set to the
  headphones) never reach "Crosspoint". Only those are captured with Core
  Audio process taps, while they play: a managed app's tap is
  `mutedWhenTapped`, so its original output is silent while it is
  recorded. Taps need the permission to capture other apps' sound, which is
  asked for only when such an app has settings of its own: the panel names
  it and offers both ways out (set it to Crosspoint, or allow capture).
- The driver is required for apps. Without it the panel offers to install
  it, and apps play on as macOS sends them.
- Every route owns a single-writer single-reader ring. While source and
  output run at the same rate and stay in step, the reader copies: every
  sample goes out bit for bit as it came in. When the rates differ or the
  two clocks drift apart, it resamples with a Kaiser-windowed sinc (128
  taps, flat to 0.47 of the lower rate, everything it adds more than 100 dB
  down) and bends the ratio slowly to hold the fill. A route that had to
  give up copying returns to it when things are calm, without a click.
  `Crosspoint --status` says per route which of the two it is doing.
- Topology changes swap pointers atomically; old routes are freed after a
  grace period, never on the audio thread.

### Limits set by macOS

- Audio is exposed **per process**, not per window. A window cannot be
  separated from its app.
- Chromium plays all tabs through one process, so tabs get **volume and
  mute** (through the extension) but not separate routing. Injecting code
  into Chrome is blocked by code signing unless SIP is off, so the extension
  is the only clean way. Electron apps (Discord, Slack) are separate apps and
  work fully.
- macOS has no per-app input setting. Apps left on "Default" follow the
  system default input, which Crosspoint can point at Crosspoint Mic.
- The driver install needs an admin password once (`Scripts/install-driver.sh`).
- An app that picks an output device itself bypasses "Crosspoint". The
  first moment of its sound plays on that device until its tap is recording.

## Look and layout

The panel is drawn as a pin matrix: a small hole wherever a connection can
go, a pin where one is, and a thin wire from the source along its row,
through the pin and up into the destination. A wire draws itself in that
direction when you connect something.

- Liquid glass panel under the menu bar icon: the system's own glass with
  nothing mixed in, like the panels of macOS's own menu bar items. The icon
  behaves like theirs too, through macOS 27's expanded-interface session
  (`NSStatusItemExpandedInterfaceDelegate`): the menu bar tells the app
  when to open and close the panel and keeps the icon selected in between.
  The icon's button has no action of its own, as the session takes its
  place. What the menu bar leaves to the app is a click on the icon while
  the session runs: that ends the session and closes the panel at once. A
  click within 0.3 s of the panel opening is the other half of a double
  click and ignored.
  Closes on a click outside, can be pinned. Follows light and dark mode.
- Only system label colours plus the user's accent colour. App icons are
  the only colourful things; orange and red appear only at the top of a
  meter.
- Rows: microphones, then apps. Each row has icon, name, a
  fader with a segmented meter under it, and mute. Browser tabs sit under
  their browser.
- Columns: physical outputs, then the apps listening on Crosspoint Mic,
  with angled names. The
  device macOS uses is marked as the system output. A click on a column
  opens its volume. Devices that hold routes
  but are unplugged stay visible, dimmed, with dashed wires.
- A pin's fill shows the level of that one connection (right-click to set).
- The top-left corner holds pin and settings, and the output the Mac plays
  on: its name, its volume, and for Bluetooth headphones the battery of each
  earbud and the case. The microphone mode sits on the Inputs heading.
- Settings: launch at login, keeping the system default on the priority
  list, device priority (drag to reorder), driver, browsers, permissions.

## Build order

1. Skeleton, this plan, RouteCore with tests.
2. RTAudio engine with tests (ring, resampler, mixing).
3. AudioPlatform: devices, taps, process discovery, engine binding.
4. App: status item, panel, matrix, settings, launch at login.
5. Driver and its load test (in parallel).
6. Extension, bridge host and bridge server (in parallel).
7. App bundle script, signing, README.

## Running it

```bash
Scripts/build-app.sh          # builds build/Crosspoint.app
open build/Crosspoint.app
Scripts/install-driver.sh     # optional, asks for the admin password
```

## Tests and releases

`Scripts/test.sh` runs everything; GitHub runs it on every push
(`.github/workflows/tests.yml`, on the `xcode-27` image: the only hosted one
with macOS 27). A tag `v1.2.3` runs `.github/workflows/release.yml`, which
calls `Scripts/release.sh` and publishes `Crosspoint-1.2.3.dmg` (to
install from) and `Crosspoint-1.2.3.zip` (for the updater) as a GitHub
release, signed and notarised when the repository has the secrets for it.

## Not in scope now

- TeamSpeak plugins, per-tab routing, Safari tabs.
- Other platforms. RouteCore and RTAudio have no Apple dependencies so a
  port only replaces AudioPlatform and the UI.
- Effects, recording, presets beyond the single saved state.
