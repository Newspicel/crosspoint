import AppKit
import AudioPlatform
import BrowserBridge
import RouteCore
import SwiftUI

/// Draws the panel with sample content into an image, without audio and
/// without touching the screen. Used for the README and for checking layout.
@MainActor
enum Snapshot {
    /// `notice` shows the panel with a warning under the matrix.
    static func sampleModel(notice: Bool = false) -> AppModel {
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
        environment.virtualMic = VirtualMic(feedUID: "CrosspointFeed:0", microphoneUID: "CrosspointMic:0",
                                            name: "Crosspoint Mic", slots: 8)
        let discordIn = EndpointID.listener("com.hnc.Discord")
        let obsIn = EndpointID.listener("com.obsproject.obs-studio")
        environment.listeners = [ListeningApp(
            id: discordIn, name: "Discord",
            iconPath: NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.hnc.Discord")?.path)]
        environment.defaultOutputUID = "airpods"
        environment.defaultInputUID = "scarlett"
        environment.apps = [
            AppDescriptor(id: .app("com.hnc.Discord"), name: "Discord", isPlaying: true),
            AppDescriptor(id: .app("com.google.Chrome"), name: "Google Chrome", isPlaying: true),
            AppDescriptor(id: .app("minecraft"), name: "Minecraft", isPlaying: true),
            AppDescriptor(id: .app("com.spotify.client"), name: "Spotify", isPlaying: false),
        ]

        var state = RoutingState()
        state.levelMeters = true   // the sample shows them
        state.outputPriority = ["airpods", "scarlett", "speakers", "display"]
        state.inputPriority = ["scarlett", "mic", "phone"]
        state.setEnabled(false, uid: "display", input: false)
        state.setEnabled(false, uid: "phone", input: true)
        if notice {
            // A narrow matrix, where a notice has to wrap the most.
            environment.driverNeedsUpdate = true
            environment.virtualMic = nil
            environment.listeners = []
            environment.outputs.removeAll { $0.uid == "scarlett" }
            state.setEnabled(false, uid: "display", input: false)
        } else {
            // Discord hears the microphone and a little of the game; OBS is
            // set up from last time but not running.
            state.toggleRoute(from: .primaryInput, kind: .input, to: discordIn)
            state.toggleRoute(from: .app("minecraft"), kind: .app, to: discordIn)
            state.setRouteGain(0.5, from: .app("minecraft"), kind: .app, to: discordIn)
            state.toggleRoute(from: .app("com.spotify.client"), kind: .app, to: obsIn)
            state.updateDestination(obsIn) { $0.lastKnownName = "OBS" }
        }
        if !notice {
            state.toggleRoute(from: .app("com.spotify.client"), kind: .app, to: .device("scarlett"))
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
        model.meters.devices = ["airpods": 0.5, "listen:com.hnc.Discord": 0.25]
        model.sampleHeadphones = HeadphoneStatus(batteryLeft: 82, batteryRight: 79, batteryCase: 64)
        return model
    }

    /// Checks that the size the content reports to the panel is the size
    /// SwiftUI computes for it. The live panel is a window of the wrong size
    /// until the content reports in, so this hosts the content the same way:
    /// in a window that is too small, with nothing but the report to go by.
    /// It does not catch text that wraps taller than it was measured; the
    /// rendered snapshots are the check for that.
    static func measure(notice: Bool) -> (reported: CGSize, needed: CGSize) {
        var reported = CGSize.zero
        let model = sampleModel(notice: notice)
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

    /// The same switch between pages as `measureSwitch`, but with clicks on
    /// the gear and the back button while the app's own event loop runs,
    /// which is how it happens in use. A fault that left the panel's
    /// content at the wrong size only ever showed up this way. Never
    /// returns: it prints its findings and ends the process.
    static func measureLive() -> Never {
        let model = sampleModel()
        let controller = StatusItemController(model: model, openSetup: {})
        var lines: [String] = []
        var faults = 0
        func look(_ expected: PanelPage) {
            let geometry = controller.panelGeometry
            let page = controller.navigation.page
            let agree = geometry.window == geometry.content
            if page != expected || !agree { faults += 1 }
            lines.append("\(page == expected ? "\(page)" : "STILL \(page)"): window "
                + "\(Int(geometry.window.width))x\(Int(geometry.window.height)), content "
                + (agree ? "the same" : "\(Int(geometry.content.width))x\(Int(geometry.content.height)), NOT THE SAME"))
        }
        // The gear sits second in the corner's row of tools, the back
        // button first in the settings header.
        let gear = (x: CGFloat(51), y: CGFloat(21)), back = (x: CGFloat(23), y: CGFloat(21))
        let steps: [(after: Double, run: @MainActor () -> Void)] = [
            (1.0, { controller.show() }),
            (2.5, { look(.matrix); controller.clickInPanel(x: gear.x, y: gear.y) }),
            (3.5, { look(.settings); controller.clickInPanel(x: back.x, y: back.y) }),
            (4.5, { look(.matrix); controller.clickInPanel(x: gear.x, y: gear.y) }),
            (5.5, {
                look(.settings)
                let refused = controller.panelGeometry.refused
                lines.append(refused == 0
                    ? "the content was never asked to take another size than the window's"
                    : "THE CONTENT WAS ASKED \(refused) TIMES TO TAKE ANOTHER SIZE THAN THE WINDOW'S")
                print(lines.joined(separator: "\n"))
                exit(faults == 0 && refused == 0 ? 0 : 1)
            }),
        ]
        for step in steps {
            DispatchQueue.main.asyncAfter(deadline: .now() + step.after) { MainActor.assumeIsolated { step.run() } }
        }
        NSApp.run()
        exit(1)
    }

    /// Switches the real panel between its pages and looks, at the end of
    /// every pass of the run loop (which is when the screen is updated),
    /// whether the glass has the size of the page it shows. A pass where it
    /// does not is a frame the user sees as a flicker.
    static func measureSwitch() -> String {
        let model = sampleModel()
        func needed(_ page: PanelPage) -> CGSize {
            let navigation = PanelNavigation()
            navigation.page = page
            let size = NSHostingView(rootView: PanelRootView(model: model, close: {}, quit: {},
                                                             navigation: navigation)).fittingSize
            return CGSize(width: size.width.rounded(), height: size.height.rounded())
        }
        let sizes: [PanelPage: CGSize] = [.matrix: needed(.matrix), .settings: needed(.settings)]
        let controller = StatusItemController(model: model, openSetup: {})
        controller.show()
        RunLoop.main.run(until: Date().addingTimeInterval(3))

        var wrongFrames = 0
        var resizes = 0
        var last = controller.glassSize
        var log: [String] = []
        var switchedAt: CFAbsoluteTime?
        var drawTimes: [PanelPage: [String]] = [:]
        let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, true, .max) { _, _ in
            MainActor.assumeIsolated {
                let page = controller.navigation.page
                if let started = switchedAt {
                    drawTimes[page, default: []].append("\(Int(((CFAbsoluteTimeGetCurrent() - started) * 1000).rounded())) ms")
                    switchedAt = nil
                }
                let glass = controller.glassSize
                let want = sizes[page]!
                if glass != last {
                    resizes += 1
                    last = glass
                }
                if abs(glass.width - want.width) > 1 || abs(glass.height - want.height) > 1 {
                    wrongFrames += 1
                    log.append("  \(page): glass \(Int(glass.width))x\(Int(glass.height)), "
                        + "page needs \(Int(want.width))x\(Int(want.height))")
                }
            }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        let switches = 6
        for index in 0..<switches {
            switchedAt = CFAbsoluteTimeGetCurrent()
            controller.navigation.page = index % 2 == 0 ? .settings : .matrix
            RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        }
        CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes)
        let holds = controller.survivesAWrongContentSize()
        controller.hide()
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))

        // The icon's own button, which is the way in when the menu bar
        // starts no session: one click opens the panel and leaves the icon
        // selected, the next closes it again.
        var icon: [String] = []
        controller.clickStatusItem()
        RunLoop.main.run(until: Date().addingTimeInterval(0.9))
        icon.append(controller.isVisible && controller.statusItemIsHighlighted
            ? "a click opens the panel and the icon stays selected"
            : "AFTER A CLICK: panel \(controller.isVisible ? "open" : "CLOSED"), icon \(controller.statusItemIsHighlighted ? "selected" : "NOT SELECTED")")
        controller.clickStatusItem()
        RunLoop.main.run(until: Date().addingTimeInterval(0.9))
        icon.append(!controller.isVisible && !controller.statusItemIsHighlighted
            ? "a second click closes it"
            : "AFTER A SECOND CLICK: panel \(controller.isVisible ? "STILL OPEN" : "closed"), icon \(controller.statusItemIsHighlighted ? "STILL SELECTED" : "plain")")
        // Two clicks in quick succession are one request to open.
        controller.clickStatusItem()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        controller.clickStatusItem()
        RunLoop.main.run(until: Date().addingTimeInterval(0.9))
        icon.append(controller.isVisible ? "a double click opens it and leaves it open" : "A DOUBLE CLICK OPENED AND CLOSED IT")
        controller.hide()
        return (["\(switches) switches, \(resizes) panel resizes, \(wrongFrames) screen updates with the wrong panel size",
                 "content given a wrong size: the glass \(holds ? "keeps the window's size" : "FOLLOWS IT")",
                 "icon's button, without the menu bar: " + icon.joined(separator: "; "),
                 "time to draw settings: " + (drawTimes[.settings] ?? []).joined(separator: ", "),
                 "time to draw the matrix: " + (drawTimes[.matrix] ?? []).joined(separator: ", ")]
            + log.prefix(12)).joined(separator: "\n")
    }

    static func render(to url: URL, settings: Bool, setupStep: SetupStep? = nil,
                       columnControls: Bool = false, notice: Bool = false, lampTest: Bool = false,
                       accent: String? = nil, update: Bool = false, whole: Bool = false, dark: Bool) {
        let model = sampleModel(notice: notice)
        if let accent { model.setAccentColor(accent) }
        if update { model.updater.showSample() }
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
                    SettingsView(model: model, maxHeight: whole ? .infinity : 620)
                }
                .tint(model.accent)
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
        if lampTest {
            // Caught in the middle of its sweep.
            model.runLampTest()
            RunLoop.main.run(until: Date().addingTimeInterval(0.42))
        }

        guard let bitmap = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else { return }
        bitmap.size = hosting.bounds.size
        hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
        try? bitmap.representation(using: .png, properties: [:])?.write(to: url)
    }
}
