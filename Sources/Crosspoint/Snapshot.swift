import AppKit
import AudioPlatform
import BrowserBridge
import RouteCore
import SwiftUI

/// Draws the panel with sample content into an image, without audio and
/// without touching the screen. Used for the README and for checking layout.
@MainActor
enum Snapshot {
    /// `silentMicrophone` shows the state where a virtual mic is the system
    /// input and nothing is pinned to it.
    static func sampleModel(silentMicrophone: Bool = false) -> AppModel {
        var environment = RouteCore.Environment()
        environment.outputs = [
            DeviceInfo(uid: "speakers", name: "MacBook Pro Speakers", kind: .builtIn, outputChannels: 2, volume: 0.5),
            DeviceInfo(uid: "airpods", name: "AirPods Pro", kind: .bluetooth, outputChannels: 2, volume: 0.62),
            DeviceInfo(uid: "scarlett", name: "Scarlett 2i2", kind: .usb, inputChannels: 2, outputChannels: 2, volume: 1),
            DeviceInfo(uid: "display", name: "Studio Display", kind: .display, outputChannels: 2),
        ]
        environment.inputs = [
            DeviceInfo(uid: "mic", name: "MacBook Pro Microphone", kind: .builtIn, inputChannels: 1),
            DeviceInfo(uid: "scarlett", name: "Scarlett 2i2", kind: .usb, inputChannels: 2, outputChannels: 2),
            DeviceInfo(uid: "CrosspointMic:0", name: "Crosspoint Mic", kind: .virtual, inputChannels: 2, isCrosspointBus: true),
            DeviceInfo(uid: "phone", name: "iPhone Microphone", kind: .other, inputChannels: 1),
        ]
        environment.buses = [
            VirtualBus(feedUID: "CrosspointFeed:0", microphoneUID: "CrosspointMic:0", name: "Crosspoint Mic",
                       listeners: [BusListener(
                           name: "Discord",
                           iconPath: NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.hnc.Discord")?.path)]),
            VirtualBus(feedUID: "CrosspointFeed:1", microphoneUID: "CrosspointMic:1", name: "Crosspoint Mic 2"),
        ]
        environment.defaultOutputUID = "airpods"
        environment.defaultInputUID = "scarlett"
        environment.apps = [
            AppDescriptor(id: .app("com.hnc.Discord"), name: "Discord", isPlaying: true),
            AppDescriptor(id: .app("com.google.Chrome"), name: "Google Chrome", isPlaying: true),
            AppDescriptor(id: .app("minecraft"), name: "Minecraft", isPlaying: true),
            AppDescriptor(id: .app("com.spotify.client"), name: "Spotify", isPlaying: false),
        ]

        var state = RoutingState()
        state.outputPriority = ["airpods", "scarlett", "speakers", "display"]
        state.inputPriority = ["scarlett", "mic", "phone"]
        state.setEnabled(false, uid: "display", input: false)
        state.setEnabled(false, uid: "phone", input: true)
        if silentMicrophone {
            // Also a narrow matrix, where the warning has to wrap the most.
            environment.defaultInputUID = "CrosspointMic:0"
            state.virtualMicIsSystemInput = true
            environment.outputs.removeAll { $0.uid == "scarlett" }
            state.setEnabled(false, uid: "display", input: false)
        } else {
            state.toggleRoute(from: .primaryInput, kind: .input, to: .device("CrosspointFeed:0"))
            state.toggleRoute(from: .app("minecraft"), kind: .app, to: .device("CrosspointFeed:0"))
            state.setRouteGain(0.5, from: .app("minecraft"), kind: .app, to: .device("CrosspointFeed:0"))
        }
        if !silentMicrophone {
            state.toggleRoute(from: .app("com.spotify.client"), kind: .app, to: .device("scarlett"))
            state.toggleRoute(from: .app("com.spotify.client"), kind: .app, to: .device("usb-dac"))
            state.updateDestination(.device("usb-dac")) { $0.lastKnownName = "USB DAC" }
        }
        state.updateSource(.app("com.spotify.client")) { $0.volume = 0.6 }
        state.updateSource(.app("com.hnc.Discord")) { $0.volume = 1.2 }

        func sampleIcon(_ color: NSColor) -> String? {
            let image = NSImage(size: NSSize(width: 32, height: 32), flipped: false) { rect in
                color.setFill()
                NSBezierPath(roundedRect: rect, xRadius: 7, yRadius: 7).fill()
                return true
            }
            guard let tiff = image.tiffRepresentation,
                  let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:])
            else { return nil }
            return "data:image/png;base64," + png.base64EncodedString()
        }
        let session = BrowserSession(pid: 1, bundleID: "com.google.Chrome", tabs: [
            BrowserTab(id: 1, title: "lofi hip hop radio", host: "youtube.com", audible: true, muted: false, volume: 0.7, favIconURL: sampleIcon(.systemRed)),
            BrowserTab(id: 2, title: "Daily stand-up", host: "meet.google.com", audible: false, muted: true, volume: 1, favIconURL: sampleIcon(.systemGreen)),
        ])
        let model = AppModel(preview: environment, state: state, sessions: [session])
        model.meters.sources = [
            .app("com.hnc.Discord"): 0.35, .app("com.google.Chrome"): 0.6,
            .app("minecraft"): 0.2, .primaryInput: 0.1,
        ]
        model.meters.devices = ["airpods": 0.5, "CrosspointFeed:0": 0.25]
        model.sampleHeadphones = HeadphoneStatus(
            mode: .noiseCancellation, availableModes: [.off, .transparency, .adaptive, .noiseCancellation],
            batteryLeft: 82, batteryRight: 79, batteryCase: 64, batterySingle: nil)
        return model
    }

    /// Checks that the size the content reports to the panel is the size
    /// SwiftUI computes for it. The live panel is a window of the wrong size
    /// until the content reports in, so this hosts the content the same way:
    /// in a window that is too small, with nothing but the report to go by.
    /// It does not catch text that wraps taller than it was measured; the
    /// rendered snapshots are the check for that.
    static func measure(silentMicrophone: Bool) -> (reported: CGSize, needed: CGSize) {
        var reported = CGSize.zero
        let model = sampleModel(silentMicrophone: silentMicrophone)
        let live = NSHostingView(rootView: PanelRootView(model: model, close: {}, quit: {},
                                                         onSizeChange: { reported = $0 }))
        live.sizingOptions = []
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = live
        live.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))

        let reference = NSHostingView(rootView: PanelRootView(model: model, close: {}, quit: {}))
        return (reported, reference.fittingSize)
    }

    static func render(to url: URL, settings: Bool, setupStep: SetupStep? = nil,
                       columnControls: Bool = false, silentMicrophone: Bool = false, dark: Bool) {
        let model = sampleModel(silentMicrophone: silentMicrophone)
        let content = Group {
            if columnControls, let column = model.columns.first(where: \.isSystemDefault) {
                DestinationControls(model: model, column: column)
            } else if let setupStep {
                SetupView(model: model, finish: {}, step: setupStep)
            } else if settings {
                VStack(alignment: .leading, spacing: 0) {
                    Text("Settings")
                        .font(.system(size: 13, weight: .semibold))
                        .padding(12)
                    SettingsView(model: model)
                }
            } else {
                PanelRootView(model: model, close: {}, quit: {})
            }
        }
        .background(
            // Stands in for the glass, which only exists on a real screen.
            RoundedRectangle(cornerRadius: Layout.corner, style: .continuous)
                .fill(Color(nsColor: .windowBackgroundColor).opacity(0.92))
        )
        .padding(28)
        .background(dark ? Color(red: 0.16, green: 0.19, blue: 0.24) : Color(red: 0.70, green: 0.76, blue: 0.82))
        .environment(\.colorScheme, dark ? .dark : .light)

        let hosting = NSHostingView(rootView: content)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: hosting.fittingSize),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = hosting
        hosting.frame = NSRect(origin: .zero, size: hosting.fittingSize)
        hosting.layoutSubtreeIfNeeded()
        // Give SwiftUI a few turns of the run loop to finish its first layout
        // and the wires' draw-in.
        RunLoop.main.run(until: Date().addingTimeInterval(1.6))

        guard let bitmap = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else { return }
        bitmap.size = hosting.bounds.size
        hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
        try? bitmap.representation(using: .png, properties: [:])?.write(to: url)
    }
}
